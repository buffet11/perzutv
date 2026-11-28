import 'dart:async';

import 'package:perzutv/modules/movie/builtin_movie_sources.dart';
import 'package:perzutv/modules/movie/movie_item.dart';
import 'package:perzutv/modules/movie/movie_source.dart';
import 'package:perzutv/request/apis/apple_cms_api.dart';
import 'package:perzutv/services/movie/source_health.dart';

/// 某个源在这次搜索里失败了。
///
/// **UI 必须把它展示出来** —— 否则用户会以为「搜不到就是没有这部电影」，
/// 而实际可能只是某个源超时了。这是 LibreTV 已经做对的事。
class SourceFailure {
  final String sourceKey;
  final String sourceName;
  final String message;

  const SourceFailure({
    required this.sourceKey,
    required this.sourceName,
    required this.message,
  });

  @override
  String toString() => '$sourceName: $message';
}

/// 一次聚合搜索的结果。
class SearchOutcome {
  final String keyword;
  final List<MovieSearchItem> items;
  final List<SourceFailure> failures;

  /// 参与本次搜索的源数量
  final int sourceCount;

  /// 因为「近期连续失败」被暂时跳过的源名。
  ///
  /// 和 [failures] 分开的原因：这些源**这次根本没发请求**，
  /// 不是"失败了"。混在一起会让用户以为它们又挂了。
  final List<String> skippedSources;

  const SearchOutcome({
    required this.keyword,
    required this.items,
    required this.failures,
    required this.sourceCount,
    this.skippedSources = const [],
  });

  bool get isEmpty => items.isEmpty;

  /// 全部源都失败了（区别于「都成功但没结果」）
  bool get allFailed => sourceCount > 0 && failures.length == sourceCount;

  /// 所有启用的源都在冷却里，这次一个请求都没发出去。
  bool get allSkipped => sourceCount == 0 && skippedSources.isNotEmpty;

  @override
  String toString() =>
      'SearchOutcome("$keyword", ${items.length} 条, '
      '${failures.length}/$sourceCount 源失败, '
      '跳过 ${skippedSources.length} 个)';
}

/// 跨源聚合搜索。
class MovieSearchService {
  MovieSearchService._();

  /// 每个源最多翻几页。
  ///
  /// LibreTV 用 5。这里默认 3 —— 苹果CMS 的搜索质量一般，第一页通常就有
  /// 十几条，再往后翻多为同片的不同清晰度/年份版本；而每多一页就多一轮请求，
  /// 对慢源（实测暴风资源单次 17s）是成倍的等待。需要更多时传参即可。
  static const defaultMaxPages = 3;

  /// 并发搜索所有启用的源。
  ///
  /// 单源失败只记入 [SearchOutcome.failures]，不影响其它源。
  static Future<SearchOutcome> searchAll(
    String keyword, {
    List<MovieSource>? sources,
    int maxPages = defaultMaxPages,
    bool ignoreHealth = false,
  }) async {
    final kw = keyword.trim();
    if (kw.isEmpty) {
      return const SearchOutcome(
        keyword: '',
        items: [],
        failures: [],
        sourceCount: 0,
      );
    }

    final enabled = (sources ?? builtinMovieSources())
        .where((s) => s.enabled && s.isUsable)
        .toList();

    // 近期连续失败的源这次不请求。
    //
    // 这一步是搜索快慢的关键：搜索是**等全部源返回**的（Future.wait），
    // 而死源每个都要等满 8 秒超时。实测本机常年有 5~8 个源在这个状态，
    // 于是每次搜索白等 8 秒起。跳过它们不影响结果 —— 它们本来就返回不了东西。
    //
    // 注意这里是**软跳过**：不改用户设置里的启用状态；冷却到期会自动放回来
    // 重试一次（见 SourceHealthStore 的指数退避说明）。
    final skippedNames = <String>[];
    final active = <MovieSource>[];
    for (final source in enabled) {
      if (!ignoreHealth && SourceHealthStore.shouldSkip(source.key)) {
        skippedNames.add(source.name);
      } else {
        active.add(source);
      }
    }

    final collected = <MovieSearchItem>[];
    final failures = <SourceFailure>[];

    await Future.wait(active.map((source) async {
      final watch = Stopwatch()..start();
      try {
        collected.addAll(await _searchOneSource(source, kw, maxPages));
        SourceHealthStore.recordSuccess(source.key, watch.elapsedMilliseconds);
      } catch (e) {
        // 「搜到 0 条」不算失败 —— 那是源正常工作但没有这部片，
        // 走的是上面那条路径。只有抛异常（超时/连不上/返回垃圾）才算失败。
        SourceHealthStore.recordFailure(
          source.key,
          elapsedMs: watch.elapsedMilliseconds,
        );
        failures.add(SourceFailure(
          sourceKey: source.key,
          sourceName: source.name,
          message: _describeError(e),
        ));
      }
    }));

    return SearchOutcome(
      keyword: kw,
      items: _dedupeAndSort(collected, kw),
      failures: failures,
      sourceCount: active.length,
      skippedSources: skippedNames,
    );
  }

