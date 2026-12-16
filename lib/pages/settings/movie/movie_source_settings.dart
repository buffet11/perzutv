import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:perzutv/bean/dialog/dialog_helper.dart';
import 'package:perzutv/bean/settings/settings_detail_scaffold.dart';
import 'package:perzutv/bean/settings/settings_list.dart';
import 'package:perzutv/modules/movie/builtin_movie_sources.dart';
import 'package:perzutv/modules/movie/movie_source.dart';
import 'package:perzutv/pages/settings/movie/movie_source_edit_dialog.dart';
import 'package:perzutv/services/movie/movie_source_manager.dart';
import 'package:perzutv/services/movie/remote_source_catalog.dart';
import 'package:perzutv/services/movie/source_health.dart';

/// 影视源管理。
///
/// 能力：增 / 删 / 改、启用停用、单源探活、批量导入导出、URL 订阅。
/// 拖拽排序暂未做（列表较长时拖拽体验不稳，先按 order 展示，靠「置顶」按钮调）。
class MovieSourceSettingsPage extends StatefulWidget {
  const MovieSourceSettingsPage({super.key});

  @override
  State<MovieSourceSettingsPage> createState() => _MovieSourceSettingsPageState();
}

class _MovieSourceSettingsPageState extends State<MovieSourceSettingsPage> {
  List<MovieSource> _sources = const [];

  /// 高画质源总开关。字段初值只是占位，真实值在 initState 里从存储读
  /// （`SettingsKeys.enableHighQualityMovieSources` 默认 true）。
  bool _highQualityEnabled = false;

  /// 正在探活的源 key
  final Set<String> _probing = {};

