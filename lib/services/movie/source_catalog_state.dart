import 'package:perzutv/services/movie/source_catalog_parser.dart';

/// 当前生效的远端源目录（内存态）。
///
/// 单独一个文件是为了断开循环依赖：
///   `builtin_movie_sources.dart`（读这里） ← `remote_source_catalog.dart` → `movie_source_manager.dart`
/// 如果状态放在 `remote_source_catalog.dart`，builtin 要 import 它、它又要
/// import manager、manager 又 import builtin —— 三角形循环。
class SourceCatalogState {
  SourceCatalogState._();

  /// 当前生效的远端目录；null 表示没有（使用代码里的兜底名单）
  static SourceCatalogData? current;

  /// 上次成功拉取的时间
  static DateTime? fetchedAt;

  /// 上次成功拉取的地址（排查镜像问题用）
  static String? fetchedFromUrl;

  /// 最近一次失败原因（成功时清空）
  static String? lastError;

  static void reset() {
    current = null;
    fetchedAt = null;
    fetchedFromUrl = null;
    lastError = null;
  }
}
