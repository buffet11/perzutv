import 'package:dio/dio.dart';
import 'package:perzutv/modules/movie/movie_source.dart';
import 'package:perzutv/request/core/dio_factory.dart';
import 'package:perzutv/services/logging/logger.dart';
import 'package:perzutv/services/movie/movie_source_manager.dart';
import 'package:perzutv/services/movie/source_catalog_parser.dart';
import 'package:perzutv/services/movie/source_catalog_state.dart';
import 'package:perzutv/services/movie/source_health.dart';
import 'package:perzutv/services/storage/storage.dart';

/// 一次目录刷新的结果（给设置页做提示用）。
class SourceCatalogRefreshResult {
  final bool ok;

  /// 没到期、压根没发请求
  final bool skipped;

  final String message;

  const SourceCatalogRefreshResult({
    required this.ok,
    this.skipped = false,
    required this.message,
  });
}

/// 远端影视源目录。
///
/// ## 为什么要它
///
/// 内置源名单原来写死在 `builtin_movie_sources.dart` 里 —— 改一个源要重新构建、
/// 重新发一版安装包。而采集源的生命周期很短：实测两个月里光速 / 金鹰 / 豪华 /
/// 百度 / 速播 先后挂掉，量子 / 非凡 又恢复过。每一次变动都等发版不现实。
///
/// 做法（借鉴 KazumiRules 的插件商店）：仓库里放一份 `docs/sources.json`，
/// App 每天最多拉一次；拉到了就以它为准更新内置源定义（**保留用户的启用开关**），
/// 拉不到就继续用上次缓存的，再没有才退回代码里的兜底名单。
///
/// ## 镜像回退
///
/// 依次试 [defaultUrls]：GitHub raw（直连）→ jsDelivr CDN → jsDelivr 备用节点。
/// 单个地址超时 [fetchTimeout] 就换下一个；全部失败只记日志、保留现有列表，
/// 不会把用户的源清空。
///
/// ## 和内置兜底名单的关系
///
/// 代码里的 11 个源只是**首次安装 / 离线 / 拉取失败**时的兜底。一旦远端目录
/// 拉取成功过，`builtinMovieSources()` 就返回远端定义（见 builtin_movie_sources.dart）。
/// 目录里删掉某个 `builtin_*` 源 → 下次同步时该源从列表移除；
/// 目录里改 `api` / `name` / `highQuality` → 覆盖到已有条目，并清掉该源的
/// 健康记录（旧地址的"连续失败"不该继续压着新地址）。
class RemoteSourceCatalog {
  RemoteSourceCatalog._();

  /// 目录地址候选，按顺序回退。
  ///
  /// 文件放在仓库的 `docs/sources.json` —— 改完推送 main 即生效，不用发版。
  /// ⚠️ 如果以后换了托管位置（自有服务器 / 对象存储），改这里即可。
  static const List<String> defaultUrls = [
    'https://raw.githubusercontent.com/buffet11/perzutv/main/docs/sources.json',
    'https://cdn.jsdelivr.net/gh/buffet11/perzutv@main/docs/sources.json',
    'https://testingcf.jsdelivr.net/gh/buffet11/perzutv@main/docs/sources.json',
  ];

  /// 自动刷新间隔：每天最多一次（启动时后台静默检查）。
  static const Duration refreshInterval = Duration(hours: 24);

  /// 单个地址的请求超时。三个地址都挂时最坏等 3×6=18 秒 —— 后台跑，不卡界面。
  static const Duration fetchTimeout = Duration(seconds: 6);

  static const String _kRaw = 'raw';
  static const String _kFetchedAt = 'fetchedAt';
  static const String _kFrom = 'from';

  /// 是否正在使用远端目录（false = 用代码里的兜底名单）
  static bool get usingRemote => SourceCatalogState.current != null;

  static String? get lastError => SourceCatalogState.lastError;

  /// 24 小时内成功拉过
  static bool get isFresh {
    final at = SourceCatalogState.fetchedAt;
    if (at == null) return false;
    return DateTime.now().difference(at) < refreshInterval;
  }

  /// 启动时同步调用（只读本地缓存、不发请求）：把上次成功拉到的目录装进内存。
  ///
  /// 必须在第一次 `MovieSourceManager.all()` 之前调用，否则第一次合并
  /// 会按兜底名单来（虽然下次刷新会再合并一次，但首次界面会闪一下旧名单）。
  static void loadFromCache() {
    try {
      final raw = GStorage.sourceCatalog.get(_kRaw);
      if (raw == null || raw.trim().isEmpty) return;
      final parsed = SourceCatalogParser.parse(raw);
      if (!parsed.ok) {
        KazumiLogger().w('SourceCatalog: 缓存的源目录无法解析（${parsed.error}），改用内置名单');
        return;
      }
      final data = parsed.data!;
      SourceCatalogState.current = data;
      final ms = int.tryParse(GStorage.sourceCatalog.get(_kFetchedAt) ?? '');
      SourceCatalogState.fetchedAt =
          (ms != null && ms > 0) ? DateTime.fromMillisecondsSinceEpoch(ms) : null;
      SourceCatalogState.fetchedFromUrl = GStorage.sourceCatalog.get(_kFrom);
      KazumiLogger().w(
        'SourceCatalog: 使用缓存的远端目录（${data.sources.length} 个源'
        '${data.updatedAt.isEmpty ? '' : '，目录日期 ${data.updatedAt}'}）',
      );
    } catch (e) {
      KazumiLogger().w('SourceCatalog: 读取缓存失败', error: e);
    }
  }

