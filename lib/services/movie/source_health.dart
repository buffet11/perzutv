import 'dart:convert';

import 'package:perzutv/services/logging/logger.dart';
import 'package:perzutv/services/storage/storage.dart';

/// 单个源的近期健康记录。
///
/// 字段设计参考 LibreTV 的 `sourceHealth`（ok / ms / failStreak /
/// disableCount / timestamp）—— 那是同类项目里已经被验证过够用的一组，
/// 直接在结构上对齐，省得自己再摸索。
class SourceHealth {
  /// 最近一次检测是否成功
  final bool ok;

  /// 最近一次成功时的耗时（毫秒）。失败时保留上一次成功的值，方便对比。
  final int ms;

  /// 连续失败次数。成功一次就清零。
  final int failStreak;

  /// 累计被判"连续失败"的次数。用来做指数退避：失败越多次，冷却越久。
  final int disableCount;

  /// 最近一次检测的时间戳（epoch ms）
  final int lastCheckMs;

  /// 最近一次失败的时间戳（epoch ms）。0 表示近期没失败过。
  final int lastFailMs;

  const SourceHealth({
    required this.ok,
    required this.ms,
    required this.failStreak,
    required this.disableCount,
    required this.lastCheckMs,
    required this.lastFailMs,
  });

  factory SourceHealth.fromJson(Map<String, dynamic> j) => SourceHealth(
        ok: j['ok'] == true,
        ms: (j['ms'] as num?)?.toInt() ?? 0,
        failStreak: (j['failStreak'] as num?)?.toInt() ?? 0,
        disableCount: (j['disableCount'] as num?)?.toInt() ?? 0,
        lastCheckMs: (j['lastCheckMs'] as num?)?.toInt() ?? 0,
        lastFailMs: (j['lastFailMs'] as num?)?.toInt() ?? 0,
      );

  Map<String, dynamic> toJson() => {
        'ok': ok,
        'ms': ms,
        'failStreak': failStreak,
        'disableCount': disableCount,
        'lastCheckMs': lastCheckMs,
        'lastFailMs': lastFailMs,
      };
}

/// 源健康记录：哪些源最近一直挂，搜索时该先跳过。
///
/// ## 为什么需要这个
///
/// 搜索是所有源**并行同时**发请求的，而 `Future.wait` 要等全部返回。
/// 采集站里总有几个是死的，每个都要等满 8 秒超时 —— 于是"每次搜索都白等 8 秒"，
/// 而且用户看到的是"没搜到"，不知道是源的问题。
///
/// 人工维护"停用名单"不管用：实测同一个源 10-23 全挂、11-28 又好了。
/// 源的状态是**滚动**的，所以只能让程序自己记、自己恢复。
///
/// ## 策略：软跳过 + 指数退避 + 自动恢复
///
/// - 连续失败 3 次 → 之后 [baseCooldown] 内**直接不请求它**（不动物理开关，
///   用户看到的仍是"启用"状态，只是暂时不参与）
/// - 冷却到期 → 放它进来试一次（half-open）。成功就彻底恢复，失败则冷却翻倍
/// - 冷却最长 [maxCooldown]，不会因为失败太多次就永久拉黑一个可能已经好起来的源
class SourceHealthStore {
  SourceHealthStore._();

  /// 连续失败多少次开始跳过。
  ///
  /// 取 3 而不是 1：采集站偶发超时很常见（本机实测同一源有时 0.9 秒、
  /// 有时 15 秒超时），一次失败就跳过会误伤还能用的源。
  static const int skipAfterFailures = 3;

  /// 首次冷却时长。
  static const Duration baseCooldown = Duration(minutes: 10);

  /// 冷却上限。到这个程度基本等于"这个源最近确实用不了"，
  /// 但仍保留每 [maxCooldown] 试一次的探活。
  static const Duration maxCooldown = Duration(minutes: 60);

  static int get _now => DateTime.now().millisecondsSinceEpoch;

  /// 读一个源的健康记录；没有记录返回 null。
  static SourceHealth? read(String sourceKey) {
    try {
      final raw = GStorage.sourceHealth.get(sourceKey);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      return SourceHealth.fromJson(Map<String, dynamic>.from(decoded));
    } catch (error) {
      // 单条记录坏了不能影响搜索，直接当没记录
      KazumiLogger().w('SourceHealth: 读取失败 $sourceKey', error: error);
      return null;
    }
  }

