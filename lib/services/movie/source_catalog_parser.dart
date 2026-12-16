import 'dart:convert';

import 'package:perzutv/modules/movie/movie_source.dart';

/// 远端源目录的解析结果。
class SourceCatalogData {
  /// 目录格式版本（与 [SourceCatalogParser.schemaVersion] 比较）
  final int schema;

  /// 目录维护者写的更新日期（仅展示/日志用）
  final String updatedAt;

  /// 备注（不参与逻辑）
  final String note;

  /// 内置源定义（顺序即默认展示顺序）
  final List<MovieSource> sources;

  const SourceCatalogData({
    required this.schema,
    required this.sources,
    this.updatedAt = '',
    this.note = '',
  });
}

class SourceCatalogParseResult {
  final SourceCatalogData? data;

  /// 失败原因（成功为 null）
  final String? error;

  /// 被跳过的条目数（字段不全 / 版本过高）
  final int skipped;

  const SourceCatalogParseResult({this.data, this.error, this.skipped = 0});

  bool get ok => data != null;

  @override
  String toString() => ok
      ? 'SourceCatalog(${data!.sources.length} 个源, schema=${data!.schema}, skipped=$skipped)'
      : 'SourceCatalog(错误: $error, skipped=$skipped)';
}

/// 远端源目录的**纯解析逻辑** —— 不碰网络、不依赖 Flutter。
///
/// 单独一个文件是为了能离线验证：对着真实 JSON 用 `dart run` 直接跑。
///
/// ## 目录格式
/// ```json
/// {
///   "schema": 1,
///   "updatedAt": "2026-12-16",
///   "note": "可选备注",
///   "sources": [
///     {"key": "builtin_dytt", "name": "电影天堂", "api": "http://caiji.dyttzyapi.com"},
///     {"key": "builtin_360", "name": "360资源", "api": "https://360zy.com", "highQuality": true}
///   ]
/// }
/// ```
///
/// 约定（校验时强制执行，违反的条目跳过而不是整个目录作废）：
///   - `key` 必须以 `builtin_` 开头 —— 远端目录只能增删改**内置源**，
///     不能借这个通道塞自定义源（自定义源归用户自己，见 MovieSourceManager）。
///   - `name` / `api` 非空，`api` 必须是 http(s)。
///   - 同名 key / 同 api 的重复条目只取第一条。
///   - 每条可带 `minClient`（默认 1）：大于 [clientLevel] 的条目被跳过，
///     留给更新版本的客户端用 —— 向前兼容（KazumiRules 靠每条规则一个 `api`
///     版本做同样的事，旧客户端遇到不认识的规则就拒绝，而不是整份目录打不开）。
class SourceCatalogParser {
  SourceCatalogParser._();

  /// 当前客户端支持的目录 schema 上限。超过就整份忽略（怕读错新格式）。
  static const int schemaVersion = 1;

  /// 客户端支持的条目级别（配合条目的 `minClient` 字段）。
  static const int clientLevel = 1;

  /// 一份目录最多接受多少条 —— 防手滑/ malicious 的大文件。
  static const int maxSources = 60;

  static const String builtinKeyPrefix = 'builtin_';

  static SourceCatalogParseResult parse(String raw) {
    final text = raw.trim();
    if (text.isEmpty) {
      return const SourceCatalogParseResult(error: '内容为空');
    }
    final cleaned = text.startsWith('\uFEFF') ? text.substring(1) : text;

    dynamic decoded;
    try {
      decoded = jsonDecode(cleaned);
    } catch (e) {
      return SourceCatalogParseResult(error: '不是合法 JSON: ${_short(e)}');
    }
    if (decoded is! Map) {
      return const SourceCatalogParseResult(error: '顶层必须是 JSON 对象');
    }

    final schema = (decoded['schema'] as num?)?.toInt() ?? 1;
    if (schema > schemaVersion) {
      return SourceCatalogParseResult(
        error: '目录格式版本为 $schema，当前客户端只支持到 $schemaVersion（需要升级应用）',
      );
    }

    final rawSources = decoded['sources'];
    if (rawSources is! List) {
      return const SourceCatalogParseResult(error: '缺少 sources 数组');
    }

    final out = <MovieSource>[];
    final seenKeys = <String>{};
    final seenApis = <String>{};
    var skipped = 0;

    for (final entry in rawSources) {
      if (out.length >= maxSources) {
        skipped++;
        continue;
      }
      if (entry is! Map) {
        skipped++;
        continue;
      }
      final json = Map<String, dynamic>.from(entry);

      final minClient = (json['minClient'] as num?)?.toInt() ?? 1;
      if (minClient > clientLevel) {
        // 新版本客户端才认识的条目：静默跳过，不算错误
        skipped++;
        continue;
      }

      final key = (json['key'] ?? '').toString().trim();
      final name = (json['name'] ?? '').toString().trim();
      final api = _normalizeApi((json['api'] ?? json['url'] ?? '').toString());
      if (!key.startsWith(builtinKeyPrefix) ||
          name.isEmpty ||
          api.isEmpty ||
          !(api.startsWith('http://') || api.startsWith('https://'))) {
        skipped++;
        continue;
      }
      if (!seenKeys.add(key)) {
        skipped++;
        continue;
      }
      if (!seenApis.add(api)) {
        skipped++;
        continue;
      }

      out.add(MovieSource(
        key: key,
        name: name,
        api: api,
        detail: (json['detail'] ?? '').toString().trim(),
        isAdult: json['isAdult'] == true,
        enabled: json['enabled'] != false,
        highQuality: json['highQuality'] == true,
        order: out.length,
      ));
    }

    if (out.isEmpty) {
      return SourceCatalogParseResult(
        error: '目录里没有可用的源（跳过了 $skipped 条）',
        skipped: skipped,
      );
    }

    return SourceCatalogParseResult(
      data: SourceCatalogData(
        schema: schema,
        updatedAt: (decoded['updatedAt'] ?? '').toString().trim(),
        note: (decoded['note'] ?? '').toString().trim(),
        sources: out,
      ),
      skipped: skipped,
    );
  }

  /// 与 `MovieSource.normalizedApi` 一致：去掉尾斜杠。只做最基本清洗，
  /// 不在这里补 `/api.php/provide/vod` —— 留给源对象自己处理。
  static String _normalizeApi(String raw) {
    var v = raw.trim();
    while (v.endsWith('/')) {
      v = v.substring(0, v.length - 1);
    }
    return v;
  }

  static String _short(Object e) {
    final s = e.toString();
    return s.length <= 60 ? s : '${s.substring(0, 60)}…';
  }
}