  /// 到期才刷新（启动时调用）。
  static Future<SourceCatalogRefreshResult> refreshIfStale() async {
    if (isFresh) {
      return const SourceCatalogRefreshResult(
        ok: true,
        skipped: true,
        message: '源目录已是最新',
      );
    }
    return refresh();
  }

  /// 强制刷新一次（设置页「更新源目录」用）。
  static Future<SourceCatalogRefreshResult> refresh() async {
    final errors = <String>[];
    for (final url in defaultUrls) {
      try {
        final response = await DioFactory.apiDio.get<String>(
          url,
          options: Options(
            responseType: ResponseType.plain,
            receiveTimeout: fetchTimeout,
            sendTimeout: fetchTimeout,
            headers: {
              'Accept': 'application/json',
              'Cache-Control': 'no-cache',
            },
          ),
        );
        final raw = response.data ?? '';
        final parsed = SourceCatalogParser.parse(raw);
        if (!parsed.ok) {
          errors.add('${_hostOf(url)}: ${parsed.error}');
          KazumiLogger().w('SourceCatalog: 目录解析失败 $url（${parsed.error}）');
          continue;
        }
        return _applyRemote(raw, parsed.data!, url);
      } catch (e) {
        errors.add('${_hostOf(url)}: ${_short(e)}');
        KazumiLogger().w('SourceCatalog: 拉取失败 $url（${_short(e)}）');
      }
    }

    final msg = errors.isEmpty ? '没有可用的目录地址' : errors.join('；');
    SourceCatalogState.lastError = msg;
    KazumiLogger().w('SourceCatalog: 所有镜像都失败：$msg');
    return const SourceCatalogRefreshResult(
      ok: false,
      message: '更新失败（继续使用现有源列表）',
    );
  }

  /// 清掉远端目录缓存，退回代码里的兜底名单。
  ///
  /// 留这个出口的理由跟「清除源健康记录」一样：目录是远端下发的，万一下发了
  /// 一份错的（比如把可用源的 api 写错了），用户得有个手动还原的办法。
  static void clearCache() {
    try {
      GStorage.sourceCatalog.delete(_kRaw);
      GStorage.sourceCatalog.delete(_kFetchedAt);
      GStorage.sourceCatalog.delete(_kFrom);
    } catch (e) {
      KazumiLogger().w('SourceCatalog: 清除缓存失败', error: e);
    }
    SourceCatalogState.reset();
    MovieSourceManager.onCatalogChanged();
    KazumiLogger().w('SourceCatalog: 已清除远端目录，恢复使用内置名单');
  }

  static SourceCatalogRefreshResult _applyRemote(
    String raw,
    SourceCatalogData data,
    String url,
  ) {
    // 先拿一份合并前的定义快照（旧目录/兜底名单），用来判断哪些源的地址变了
    final before = _signature(MovieSourceManager.all());

    final now = DateTime.now();
    SourceCatalogState.current = data;
    SourceCatalogState.fetchedAt = now;
    SourceCatalogState.fetchedFromUrl = url;
    SourceCatalogState.lastError = null;

    try {
      GStorage.sourceCatalog.put(_kRaw, raw);
      GStorage.sourceCatalog.put(_kFetchedAt, now.millisecondsSinceEpoch.toString());
      GStorage.sourceCatalog.put(_kFrom, url);
    } catch (e) {
      KazumiLogger().w('SourceCatalog: 写缓存失败（本次仍生效）', error: e);
    }

    // 内存缓存失效 → 重新从 Hive 读、按新目录合并落盘
    MovieSourceManager.onCatalogChanged();

    final after = _signature(MovieSourceManager.all());
    for (final entry in after.entries) {
      if (!entry.key.startsWith(SourceCatalogParser.builtinKeyPrefix)) continue;
      if (before[entry.key] != entry.value) {
        // 地址/名字/分组变了：旧的连续失败/冷却记录作废
        SourceHealthStore.reset(entry.key);
      }
    }

    final changed = before.length != after.length ||
        before.entries.any((e) => after[e.key] != e.value);

    KazumiLogger().w(
      'SourceCatalog: 已从远端更新（${data.sources.length} 个源，'
      '目录日期 ${data.updatedAt.isEmpty ? '未知' : data.updatedAt}）← $url'
      '${changed ? '' : '（内容无变化）'}',
    );
    return SourceCatalogRefreshResult(
      ok: true,
      message: changed
          ? '源目录已更新（${data.sources.length} 个源）'
          : '源目录已是最新（${data.sources.length} 个源）',
    );
  }

  /// 判断"定义是否变了"用的签名：只看内置源的定义字段，不含启用开关/顺序等用户状态。
  static Map<String, String> _signature(List<MovieSource> list) {
    final out = <String, String>{};
    for (final s in list) {
      if (!s.key.startsWith(SourceCatalogParser.builtinKeyPrefix)) continue;
      out[s.key] = '${s.name}|${s.api}|${s.highQuality}';
    }
    return out;
  }

  static String _hostOf(String url) {
    try {
      return Uri.parse(url).host;
    } catch (_) {
      return url;
    }
  }

  static String _short(Object e) {
    final s = e.toString();
    return s.length <= 80 ? s : '${s.substring(0, 80)}…';
  }
}
