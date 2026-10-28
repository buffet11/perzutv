import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:perzutv/services/logging/logger.dart';

/// HLS 并发分片代理（原型）。
///
/// ## 为什么需要
///
/// 部分采集站 CDN 对**单连接限速**。2026-10-28 实测 360资源的 CDN
/// （`vod2.maowushi.com`）对同一部 1080p 影片：
///   - 串行下载 4 个分片：15.1s，折合 **1.37 Mbps**
///   - 4 连接并发同一批：5.3s，折合 **3.87 Mbps**（**2.83x**）
/// 而影片本身需要 3.73 Mbps —— 串行时永远追不上，表现就是"播一会儿卡一下"。
///
/// 但 mpv 底层的 FFmpeg HLS demuxer 是**串行**下载分片的，源码里写死、没有开关。
/// 所以只能绕到应用层：让 mpv 连这个本地代理，由代理并发预取。
///
/// ```
/// mpv → 127.0.0.1:<port> → 并发预取 N 片 → 上游 CDN
/// ```
///
/// ## 原型边界（刻意不做的事）
///
/// - **不做磁盘缓存**，只在内存里留最近若干片；
/// - **不做 LRU 精细淘汰**，超上限就整体清空（原型够用）；
/// - **不转发 Range 请求**，分片整取整发（分片通常 1~3 MB，mpv 能接受）；
/// - **失败一律降级**：代理出任何问题，[wrap] 返回原 URL，播放不受影响。
///
/// ## 接入方式
///
/// [wrap] 把 `.m3u8` 换成代理地址；非 HLS 直链原样返回。播放器侧只需
/// 在 `player.open` 之前过一道。代理没启动时 [wrap] 也返回原 URL。
class HlsParallelProxy {
  HlsParallelProxy._();

  static final HlsParallelProxy instance = HlsParallelProxy._();

  /// 同时在飞的预取连接数。4 是实测收益与限流风险的折中：
  /// 实测 4 连接已能把 1.37 Mbps 拉到 3.87 Mbps；再高容易触发 CDN 限流。
  static const int prefetchConcurrency = 4;

  /// 内存缓存上限。超过就整体清空（原型不做 LRU）。
  static const int maxCacheBytes = 160 * 1024 * 1024;

  /// 提前预取的窗口：始终保证「当前播放点之后还有这么多片在缓存里」。
  /// 太小会赶不上播放，太大浪费带宽。
  static const int prefetchAhead = 8;

  HttpServer? _server;
  bool _starting = false;

  /// 分片缓存：key = 分片的绝对 URL。
  final Map<String, Uint8List> _cache = <String, Uint8List>{};
  int _cacheBytes = 0;

  /// 正在下载的分片：同一片被请求多次时共享同一个 Future，避免重复拉。
  final Map<String, Future<Uint8List?>> _inflight =
      <String, Future<Uint8List?>>{};

  /// playlist 地址 → 分片列表（用于预取）。
  final Map<String, List<String>> _playlists = <String, List<String>>{};

  /// 分片 URL → 它所属的 playlist（反查，用于触发预取）。
  final Map<String, String> _segToPlaylist = <String, String>{};

  /// 预取游标：playlist 地址 → 下一个该预取的分片下标。
  final Map<String, int> _cursors = <String, int>{};

  /// 正在跑预取的 playlist，防重入。
  final Set<String> _pumping = <String>{};

  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..idleTimeout = const Duration(seconds: 30);

  /// 实际对外端口（未启动时为 0）。
  int get port => _server?.port ?? 0;

  bool get ready => _server != null;

  // ---------------------------------------------------------------------------
  // 生命周期
  // ---------------------------------------------------------------------------

  Future<void> start() async {
    if (_server != null || _starting) return;
    _starting = true;
    try {
      // 端口传 0 = 让系统分配，避免和用户其它程序抢固定端口
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.autoCompress = false;
      _server = server;
      KazumiLogger().i('HlsProxy: 已启动，监听 127.0.0.1:${server.port}');
      unawaited(_serve(server));
    } catch (error) {
      KazumiLogger().w('HlsProxy: 启动失败，将退化为直连', error: error);
      _server = null;
    } finally {
      _starting = false;
    }
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    try {
      await server?.close(force: true);
    } catch (_) {}
    _cache.clear();
    _inflight.clear();
    _playlists.clear();
    _cursors.clear();
    _cacheBytes = 0;
  }

  // ---------------------------------------------------------------------------
  // 对外：URL 包装
  // ---------------------------------------------------------------------------

