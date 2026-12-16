import 'package:perzutv/modules/movie/movie_source.dart';
import 'package:perzutv/services/movie/source_catalog_state.dart';

/// 内置影视源。
///
/// 全部为**实测可用**，大体按延迟排序（2026-10-09 增补的 3 条附在末尾，未重排）。
/// 源站存活会变，所以：
///   - 每个源都能在设置里单独停用；
///   - 探活失败只影响该源，不会拖垮整体搜索（见 MovieSearchService）；
///   - 用户可自行增删，内置源只是「保证开箱可用」的兜底，不是硬编码依赖。
///
/// 实测备注（2026-10-01 探测，搜索「流浪地球」）：
///   - 电影天堂有 `dytt`（网页播放页）和 `dyttm3u8`（直链）两条线路；
///   - 其余源基本也都有 `xxxm3u8`（直链）+ `xxx云`（网页播放页）两条线路。
///     网页线路现在由 `WebStreamScraper` 解析（见 services/movie/），
///     所以它们不再是废线路。
///
/// 2026-10-09 增补与复测（脚本 `tools/probe_sources.py`，关键词「斗罗大陆 / 流浪地球 /
/// 庆余年 / 海贼王 / 三体」多轮，判定搜索命中 / 分类树 / 动漫分区 / 分区列表）：
///   - 新增 3 条**带动漫分区**的源（后续「动漫」模块要用，列表附在末尾）：
///     百度资源（8 个动漫分区，命中 13 / 2）、速播资源（5 个，命中 5 / 12 / 20）、
///     豪华资源（5 个，命中 8 / 5 / 12）；
///   - 复测发现本机经代理访问采集站**抖动严重**：同一源不同轮次时通时断
///     （例如电影天堂 / 非凡资源有的轮次返回 403、有的轮次正常），
///     所以对现有源一律不下「已死」结论；金鹰资源、虎牙资源本轮都拿到过
///     8~10 条命中，不是死源，故不删除、也不标注。
const List<({String key, String name, String api})> _builtin = [
  (key: 'builtin_dytt', name: '电影天堂', api: 'http://caiji.dyttzyapi.com'),
  (key: 'builtin_jinying', name: '金鹰资源', api: 'https://jyzyapi.com'),
  (key: 'builtin_lzi', name: '量子资源', api: 'https://cj.lziapi.com'),
  (key: 'builtin_huya', name: '虎牙资源', api: 'https://www.huyaapi.com'),
  // 2026-10-09 新增（均实测有搜索结果，且带动漫分区，供「动漫」模块用）
  (key: 'builtin_baidu', name: '百度资源', api: 'https://api.apibdzy.com'),
  (key: 'builtin_subo', name: '速播资源', api: 'https://subocaiji.com'),
  (key: 'builtin_haohua', name: '豪华资源', api: 'https://hhzyapi.com'),
  // 2026-10-29 由高画质组降下来：《生化危机》实测真实码率只有 1.14 Mbps，
  // 比同组普通源「电影天堂」（1.59 Mbps）还低，留在高画质组名不副实。
  (key: 'builtin_hq_ffzy', name: '非凡资源', api: 'http://cj.ffzyapi.com'),
];