  /// 单个源拉前 N 页。
  static Future<List<MovieSearchItem>> _searchOneSource(
    MovieSource source,
    String keyword,
    int maxPages,
  ) async {
    final first = await AppleCmsApi.search(source, keyword, 1);
    final result = <MovieSearchItem>[...first.items];

    // pagecount 缺失（0）时按 maxPages 走 —— 有的源不返回这个字段
    final limit = first.pageCount > 0
        ? (first.pageCount < maxPages ? first.pageCount : maxPages)
        : maxPages;

    for (var page = 2; page <= limit; page++) {
      final next = await AppleCmsApi.search(source, keyword, page);
      if (next.items.isEmpty) break;
      result.addAll(next.items);
    }

    return result;
  }

  /// 去重 + 排序。
  ///
  /// 去重键是 `sourceKey:vodId` —— 同一个影片在不同源里是不同条目，
  /// 我们保留它们（这本来就是「多源」的价值：一条线路挂了还能换源）。
  /// 真正要去的是同源内的重复。
  static List<MovieSearchItem> _dedupeAndSort(
    List<MovieSearchItem> items,
    String keyword,
  ) {
    final seen = <String>{};
    final unique = <MovieSearchItem>[];
    for (final item in items) {
      if (seen.add(item.uniqueKey)) unique.add(item);
    }

    final exact = keyword.toLowerCase();

    unique.sort((a, b) {
      // 1. 标题精确命中优先
      final aExact = a.name.toLowerCase() == exact;
      final bExact = b.name.toLowerCase() == exact;
      if (aExact != bExact) return aExact ? -1 : 1;

      // 2. 标题以关键词开头次之
      final aStarts = a.name.toLowerCase().startsWith(exact);
      final bStarts = b.name.toLowerCase().startsWith(exact);
      if (aStarts != bStarts) return aStarts ? -1 : 1;

      // 3. 有评分的优先
      final aScore = a.scoreValue;
      final bScore = b.scoreValue;
      if ((aScore != null) != (bScore != null)) return aScore != null ? -1 : 1;

      // 4. 有海报的优先（无海报的条目在 UI 上是空白块，观感很差）
      final aPic = a.pic.isNotEmpty;
      final bPic = b.pic.isNotEmpty;
      if (aPic != bPic) return aPic ? -1 : 1;

      // 5. 年份新的优先
      final aYear = a.yearValue ?? 0;
      final bYear = b.yearValue ?? 0;
      if (aYear != bYear) return bYear.compareTo(aYear);

      return a.name.compareTo(b.name);
    });

    return unique;
  }

  static String _describeError(Object error) {
    final text = error.toString();
    if (text.length <= 120) return text;
    return '${text.substring(0, 120)}…';
  }
}