  /// 把 HLS 播放地址换成走代理的地址；不满足条件时**原样返回**。
  ///
  /// 只在三种情况下包装：代理已启动、是 http(s) 地址、是 `.m3u8`（含 query）。
  /// 其余（本地文件、直链 mp4、代理没起来）一律直连 —— 宁可没提速，不能播不了。
  String wrap(String url) {
    if (!ready) return url;
    if (!url.startsWith('http://') && !url.startsWith('https://')) return url;
    if (!url.contains('.m3u8')) return url;
    return 'http://127.0.0.1:$port/p?u=${_encode(url)}';
  }

  // ---------------------------------------------------------------------------
  // HTTP 服务
  // ---------------------------------------------------------------------------

  Future<void> _serve(HttpServer server) async {
    await for (final request in server) {
      unawaited(_handle(request));
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final target = _decode(request.uri.queryParameters['u'] ?? '');
      if (target.isEmpty) {
        response.statusCode = HttpStatus.badRequest;
        await response.close();
        return;
      }

      if (request.uri.path == '/p') {
        final text = await _fetchPlaylist(target);
        if (text == null) {
          response.statusCode = HttpStatus.badGateway;
          await response.close();
          return;
        }
        final bytes = utf8.encode(text);
        response.headers.contentType =
            ContentType('application', 'vnd.apple.mpegurl', charset: 'utf-8');
        response.headers.contentLength = bytes.length;
        response.add(bytes);
        await response.close();
        return;
      }

      // 分片（含 init 段、加密 key —— 都走同一个入口）
      final data = await _segment(target);
      if (data == null) {
        response.statusCode = HttpStatus.badGateway;
        await response.close();
        return;
      }
      response.headers.contentType = _contentTypeOf(target);
      response.headers.contentLength = data.length;
      response.add(data);
      await response.close();
    } catch (error) {
      KazumiLogger().w('HlsProxy: 处理请求失败', error: error);
      try {
        response.statusCode = HttpStatus.internalServerError;
        await response.close();
      } catch (_) {}
    }
  }

  ContentType _contentTypeOf(String url) {
    final path = url.split('?').first.toLowerCase();
    if (path.endsWith('.ts')) return ContentType('video', 'mp2t');
    if (path.endsWith('.m4s') || path.endsWith('.mp4')) {
      return ContentType('video', 'mp4');
    }
    if (path.endsWith('.m3u8')) {
      return ContentType('application', 'vnd.apple.mpegurl', charset: 'utf-8');
    }
    // key 文件、webvtt 之类：交给对端按二进制处理
    return ContentType.binary;
  }

  // ---------------------------------------------------------------------------
  // playlist 重写
  // ---------------------------------------------------------------------------

  /// 拉取并重写 playlist。失败返回 null（调用方转 502，mpv 会重试/降级）。
  Future<String?> _fetchPlaylist(String url) async {
    final raw = await _getString(url);
    if (raw == null) return null;
    if (!raw.contains('#EXTM3U')) return null;

    final base = Uri.parse(url);
    final out = <String>[];
    final segments = <String>[];
    var isMaster = false;

    for (final line in raw.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) {
        out.add(line);
        continue;
      }
      if (trimmed.startsWith('#')) {
        // EXT-X-KEY / EXT-X-MAP 里有 URI="..."，必须一起改写，
        // 否则解密 key 和 init 段会绕过代理、甚至在直连时拿不到。
        if (trimmed.contains('URI="')) {
          out.add(_rewriteUriAttribute(trimmed, base));
        } else {
          if (trimmed.startsWith('#EXT-X-STREAM-INF')) isMaster = true;
          out.add(line);
        }
        continue;
      }

      // 裸行 = 子 playlist（master 里）或分片（media 里）
      final abs = base.resolve(trimmed).toString();
      if (isMaster) {
        out.add('http://127.0.0.1:$port/p?u=${_encode(abs)}');
      } else {
        segments.add(abs);
        out.add('http://127.0.0.1:$port/s?u=${_encode(abs)}');
      }
    }