  /// 这个源现在该不该跳过。
  ///
  /// 只判断「连续失败够多 且 还在冷却期内」—— 冷却一过就放行，
  /// 让它有机会自己证明已经恢复。
  static bool shouldSkip(String sourceKey, {DateTime? now}) {
    final health = read(sourceKey);
    if (health == null) return false;
    if (health.failStreak < skipAfterFailures) return false;
    if (health.lastFailMs <= 0) return false;

    final current = (now ?? DateTime.now()).millisecondsSinceEpoch;
    final elapsed = current - health.lastFailMs;
    if (elapsed < 0) return false; // 时钟被改过，别据此拦人

    return elapsed < _cooldownFor(health.disableCount).inMilliseconds;
  }

  /// 批量筛出该跳过的源名，用于 UI 提示。
  static List<String> skippedNames(
    Map<String, String> keyToName, {
    DateTime? now,
  }) {
    final out = <String>[];
    keyToName.forEach((key, name) {
      if (shouldSkip(key, now: now)) out.add(name);
    });
    return out;
  }

  /// 记录一次成功：连续失败清零，退避等级也一起清掉。
  static void recordSuccess(String sourceKey, int elapsedMs) {
    final prev = read(sourceKey);
    final wasDegraded = (prev?.failStreak ?? 0) >= skipAfterFailures;
    _write(
      sourceKey,
      SourceHealth(
        ok: true,
        ms: elapsedMs,
        failStreak: 0,
        disableCount: 0,
        lastCheckMs: _now,
        lastFailMs: 0,
      ),
    );
    if (wasDegraded) {
      KazumiLogger().w('SourceHealth: $sourceKey 已恢复（此前连续失败，已解除跳过）');
    }
  }

  /// 记录一次失败：连续失败 +1，达到阈值时提升退避等级。
  static void recordFailure(String sourceKey, {int elapsedMs = 0}) {
    final prev = read(sourceKey);
    final streak = (prev?.failStreak ?? 0) + 1;
    final disableCount = streak >= skipAfterFailures
        ? (prev?.disableCount ?? 0) + 1
        : (prev?.disableCount ?? 0);

    _write(
      sourceKey,
      SourceHealth(
        ok: false,
        ms: elapsedMs > 0 ? elapsedMs : (prev?.ms ?? 0),
        failStreak: streak,
        disableCount: disableCount,
        lastCheckMs: _now,
        lastFailMs: _now,
      ),
    );

    if (streak == skipAfterFailures) {
      KazumiLogger().w(
        'SourceHealth: $sourceKey 连续失败 $streak 次，'
        '接下来 ${_cooldownFor(disableCount).inMinutes} 分钟内跳过该源'
        '（到期会自动放回来重试）',
      );
    }
  }

  /// 清掉某个源的健康记录（设置页「重置」用）。
  static void reset(String sourceKey) {
    try {
      GStorage.sourceHealth.delete(sourceKey);
    } catch (error) {
      KazumiLogger().w('SourceHealth: 清除失败 $sourceKey', error: error);
    }
  }

  /// 清掉全部记录。
  static void resetAll() {
    try {
      GStorage.sourceHealth.clear();
    } catch (error) {
      KazumiLogger().w('SourceHealth: 全部清除失败', error: error);
    }
  }

  /// 退避时长：首次 10 分钟，之后每升一级翻倍，封顶 60 分钟。
  ///
  /// 刻意不用 `clamp()` —— 它返回 `num`，而 `<<` 只接受 `int`，
  /// 写在这会直接编译不过。手写三元比加一次 `as int` 更能说明意图。
  static Duration _cooldownFor(int disableCount) {
    final rawLevel = disableCount <= 1 ? 0 : disableCount - 1;
    final level = rawLevel > 4 ? 4 : rawLevel;
    final minutes = baseCooldown.inMinutes * (1 << level);
    final capped =
        minutes > maxCooldown.inMinutes ? maxCooldown.inMinutes : minutes;
    return Duration(minutes: capped);
  }

  static void _write(String sourceKey, SourceHealth health) {
    try {
      GStorage.sourceHealth.put(sourceKey, jsonEncode(health.toJson()));
    } catch (error) {
      KazumiLogger().w('SourceHealth: 写入失败 $sourceKey', error: error);
    }
  }
}