/// 内置的**高画质**源，由设置里的总开关控制是否参与聚合搜索。
///
/// **判据是分辨率，不是码率。** 采集站大量片源是 `1080x608` —— 那是 2.35:1
/// 宽银幕按 1080 宽等比缩下来的，有效像素约 66 万，只有 `1920x1080`（207 万）
/// 的三分之一。同一档内码率再高也只是「压缩瑕疵少一点」，和「清晰度高一档」
/// 是两件事，不该混在一组里 —— 否则这个标签就没法当作选片依据了。
///
/// 2026-10-02 首轮实测（探测 40 个候选源，13 个存活，每源 × 6 部片抓 m3u8
/// master 的 `RESOLUTION` 与 `BANDWIDTH`；见 `tools/probe_hq_sources.py`）：
///
/// | 源 | 实测最高 | 6 部片中达到 1080p 的部数 | 搜索延迟 |
/// |---|---|---|---|
/// | 光速资源 | 1080p | **6 / 6** | 2.4 s |
/// | 最大资源 | 1280p | 3 / 6 | 2.4 s |
/// | 非凡资源 | 1280p | 2 / 6 | 0.8 s |
///
/// 2026-10-29 复测（`tools/check_lines.py` + `check_bitrate.py`，3 轮采样，
/// 速度为最差轮的实测值）：
///
/// | 源 | 分辨率 | 真实码率 | 实测速度 | 速度/码率 |
/// |---|---|---|---|---|
/// | 360资源 | **1920x1080** | 3.42 Mbps | 3.49 ~ 3.85 | **1.02x** |
/// | 光速资源 | 本轮抖动搜不到 | — | — | — |
/// | 最大资源 | 本轮抖动搜不到 | — | — | — |
///
/// ⚠️ **360资源 的余量只有 1.02x。** 它的画质确实是全场最高，但那条 CDN 的
/// 实际带宽几乎刚好等于码率，等于时刻在「刚好够用」的边缘跑，**没有缓冲空间**，
/// 网络一抖就周期性卡顿。这不是源坏，是「画质顶满带宽」的必然结果 ——
/// 想看流畅就换量子资源（1.63x 余量）。
///
/// 落选的：量子 / 电影天堂 / 非凡 都是 `1080x608`，属普通档。其中**量子资源
/// 在同档里码率最高**（2.11 Mbps，对比电影天堂 1.59、非凡 1.14），是普通源里
/// 观感最好的，但它仍然不是 1080p，所以不放进这一组。
///
/// 2026-10-28 由普通源提升：360资源 实测 `1920x1080`，而当时的高画质三兄弟
/// （光速 / 最大 / 非凡）这部片都只有 `1080x608`。这也说明「高画质」是**逐片**的，
/// 不是源的固有属性 —— 名单只能近似。
///
/// 2026-10-29 复核后**非凡资源降回普通组**：真实码率仅 1.14 Mbps，
/// 比同组普通源电影天堂（1.59）还低，留在这一组名不副实。
///
/// 播放器侧不用做任何事 —— mpv 的 `hls-bitrate` 默认是 `INT_MAX`（见 mpv 源码
/// `options.c` 的 `.hls_bitrate = INT_MAX`），本来就会挑码率最高的那一路。
const List<({String key, String name, String api})> _builtinHighQuality = [
  (key: 'builtin_hq_gs', name: '光速资源', api: 'https://api.guangsuapi.com'),
  (key: 'builtin_hq_zuid', name: '最大资源', api: 'https://api.zuidapi.com'),
  (key: 'builtin_360', name: '360资源', api: 'https://360zy.com'),
];

/// 当前生效的内置源定义。
///
/// **优先用远端源目录**（`RemoteSourceCatalog` → 仓库里的 `docs/sources.json`）：
/// 拉取成功过就以它为准，改源不用重新发版。下面的 `_builtin` / `_builtinHighQuality`
/// 只是**兜底** —— 首次安装还没拉到目录、离线、或所有镜像都失败时才用它。
///
/// 远端目录里的 `key` 必须以 `builtin_` 开头（校验时强制），所以"哪些源归目录管"
/// 和"哪些是用户自建的"不会混。
List<MovieSource> builtinMovieSources() {
  final remote = SourceCatalogState.current;
  if (remote != null && remote.sources.isNotEmpty) {
    return [
      for (var i = 0; i < remote.sources.length; i++)
        remote.sources[i].copyWith(order: i),
    ];
  }
  return _bundledMovieSources();
}

/// 代码里写死的兜底名单（每次返回新实例，便于调用方直接改 enabled / order）。
///
/// 高画质源一并返回，但带 `highQuality: true` —— 是否真正参与搜索由
/// `MovieSourceManager.enabled()` 结合设置里的开关决定。
List<MovieSource> _bundledMovieSources() {
  final out = <MovieSource>[];
  for (var i = 0; i < _builtin.length; i++) {
    out.add(MovieSource(
      key: _builtin[i].key,
      name: _builtin[i].name,
      api: _builtin[i].api,
      order: i,
    ));
  }
  for (var i = 0; i < _builtinHighQuality.length; i++) {
    out.add(MovieSource(
      key: _builtinHighQuality[i].key,
      name: _builtinHighQuality[i].name,
      api: _builtinHighQuality[i].api,
      highQuality: true,
      order: out.length,
    ));
  }
  return out;
}

/// 当前内置源的 key 集合，用于判断某个源是不是内置的（影响能否删除）。
///
/// 从 [builtinMovieSources] **派生**而不是硬编码：远端目录可以增删源，
/// 写死一份集合迟早与生效列表不同步（而且不同步不会报错，只会静默给出
/// 错误判定 —— 10-29 重排高画质源时就差点漏过）。
Set<String> get builtinMovieSourceKeys =>
    {for (final s in builtinMovieSources()) s.key};

/// 当前高画质内置源的 key 集合（同样从生效定义派生）。
Set<String> get builtinHighQualitySourceKeys => {
      for (final s in builtinMovieSources())
        if (s.highQuality) s.key,
    };