    if (segments.isNotEmpty) {
      _playlists[url] = segments;
      _cursors[url] = 0;
      for (final seg in segments) {
        _segToPlaylist[seg] = url;
      }
      unawaited(_pumpOnce(url));
    }
    return out.join('\n');
  }

  /// 改写 `#EXT-X-KEY:...URI="xxx"` / `#EXT-X-MAP:...URI="xxx"` 里的地址。
  String _rewriteUriAttribute(String line, Uri base) {
    return line.replaceAllMapped(
      RegExp(r'URI="([^"]+)"'),
      (m) {
        final original = m.group(1)!;
        final abs = base.resolve(original).toString();
        final proxied = abs.contains('.m3u8')
            ? 'http://127.0.0.1:$port/p?u=${_encode(abs)}'
            : 'http://127.0.0.1:$port/s?u=${_encode(abs)}';
        return 'URI="$proxied"';
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 分片获取与预取
  // ---------------------------------------------------------------------------

  /// 取一个分片：缓存命中直接给；否则立刻下载（顺带补满预取窗口）。
  Future<Uint8List?> _segment(String url) async {
    // 每来一个分片请求，就把窗口往前补满（不等结果，避免拖慢这次响应）
    final owner = _segToPlaylist[url];
    if (owner != null) {
      unawaited(_pumpOnce(owner));
    }

    final cached = _cache[url];
    if (cached != null) return cached;

    final existing = _inflight[url];
    if (existing != null) return existing;

    final future = _download(url);
    _inflight[url] = future;
    try {
      final data = await future;
      if (data != null) _put(url, data);
      return data;
    } finally {
      _inflight.remove(url);
    }
  }

  Future<Uint8List?> _download(String url) async {
    try {
      return await _getBytes(url);
    } catch (error) {
      KazumiLogger().w('HlsProxy: 分片下载失败 $url', error: error);
      return null;
    }
  }

  void _put(String url, Uint8List data) {
    if (_cacheBytes + data.length > maxCacheBytes) {
      // 原型策略：整体清空。播放器会重新请求当前片，代价是短暂卡一下。
      _cache.clear();
      _cacheBytes = 0;
    }
    _cache[url] = data;
    _cacheBytes += data.length;
  }

  /// 补满一次预取窗口就返回。
  ///
  /// ⚠️ 刻意**不做无限循环**：VOD 的 playlist 动辄几千片（实测某片 3048 片），
  /// 一路预取到底会让代理在用户刚看到第 10 分钟时就已经下到片尾 ——
  /// 既白烧带宽，又会把 160MB 缓存反复撑爆、清空。
  /// 所以改成「mpv 每请求一片，就往前补满一个窗口」，下载量跟随播放进度。
  Future<void> _pumpOnce(String playlistUrl) async {
    if (_pumping.contains(playlistUrl)) return;
    _pumping.add(playlistUrl);
    try {
      final segments = _playlists[playlistUrl];
      if (segments == null || segments.isEmpty) return;

      var cursor = _cursors[playlistUrl] ?? 0;
      if (cursor >= segments.length) return;

      // 从游标往后找最多 prefetchConcurrency 个「既没缓存也没在飞」的分片。
      // 搜索距离用 prefetchAhead 封顶：万一窗口里有空洞（某片已在飞但还没完成），
      // 不加上限会一直往后探，变成变相的无限预取。
      final batch = <String>[];
      var probe = cursor;
      final limit = cursor + prefetchAhead;
      while (probe < segments.length &&
          probe < limit &&
          batch.length < prefetchConcurrency) {
        final url = segments[probe];
        if (!_cache.containsKey(url) && !_inflight.containsKey(url)) {
          batch.add(url);
        }
        probe++;
      }
      _cursors[playlistUrl] = probe;
      if (batch.isEmpty) return;

      await Future.wait(
        batch.map((url) async {
          if (_inflight.containsKey(url) || _cache.containsKey(url)) return;
          final future = _download(url);
          _inflight[url] = future;
          try {
            final data = await future;
            if (data != null) _put(url, data);
          } finally {
            _inflight.remove(url);
          }
        }),
      );
    } finally {
      _pumping.remove(playlistUrl);
    }
  }

  // ---------------------------------------------------------------------------
  // HTTP 工具
  // ---------------------------------------------------------------------------

  Future<String?> _getString(String url) async {
    final bytes = await _getBytes(url);
    if (bytes == null) return null;
    return utf8.decode(bytes, allowMalformed: true);
  }

  Future<Uint8List?> _getBytes(String url) async {
    final uri = Uri.parse(url);
    final request = await _client.getUrl(uri);
    request.headers.set(HttpHeaders.userAgentHeader,
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36');
    // 采集站 CDN 常不看 Referer，但带上更稳
    request.headers.set(HttpHeaders.refererHeader, '${uri.scheme}://${uri.host}/');
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>();
      return null;
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static String _encode(String value) =>
      base64Url.encode(utf8.encode(value)).replaceAll('=', '');

  static String _decode(String value) {
    if (value.isEmpty) return '';
    try {
      final normalized = base64Url.normalize(value);
      return utf8.decode(base64Url.decode(normalized));
    } catch (_) {
      return '';
    }
  }
}