  /// 探活结果（key -> 显示文案）
  final Map<String, String> _probeLabels = {};

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    setState(() {
      _sources = MovieSourceManager.all();
      _highQualityEnabled = MovieSourceManager.highQualityEnabled;
    });
  }

  Future<void> _toggleHighQuality(bool value) async {
    await MovieSourceManager.setHighQualityEnabled(value);
    if (!mounted) return;
    _reload();
  }

  // ---------------------------------------------------------------- 操作

  Future<void> _add() async {
    final result = await showMovieSourceEditDialog(context);
    if (result == null) return;
    final created = MovieSourceManager.add(
      name: result.name,
      api: result.api,
      detail: result.detail,
      isAdult: result.isAdult,
    );
    if (created == null) {
      KazumiDialog.showToast(message: '添加失败：该接口地址已存在');
      return;
    }
    _reload();
  }

  Future<void> _edit(MovieSource source) async {
    final result = await showMovieSourceEditDialog(context, existing: source);
    if (result == null) return;
    MovieSourceManager.update(result);
    _reload();
  }

  Future<void> _remove(MovieSource source) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除影视源'),
        content: Text('确定删除「${source.name}」吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    MovieSourceManager.remove(source.key);
    _reload();
  }

  Future<void> _probe(MovieSource source) async {
    setState(() => _probing.add(source.key));
    final result = await MovieSourceManager.probe(source);
    if (!mounted) return;
    setState(() {
      _probing.remove(source.key);
      _probeLabels[source.key] = result.label;
    });
  }

  Future<void> _probeAll() async {
    final targets = _sources.where((s) => s.enabled).toList();
    if (targets.isEmpty) {
      KazumiDialog.showToast(message: '没有启用的源');
      return;
    }
    setState(() => _probing.addAll(targets.map((s) => s.key)));
    final results = await MovieSourceManager.probeAll(targets);
    if (!mounted) return;
    setState(() {
      _probing.removeAll(targets.map((s) => s.key));
      results.forEach((key, r) => _probeLabels[key] = r.label);
    });
    _reload();
  }

  Future<void> _import() async {
    final payload = await showMovieSourceImportDialog(context);
    if (payload == null) return;
    final added = MovieSourceManager.mergeImport(payload.sources);
    _reload();
    KazumiDialog.showToast(
      message: added > 0 ? '已导入 $added 个源' : '没有新源可导入（都已存在）',
    );
  }

  Future<void> _export() async {
    final json = MovieSourceManager.toSourceListJson(_sources);
    await Clipboard.setData(ClipboardData(text: json));
    if (!mounted) return;
    KazumiDialog.showToast(message: '已复制到剪贴板（LibreTV 兼容格式）');
  }

  void _restoreBuiltin() {
    MovieSourceManager.restoreBuiltin();
    _reload();
    KazumiDialog.showToast(message: '已恢复内置源');
  }

  /// 清除自动记录的源健康状态。
  ///
  /// 为什么要留这个出口：跳过是程式自动判定的（连续失败 3 次 → 冷却 10 分钟起），
  /// 判定会错 —— 典型场景是换网络、开代理之后，之前那些"连不上"的源其实已经好了，
  /// 但记录还压着它。这时候手动清一次，立刻全部重新参与搜索。
  Future<void> _resetHealth() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清除源健康记录'),
        content: const Text(
          '应用会记住哪些源最近一直失败，搜索时暂时不请求它们，'
          '避免每次白等 8 秒超时。\n\n'
          '清除后所有源会立刻重新参与搜索（可能又会变慢一轮）。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    SourceHealthStore.resetAll();
    KazumiDialog.showToast(message: '已清除，下次搜索会重新请求全部源');
  }

  /// 手动刷新远端源目录（仓库 `docs/sources.json`）。
  ///
  /// 平时每天启动会自动检查一次；这里给的是"等不及 / 刚改完目录想立刻验证"的出口。
  Future<void> _refreshCatalog() async {
    final result = await RemoteSourceCatalog.refresh();
    if (!mounted) return;
    _reload();
    KazumiDialog.showToast(message: result.message);
  }

  /// 清掉远端目录缓存，退回安装包里的兜底名单。
  ///
  /// 留这个出口的理由跟「清除源健康记录」一样：目录是远端下发的，
  /// 万一下发了一份错的（例如把可用源的 api 写错了），得能手动还原。
  Future<void> _clearCatalog() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清除远端源目录'),
        content: const Text(
          '远端源目录会覆盖内置源的名字、接口地址和高画质分组。\n\n'
          '清除后改用安装包内置的名单，直到下次成功更新目录。'
          '你添加的自定义源不受影响。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    RemoteSourceCatalog.clearCache();
    _reload();
    KazumiDialog.showToast(message: '已清除远端目录，改用内置名单');
  }

  // ---------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    final normal = _sources.where((s) => !s.highQuality).toList();
    final highQuality = _sources.where((s) => s.highQuality).toList();

    // 实际参与搜索的源：普通源按自己的开关，高画质源还要过总开关
    int participating(List<MovieSource> list) => list
        .where((s) => s.enabled && (!s.highQuality || _highQualityEnabled))
        .length;
    final enabledCount = participating(normal) + participating(highQuality);

    return SettingsDetailScaffold(
      title: const Text('影视源'),
      actions: [
        IconButton(
          tooltip: '添加',
          onPressed: _add,
          icon: const Icon(Icons.add_rounded),
        ),
        PopupMenuButton<String>(
          tooltip: '更多',
          onSelected: (value) {
            switch (value) {
              case 'probe':
                _probeAll();
              case 'import':
                _import();
              case 'export':
                _export();
              case 'restore':
                _restoreBuiltin();
              case 'resetHealth':
                _resetHealth();
              case 'refreshCatalog':
                _refreshCatalog();
              case 'clearCatalog':
                _clearCatalog();
            }
          },
          itemBuilder: (context) => const [
            PopupMenuItem(value: 'probe', child: Text('批量探活')),
            PopupMenuItem(value: 'import', child: Text('导入…')),
            PopupMenuItem(value: 'export', child: Text('导出到剪贴板')),
            PopupMenuItem(value: 'restore', child: Text('恢复内置源')),
            PopupMenuItem(value: 'resetHealth', child: Text('清除源健康记录')),
            PopupMenuItem(value: 'refreshCatalog', child: Text('更新源目录')),
            PopupMenuItem(value: 'clearCatalog', child: Text('清除源目录缓存')),
          ],
        ),
      ],
      body: SettingsList(
        sections: [
          SettingsSection(
            title: Text('普通源 · ${normal.length} 个，${participating(normal)} 个参与搜索'),
            bottomInfo: const Text(
              '搜索会并发请求所有启用的源；某个源失败不影响其它源，'
              '失败情况会在搜索结果页列出。\n'
              '采集站的「云线路」给的是网页播放页，应用会自动从页面里解析出'
              '真实地址，不需要额外配置。平台页面（腾讯/爱奇艺等）需要'
              '「解析源」—— 那要自己填接口。',
              style: TextStyle(fontSize: 12),
            ),
            tiles: [
              for (final source in normal)
                _SourceTile(
                  source: source,
                  probing: _probing.contains(source.key),
                  probeLabel: _probeLabels[source.key],
                  onToggle: (value) {
                    MovieSourceManager.setEnabled(source.key, value);
                    _reload();
                  },
                  onTap: () => _edit(source),
                  onProbe: () => _probe(source),
                  onDelete: builtinMovieSourceKeys.contains(source.key)
                      ? null
                      : () => _remove(source),
                ),
            ],
          ),
          SettingsSection(
            title: Text(
              '高画质源 · ${highQuality.length} 个，'
              '${participating(highQuality)} 个参与搜索',
            ),
            bottomInfo: const Text(
              '这些源实测能给到 1920x1080；其余源多为 1080x608，有效像素约为前者的'
              '三分之一。代价是码率更高、更费流量 —— 带宽不够时反而更容易周期性'
              '卡顿（例如 360资源 码率 3.42 Mbps，实测带宽也就 3.5 Mbps 上下，'
              '几乎没有余量）。真遇到卡顿，换回普通源里的「量子资源」通常更流畅。\n'
              '关掉后它们完全不参与搜索；打开时仍可逐个停用。',
              style: TextStyle(fontSize: 12),
            ),
            tiles: [
              SettingsTile(
                title: const Text('启用高画质源'),
                description: Text(
                  _highQualityEnabled
                      ? '已启用 —— 搜索会多查这几个源，稍微慢一点'
                      : '当前关闭，搜索只用上面的普通源',
                ),
                trailing: Switch(
                  value: _highQualityEnabled,
                  onChanged: _toggleHighQuality,
                ),
              ),
              for (final source in highQuality)
                _SourceTile(
                  source: source,
                  probing: _probing.contains(source.key),
                  probeLabel: _probeLabels[source.key],
                  // 总开关关着时，单个开关操作了也不生效，直观上容易误解，
                  // 所以直接禁用它（打开总开关后就能单独调）。
                  enabledOverride: _highQualityEnabled,
                  onToggle: (value) {
                    MovieSourceManager.setEnabled(source.key, value);
                    _reload();
                  },
                  onTap: () => _edit(source),
                  onProbe: () => _probe(source),
                  onDelete: builtinMovieSourceKeys.contains(source.key)
                      ? null
                      : () => _remove(source),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SourceTile extends StatelessWidget {
  const _SourceTile({
    required this.source,
    required this.probing,
    required this.onToggle,
    required this.onTap,
    required this.onProbe,
    this.probeLabel,
    this.onDelete,
    this.enabledOverride,
  });

  final MovieSource source;
  final bool probing;
  final String? probeLabel;
  final ValueChanged<bool> onToggle;
  final VoidCallback onTap;
  final VoidCallback onProbe;

  /// 内置源不允许删除（传 null）
  final VoidCallback? onDelete;

  /// 上层总开关的状态。为 false 时这个源的开关不可操作。
  final bool? enabledOverride;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isBuiltin = builtinMovieSourceKeys.contains(source.key);
    final interactive = enabledOverride ?? true;

    final String status;
    if (probing) {
      status = '探活中…';
    } else if (probeLabel != null) {
      status = probeLabel!;
    } else if (source.lastLatencyMs >= 0 && source.lastOkAt > 0) {
      status = '上次 ${source.lastLatencyMs} ms';
    } else if (source.lastLatencyMs == -1 && source.lastOkAt == 0) {
      status = '未探活';
    } else {
      status = '上次失败';
    }

    final title = isBuiltin ? '${source.name}（内置）' : source.name;

    return SettingsTile(
      title: Text(title),
      description: Text(
        '${source.api}\n${interactive ? status : "高画质源已关闭"}',
      ),
      onPressed: (context) => onTap(),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: '探活',
            onPressed: probing ? null : onProbe,
            icon: probing
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.wifi_tethering_rounded, size: 20),
          ),
          Switch(
            value: source.enabled,
            onChanged: interactive ? onToggle : null,
          ),
          if (onDelete != null)
            IconButton(
              tooltip: '删除',
              onPressed: onDelete,
              icon: Icon(
                Icons.delete_outline_rounded,
                size: 20,
                color: theme.colorScheme.error,
              ),
            ),
        ],
      ),
    );
  }
}
