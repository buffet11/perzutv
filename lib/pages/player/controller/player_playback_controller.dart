// ignore_for_file: library_private_types_in_public_api

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter_volume_controller/flutter_volume_controller.dart';
import 'package:perzutv/bean/dialog/dialog_helper.dart';
import 'package:perzutv/pages/player/controller/player_debug_controller.dart';
import 'package:perzutv/pages/player/controller/player_super_resolution.dart';
import 'package:perzutv/services/shaders/shader_asset_service.dart';
import 'package:perzutv/utils/constants.dart';
import 'package:perzutv/services/logging/logger.dart';
import 'package:perzutv/services/network/proxy_utils.dart';
import 'package:perzutv/services/network/system_proxy_service.dart';
import 'package:perzutv/services/player/hls_parallel_proxy.dart';
import 'package:perzutv/services/player/playback_cache_policy.dart';
import 'package:perzutv/services/player/player_error_mapper.dart';
import 'package:perzutv/services/storage/storage.dart';
import 'package:perzutv/services/video_source/video_source_format.dart';
import 'package:perzutv/utils/async_serial_queue.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:mobx/mobx.dart';
import 'package:perzutv/utils/device.dart';
import 'package:perzutv/utils/media.dart';
import 'package:perzutv/services/platform/platform_environment_service.dart';

part 'player_playback_controller.g.dart';

class PlayerPlaybackController = _PlayerPlaybackController
    with _$PlayerPlaybackController;

final class _OwnedPlayer {
  _OwnedPlayer(this.player);

  final Player player;
  Future<void>? _disposeFuture;

  Future<void> dispose() {
    return _disposeFuture ??= _dispose();
  }

  Future<void> _dispose() async {
    try {
      await player.dispose();
    } catch (error, stackTrace) {
      KazumiLogger().e(
        'PlayerPlaybackController: failed to dispose media player',
        error: error,
        stackTrace: stackTrace,
      );
      try {
        await player.stop();
      } catch (_) {}
    }
  }
}

abstract class _PlayerPlaybackController with Store {
  _PlayerPlaybackController({
    required this.shaderAssetService,
    required this.debug,
    required this.videoUrl,
    required this.isLocalPlayback,
  });

  final ShaderAssetService shaderAssetService;
  final PlayerDebugController debug;
  final String Function() videoUrl;
  final bool Function() isLocalPlayback;
  late final PlaybackCachePolicy cachePolicy = PlaybackCachePolicy(
    isLocalPlayback: isLocalPlayback,
    currentPlayer: () => mediaPlayer,
  );

  _OwnedPlayer? _ownedPlayer;
  Player? get mediaPlayer => _ownedPlayer?.player;
  VideoController? videoController;

  final AsyncSerialQueue _prefetchWrites = AsyncSerialQueue();
  bool _prefetchSuspendWanted = false;

  /// 画质处理（超分辨率）的卡顿守护状态。
  Timer? _guardTicker;
  SuperResolutionMode _guardMode = SuperResolutionMode.off;
  int _guardStrikes = 0;

  bool hAenable = true;
  late String hardwareDecoder;
  bool androidEnableOpenSLES = true;
  bool autoPlay = true;
  bool playerDebugMode = false;
  int buttonSkipTime = 80;
  int arrowKeySkipTime = 10;

  /// 历史记录传入的 offset
  int startOffset = 0;

  /// 当前超分辨率模式
  @observable
  SuperResolutionMode superResolutionMode = SuperResolutionMode.off;

  @observable
  double volume = -1;

  /// 手势调节时的精确音量，避免 UI 节流导致累计误差
  double preciseVolume = -1;

  @observable
  bool loading = true;
  @observable
  bool playing = false;
  @observable
  bool isBuffering = true;
  @observable
  bool completed = false;
  @observable
  Duration currentPosition = Duration.zero;
  @observable
  Duration buffer = Duration.zero;
  @observable
  Duration duration = Duration.zero;
  @observable
  double playerSpeed = 1.0;

  /// 「广告断点」：播放位置**突然掉回开头**时，记下掉之前的那个位置。
  ///
  /// 为什么需要：采集站的广告多是独立分段、时间戳从 0 重新计算，播放器吃到的
  /// `state.position` 会瞬间掉回 0。而「快进 N 秒」是**相对**跳转 —— 此时只会
  /// 跳到广告的第 N 秒，用户之前看到的进度就白费了。记住断点才能一键跳回去。
  ///
  /// 用 [ValueNotifier] 而不是 `@observable`：加 observable 要重跑 build_runner
  /// 重新生成 `.g.dart`，为了一个按钮去动生成代码不值得。
  final ValueNotifier<Duration?> positionBeforeDrop = ValueNotifier(null);

  /// 最近一次**用户主动 seek** 的时刻。
  ///
  /// 用来把「用户自己拖到开头重看」排除在断点检测之外 —— 否则按钮会一直
  /// 显示「跳回 X」，而那个 X 其实是他自己刚拖出来的位置。
  DateTime? _lastUserSeekAt;

  /// 本次播放的请求头 / 广告过滤开关 / 源格式。
  ///
  /// 自动跳过插播广告时，如果广告是**独立播放列表**（见 [_tryAutoSkipAd]），
  /// 就要对同一个 player 重新 open 一次正片地址。这三项必须原样带上，
  /// 否则那一次重载会缺请求头（403）、或者把用户开着的广告过滤悄悄关掉。
  Map<String, String> _playbackHeaders = const <String, String>{};
  bool _playbackAdBlocker = false;
  VideoSourceFormat _playbackSourceFormat = VideoSourceFormat.auto;

  bool isCurrentPlayer(Player player) {
    return identical(mediaPlayer, player);
  }

  Future<Player?> _discardIfNotCurrent(_OwnedPlayer candidate) async {
    if (identical(_ownedPlayer, candidate)) {
      return candidate.player;
    }
    await candidate.dispose();
    return null;
  }

  Future<void> _cancelDebugInfo() async {
    try {
      await debug.cancel();
    } catch (_) {}
  }

  @action
  void resetForInit() {
    playing = false;
    loading = true;
    isBuffering = true;
    currentPosition = Duration.zero;
    buffer = Duration.zero;
    duration = Duration.zero;
    completed = false;
    startOffset = 0;
  }

  /// 本次会话是否从距结尾 [nearEndWatchedThreshold] 以内的位置起播。
  /// 这样的"播放完成"并非真正看完，应从头重播而非切下一集
  bool get resumedNearEnd {
    if (startOffset <= 0 || duration <= Duration.zero) {
      return false;
    }
    return Duration(seconds: startOffset) >= duration - nearEndWatchedThreshold;
  }

  /// 从头重播当前视频。[startOffset] 在重播落地后才归零，
  /// 避免自动连播在此期间抢先触发
  Future<void> restartFromBeginning() async {
    final player = mediaPlayer;
    if (player == null) {
      return;
    }
    try {
      await player.seek(Duration.zero);
      if (!isCurrentPlayer(player)) {
        return;
      }
      await player.play();
      startOffset = 0;
    } catch (e) {
      KazumiLogger()
          .w('PlayerController: failed to restart from beginning', error: e);
    }
  }

  bool get playerPlaying {
    try {
      return mediaPlayer?.state.playing ?? false;
    } catch (_) {
      return false;
    }
  }

  bool get playerBuffering {
    try {
      return mediaPlayer?.state.buffering ?? false;
    } catch (_) {
      return false;
    }
  }

  bool get playerCompleted {
    try {
      return mediaPlayer?.state.completed ?? false;
    } catch (_) {
      return false;
    }
  }

  double get playerVolume {
    try {
      return mediaPlayer?.state.volume ?? volume;
    } catch (_) {
      return volume;
    }
  }

  Duration get playerPosition {
    try {
      return mediaPlayer?.state.position ?? currentPosition;
    } catch (_) {
      return currentPosition;
    }
  }

  Duration get playerBuffer {
    try {
      return mediaPlayer?.state.buffer ?? buffer;
    } catch (_) {
      return buffer;
    }
  }

  Duration get playerDuration {
    try {
      return mediaPlayer?.state.duration ?? duration;
    } catch (_) {
      return duration;
    }
  }

  /// Android blocks network access for backgrounded apps; a prefetching
  /// demuxer then burns through ffmpeg's reconnect/segment retries and marks
  /// the stream EOF, leaving playback permanently stuck once foregrounded.
  /// Suspending zeroes the readahead window so no new requests are issued
  /// while buffered data stays available; restore values are mpv defaults,
  /// which media_kit leaves untouched. Writes are serialized and apply the
  /// latest requested state, so rapid lifecycle flips cannot reorder.
  Future<void> setPrefetchSuspended(bool suspended) async {
    if (!Platform.isAndroid) {
      return;
    }
    _prefetchSuspendWanted = suspended;
    await _prefetchWrites.run(() async {
      final wanted = _prefetchSuspendWanted;
      final player = mediaPlayer;
      if (player == null) {
        return;
      }
      try {
        final pp = player.platform as NativePlayer;
        await pp.setProperty('cache-secs', wanted ? '0' : '36000');
        if (!isCurrentPlayer(player)) {
          return;
        }
        await pp.setProperty('demuxer-readahead-secs', wanted ? '0' : '1');
      } catch (e) {
        KazumiLogger().w(
          'PlayerController: failed to ${wanted ? 'suspend' : 'resume'} demuxer prefetch',
          error: e,
        );
      }
    });
  }

  /// 需要时启动 HLS 并发代理，返回走代理的播放地址。
  ///
  /// 任何一步不满足都返回原地址 —— 代理是**锦上添花**，绝不能因为它导致播不了。
  Future<String> _preparePlaybackUrl(String url) async {
    if (!GStorage.getSetting(SettingsKeys.hlsParallelProxy)) {
      return url;
    }
    if (!url.contains('.m3u8')) {
      return url;
    }
    final proxy = HlsParallelProxy.instance;
    if (!proxy.ready) {
      await proxy.start();
    }
    return proxy.wrap(url);
  }

  Future<Player?> createVideoController(
    Map<String, String> httpHeaders,
    bool adBlockerEnabled, {
    required bool Function() canInstall,
    int offset = 0,
    VideoSourceFormat videoSourceFormat = VideoSourceFormat.auto,
  }) async {
    startOffset = offset;
    // 自动跳过广告的两个状态跟着「一次新播放」重置：上一部片里判定为
    // 「时间轴异常」不该连累下一部片。
    _waitingAdEnd = false;
    _waitingBreakpoint = null;
    // 学习表的命名空间跟当前源走：换集/换片自动隔离，不会把 A 集的
    // 广告边界错用到 B 集。Map 本身不清 —— 旧条目不再命中，无副作用。
    _adLearnSource = videoUrl();
    _playbackHeaders = httpHeaders;
    _playbackAdBlocker = adBlockerEnabled;
    _playbackSourceFormat = videoSourceFormat;
    // 上一次播放的性能守护必须停掉：它持有的是旧 player，会一直空转。
    _stopPerformanceGuard();
    superResolutionMode = SuperResolutionMode.fromStorageValue(
      GStorage.getSetting(SettingsKeys.defaultSuperResolutionMode),
    );
    hAenable = GStorage.getSetting(SettingsKeys.hAenable);
    androidEnableOpenSLES =
        GStorage.getSetting(SettingsKeys.androidEnableOpenSLES);
    hardwareDecoder = GStorage.getSetting(SettingsKeys.hardwareDecoder);
    autoPlay = GStorage.getSetting(SettingsKeys.autoPlay);
    playerDebugMode = GStorage.getSetting(SettingsKeys.playerDebugMode);

    if (!canInstall()) {
      return null;
    }
    final candidate = _OwnedPlayer(
      Player(
        configuration: PlayerConfiguration(
          bufferSize: cachePolicy.bufferSize,
          osc: false,
          logLevel: MPVLogLevel.values[debug.playerLogLevel],
          adBlocker: adBlockerEnabled,
        ),
      ),
    );
    final player = candidate.player;
    if (!canInstall()) {
      await candidate.dispose();
      return null;
    }
    _ownedPlayer = candidate;
    cachePolicy.startWatching();

    try {
      debug.playerLog.clear();
      await debug.setup(
        player,
        isCurrentPlayer: isCurrentPlayer,
        playerDebugMode: playerDebugMode,
      );
      if (!isCurrentPlayer(player)) {
        return await _discardIfNotCurrent(candidate);
      }

      var pp = player.platform as NativePlayer;
      // media-kit 默认启用硬盘作为双重缓存，这可以维持大缓存的前提下减轻内存压力
      // media-kit 内部硬盘缓存目录按照 Linux 配置，这导致该功能在其他平台上被损坏
      // 该设置可以在所有平台上正确启用双重缓存
      await pp.setProperty("demuxer-cache-dir", await getPlayerTempPath());
      if (!isCurrentPlayer(player)) {
        return await _discardIfNotCurrent(candidate);
      }
      await cachePolicy.apply();
      if (!isCurrentPlayer(player)) {
        return await _discardIfNotCurrent(candidate);
      }
      await pp.setProperty("af", "scaletempo2=max-speed=8");
      if (!isCurrentPlayer(player)) {
        return await _discardIfNotCurrent(candidate);
      }
      if (Platform.isAndroid) {
        await pp.setProperty("volume-max", "100");
        if (!isCurrentPlayer(player)) {
          return await _discardIfNotCurrent(candidate);
        }
        if (androidEnableOpenSLES) {
          await pp.setProperty("ao", "opensles");
        } else {
          await pp.setProperty("ao", "audiotrack");
        }
        if (!isCurrentPlayer(player)) {
          return await _discardIfNotCurrent(candidate);
        }
      }

      final bool proxyEnable = GStorage.getSetting(SettingsKeys.proxyEnable);
      if (proxyEnable) {
        final String proxyUrl = GStorage.getSetting(SettingsKeys.proxyUrl);
        final formattedProxy = ProxyUtils.getFormattedProxyUrl(proxyUrl);
        if (formattedProxy != null) {
          await pp.setProperty("http-proxy", formattedProxy);
          if (!isCurrentPlayer(player)) {
            return await _discardIfNotCurrent(candidate);
          }
          KazumiLogger().i('Player: HTTP 代理设置成功 $formattedProxy');
        }
      } else if (SystemProxyService.isActive) {
        final proxy = SystemProxyService.proxyFor('https');
        if (proxy != null) {
          await pp.setProperty("http-proxy", 'http://${proxy.$1}:${proxy.$2}');
          if (!isCurrentPlayer(player)) {
            return await _discardIfNotCurrent(candidate);
          }
          KazumiLogger().i('Player: 跟随系统代理 http://${proxy.$1}:${proxy.$2}');
        }
      }

      await player.setAudioTrack(
        AudioTrack.auto(),
      );
      if (!isCurrentPlayer(player)) {
        return await _discardIfNotCurrent(candidate);
      }

      // 桌面端 GPU 后端：mpv 的 GLSL 滤镜在不同后端上的编译/渲染开销差别很大，
      // 卡顿时值得换一个试试。默认 auto 表示不干预，保持 media_kit 原有行为。
      // 必须在 VideoController 创建之前写入，vo 一旦初始化就改不动了。
      if (isDesktop()) {
        final String desktopGpuApi =
            GStorage.getSetting(SettingsKeys.desktopGpuApi);
        if (desktopGpuApi != 'auto' && desktopGpuApi.isNotEmpty) {
          try {
            await pp.setProperty('gpu-api', desktopGpuApi);
            KazumiLogger().i('Player: GPU 后端已设为 $desktopGpuApi');
            if (!isCurrentPlayer(player)) {
              return await _discardIfNotCurrent(candidate);
            }
          } catch (e) {
            KazumiLogger().w('Player: 设置 GPU 后端失败', error: e);
          }
        }
      }

      String? videoRenderer;
      if (Platform.isAndroid) {
        final String androidVideoRenderer =
            GStorage.getSetting(SettingsKeys.androidVideoRenderer);

        if (androidVideoRenderer == 'auto') {
          // Android 14 及以上使用基于 Vulkan 的 MPV GPU-NEXT 视频输出，着色器性能更好
          // GPU-NEXT 需要 Vulkan 1.2 支持
          // 避免 Android 13 及以下设备上部分机型 Vulkan 支持不佳导致的黑屏问题
          final int androidSdkVersion =
              await PlatformEnvironmentService.getAndroidSdkVersion();
          if (!isCurrentPlayer(player)) {
            return await _discardIfNotCurrent(candidate);
          }
          if (androidSdkVersion >= 34) {
            videoRenderer = 'gpu-next';
          } else {
            videoRenderer = 'gpu';
          }
        } else {
          videoRenderer = androidVideoRenderer;
        }
      }

      if (videoRenderer == 'mediacodec_embed') {
        hAenable = true;
        hardwareDecoder = 'mediacodec';
        superResolutionMode = SuperResolutionMode.off;
      }

      videoController ??= VideoController(
        player,
        configuration: VideoControllerConfiguration(
          vo: videoRenderer,
          enableHardwareAcceleration: hAenable,
          enableAndroidSurfaceProducer: false,
          hwdec: hAenable ? hardwareDecoder : 'no',
          androidAttachSurfaceAfterVideoParameters: false,
        ),
      );
      player.setPlaylistMode(PlaylistMode.none);
      if (!isCurrentPlayer(player)) {
        return await _discardIfNotCurrent(candidate);
      }

      bool showPlayerError = GStorage.getSetting(SettingsKeys.showPlayerError);
      player.stream.error.listen((event) {
        if (isCurrentPlayer(player)) {
          final actionableMessage = PlayerErrorMapper.toActionableMessage(
            event,
            isBuffering: playerBuffering,
          );
          if (actionableMessage != null) {
            KazumiDialog.showToast(
                message: actionableMessage, showActionButton: true);
          } else if (showPlayerError) {
            KazumiDialog.showToast(
                message: '播放器内部错误 ${event.toString()} ${videoUrl()}',
                duration: const Duration(seconds: 5),
                showActionButton: true);
          }
        }
        KazumiLogger().e('PlayerController: Player intent error ${videoUrl()}',
            error: event);
      });

      // 画质滤镜**不**在这里挂载。Anime4K 的卷积网络要等首帧真正渲染时才编译，
      // 在核显上这一编译会占满 GPU 数秒，表现就是"一开超分画面直接冻住"。
      // 改为起播完成后再异步挂载：先让用户看到画面，再看到画质提升。
      final bool pendingSuperResolution =
          superResolutionMode.usesSuperResolution;

      if (videoSourceFormat == VideoSourceFormat.hls) {
        await pp.setProperty('demuxer-lavf-format', 'hls');
        if (!isCurrentPlayer(player)) {
          return await _discardIfNotCurrent(candidate);
        }
      }

      // 单连接限速的 CDN：把 HLS 地址换成走本地并发代理（见 hls_parallel_proxy.dart）。
      // 开关关着、不是 m3u8、或代理起不来时，_preparePlaybackUrl 会原样返回，不影响播放。
      final playbackUrl = await _preparePlaybackUrl(videoUrl());
      // 记一条播放地址：排查「广告/画质」问题时，第一步就得先确认
      // 播放器实际打开的是哪条流 —— 同一个源不同条目、甚至同一 URL 在不同
      // CDN 节点上可能是不同版本，凭搜索结果页猜会一路猜错。
      KazumiLogger().w(
        'PlayerController: 打开流 ${_shortUrl(playbackUrl)}'
        '（来源 ${_shortUrl(videoUrl())}，格式 $videoSourceFormat）',
      );
      await player.open(
        Media(playbackUrl,
            start: Duration(seconds: offset), httpHeaders: httpHeaders),
        play: autoPlay,
      );
      if (!isCurrentPlayer(player)) {
        return await _discardIfNotCurrent(candidate);
      }

      if (cachePolicy.networkAutomatic) {
        KazumiDialog.showToast(message: '移动数据下已自动开启低内存模式，可在播放设置中改为始终关闭');
      }

      if (pendingSuperResolution) {
        unawaited(_applySuperResolutionAfterStart(player));
      }

      return player;
    } catch (error, stackTrace) {
      if (identical(_ownedPlayer, candidate)) {
        cachePolicy.stopWatching();
        _ownedPlayer = null;
        videoController = null;
      }
      await candidate.dispose();
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// 某个画质档对应的 Anime4K 滤镜链；关闭档返回空列表。
  List<String> _shaderChainFor(SuperResolutionMode mode) {
    switch (mode) {
      case SuperResolutionMode.smooth:
        return mpvAnime4KShadersSmooth;
      case SuperResolutionMode.balance:
        return mpvAnime4KShadersStandard;
      case SuperResolutionMode.quality:
        return mpvAnime4KShadersHighQuality;
      case SuperResolutionMode.off:
        return const <String>[];
    }
  }

  /// 起播后再挂载画质滤镜。
  ///
  /// 之所以延后：Anime4K 的卷积网络要到首帧真正渲染时才编译，核显上这一步能
  /// 占满 GPU 数秒，用户看到的就是"一开超分画面直接冻住"。延后挂载让视频先
  /// 正常播起来，再叠加滤镜，期间最多停顿一下。
  Future<void> _applySuperResolutionAfterStart(Player player) async {
    try {
      // 先等画面真正出来（最多 6 秒）。滤镜编译的停顿发生在一个已经在播的
      // 画面上，用户只会看到一次短暂停顿；若在起播前挂载，停顿会直接吃掉
      // 首帧，看起来就是"卡住不动"。
      for (var attempt = 0; attempt < 20; attempt++) {
        if (!isCurrentPlayer(player)) return;
        if (!playerBuffering &&
            playerPlaying &&
            playerPosition > Duration.zero) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
      if (!isCurrentPlayer(player)) return;
      // 这段时间里用户可能已经改了档位，以最新选择为准。
      final mode = superResolutionMode;
      if (!mode.usesSuperResolution) return;
      await setShader(mode, player: player);
    } catch (e) {
      KazumiLogger().w(
        'PlayerController: failed to apply super resolution after start',
        error: e,
      );
    }
  }

  Future<void> setShader(SuperResolutionMode mode, {Player? player}) async {
    final currentPlayer = player ?? mediaPlayer;
    if (currentPlayer == null) return;
    try {
      var pp = currentPlayer.platform as NativePlayer;
      await pp.waitForPlayerInitialization;
      await pp.waitForVideoControllerInitializationIfAttached;
      if (!identical(mediaPlayer, currentPlayer)) {
        return;
      }
      final List<String> chain = _shaderChainFor(mode);
      if (chain.isEmpty) {
        await pp.command(['change-list', 'glsl-shaders', 'clr', '']);
      } else {
        await pp.command([
          'change-list',
          'glsl-shaders',
          'set',
          buildShadersAbsolutePath(
            shaderAssetService.shadersDirectory.path,
            chain,
          ),
        ]);
      }
      superResolutionMode = mode;
      if (chain.isEmpty) {
        _stopPerformanceGuard();
      } else {
        _startPerformanceGuard(currentPlayer, mode);
      }
    } catch (e) {
      KazumiLogger().w('PlayerController: failed to set shader', error: e);
    }
  }

  /// 启动画面处理后的性能守护。
  ///
  /// 核显跑 Anime4K 时最难受的不是"略卡"，而是帧率掉到个位数、整段没法看。
  /// 这里周期性比对源帧率与滤镜链实际输出帧率，持续跟不上就自动降一档。
  void _startPerformanceGuard(Player player, SuperResolutionMode mode) {
    _stopPerformanceGuard();
    if (!mode.usesSuperResolution) return;
    _guardMode = mode;
    _guardStrikes = 0;
    _guardTicker = Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(_performanceGuardTick(player));
    });
  }

  void _stopPerformanceGuard() {
    _guardTicker?.cancel();
    _guardTicker = null;
    _guardStrikes = 0;
  }

  Future<void> _performanceGuardTick(Player player) async {
    if (!isCurrentPlayer(player) || !playerPlaying || playerBuffering) {
      // 暂停、缓冲、切集时不作为性能依据，否则会误伤。
      _guardStrikes = 0;
      return;
    }
    final platform = player.platform;
    if (platform is! NativePlayer) return;

    final double sourceFps;
    final double renderFps;
    try {
      sourceFps =
          double.tryParse(await platform.getProperty('container-fps')) ?? 0;
      renderFps =
          double.tryParse(await platform.getProperty('estimated-vf-fps')) ?? 0;
    } catch (_) {
      // 属性拿不到就放弃这次判定，宁可漏判也不能误判。
      _guardStrikes = 0;
      return;
    }
    if (sourceFps <= 1 || renderFps <= 0) {
      _guardStrikes = 0;
      return;
    }
    if (renderFps < sourceFps * 0.8) {
      _guardStrikes++;
    } else {
      _guardStrikes = 0;
    }
    if (_guardStrikes < 3) return;
    _stopPerformanceGuard();
    unawaited(_downgradeSuperResolution(player));
  }

  Future<void> _downgradeSuperResolution(Player player) async {
    final failed = _guardMode;
    final next = failed.lighterMode ?? SuperResolutionMode.off;
    if (!isCurrentPlayer(player)) return;
    await setShader(next, player: player);
    if (!isCurrentPlayer(player)) return;
    KazumiDialog.showToast(
      message: next == SuperResolutionMode.off
          ? '已关闭画质处理：「${failed.label}」档超出本机性能，播放会卡顿'
          : '「${failed.label}」档超出本机性能，已自动降为「${next.label}」档',
      duration: const Duration(seconds: 6),
    );
  }

  Future<void> setPlaybackSpeed(double playerSpeed) async {
    this.playerSpeed = playerSpeed;
    try {
      mediaPlayer!.setRate(playerSpeed);
    } catch (e) {
      KazumiLogger()
          .e('PlayerController: failed to set playback speed', error: e);
    }
  }

  Future<void> setVolume(double value) async {
    updateVolume(value);
    await syncVolumeToDevice(preciseVolume >= 0 ? preciseVolume : volume);
  }

  @action
  void updateVolume(double value) {
    value = value.clamp(0.0, 100.0);
    preciseVolume = value;
    if (volume.toInt() == value.toInt()) {
      return;
    }
    volume = value;
  }

  /// 外部来源（硬件键、系统面板等）变更音量时同步，并清除手势缓存
  @action
  void applyExternalVolume(double value) {
    value = value.clamp(0.0, 100.0);
    preciseVolume = -1;
    volume = value;
  }

  void invalidatePreciseVolume() {
    preciseVolume = -1;
  }

  Future<void> syncVolumeToDevice([double? value]) async {
    final vol = (value ?? volume).clamp(0.0, 100.0);
    try {
      if (isDesktop()) {
        await mediaPlayer!.setVolume(vol);
      } else {
        await FlutterVolumeController.setVolume(vol / 100);
      }
    } catch (_) {}
  }

  @action
  void syncPlaybackState() {
    final player = mediaPlayer;
    if (player == null) return;

    final PlayerState state;
    try {
      state = player.state;
    } catch (_) {
      return;
    }
    if (playing != state.playing) {
      playing = state.playing;
    }
    if (isBuffering != state.buffering) {
      isBuffering = state.buffering;
    }
    if (currentPosition != state.position) {
      _detectPositionDrop(currentPosition, state.position);
      currentPosition = state.position;
    }
    if (buffer != state.buffer) {
      buffer = state.buffer;
    }
    if (duration != state.duration) {
      duration = state.duration;
    }
    if (completed != state.completed) {
      completed = state.completed;
    }
  }

  /// 位置掉回开头 → 记为广告断点。
  ///
  /// 判据刻意保守：只认「从 5 秒以上掉到 2 秒以内」，且 3 秒内刚做过用户 seek 的
  /// 不算。宁可漏判（用户手动拖回去），也不要误判 —— 误判会让按钮一直显示
  /// 「跳回 X」，而那个 X 其实是他自己拖出来的位置，点下去反而倒退。
  ///
  /// 换集不会误触发：换集时 [createVideoController] 会把 `currentPosition` 重置成 0，
  /// 于是这里 `prev` 就是 0，不满足 `prev >= 5s` 的条件。
  void _detectPositionDrop(Duration prev, Duration next) {
    final seekAt = _lastUserSeekAt;
    if (seekAt != null &&
        DateTime.now().difference(seekAt) < const Duration(seconds: 3)) {
      return;
    }
    // 等待广告播完（8 倍速静音中）：这期间 position 归零是正常现象（广告还在
    // 播），全部忽略。position 跳回 ≥5s 就是正片分片 PTS 恢复、广告结束的信号
    // —— 恢复正常倍速，并把边界写入学习表，下次同一位置直接精准跳过。
    if (_waitingAdEnd) {
      if (next >= const Duration(seconds: 5)) {
        unawaited(_leaveWaitMode(next));
      }
      return;
    }
    if (prev >= const Duration(seconds: 5) &&
        next <= const Duration(seconds: 2) &&
        positionBeforeDrop.value != prev) {
      positionBeforeDrop.value = prev;
      unawaited(_tryAutoSkipAd(prev));
    }
  }

  /// 位移用完后进入的「等广告播完」模式。
  ///
  /// 不再 seek 的理由：每多 seek 一次就多损失一段剧情（用户实测 30 秒步长
  /// 连跳两次跳掉 20 秒正片）。而广告分片的 PTS 归零，播完后下一个正片分片
  /// 会把 position 拉回 ≥5s —— 那个跳变就是「广告结束」的天然信号，
  /// [_detectPositionDrop] 看到跳变就退出等待，正片自动接上，零剧情损失。
  bool _waitingAdEnd = false;

  /// 等待模式对应的断点 —— 广告结束、位置跳变时用它作为学习表的 key。
  Duration? _waitingBreakpoint;

  /// 已学习的广告边界：`源地址:断点取整5秒 → 广告结束时的 position 秒`。
  ///
  /// 为什么需要：这个源的广告无法从清单/文件名/PTS 识别（三层判据全失效），
  /// seek(断点+N) 又受时间轴错位影响落点不可控 —— 唯一可靠的边界信号是
  /// **广告播完时 position 的自然跳变**。所以第一次遇到某位置的广告只能
  /// 等它播完（顺便学习边界），之后同位置就能直接 seek 到学到的结束点，
  /// 精准跳过、零剧情损失。同一播放会话内有效（进程退出即清空）。
  final Map<String, int> _learnedAdEnds = <String, int>{};

  /// 学习表的命名空间：当前播放的源地址。换集/换片时 key 自动隔离，
  /// 不会把 A 集学到的边界错用到 B 集上。
  String _adLearnSource = '';

  String _adLearnKey(Duration breakpoint) =>
      '$_adLearnSource:${(breakpoint.inSeconds ~/ 5) * 5}';

  /// 检测到插播广告 → 越过整个广告段。
  ///
  /// **设计演进（重要，别退回去）**：最初是「seek 回断点」，之后改成
  /// 「seek 回断点 + 盲跳 N 秒跨过广告区」，都被用户实测否决 —— 这个源的广告
  /// 被切成 2 秒分片无缝混进正片（清单/文件名/PTS 三层判据全失效），
  /// 且 mpv 时长（1:36:08）与清单总长（1:34:06）差 122 秒，**时间轴本身错位**，
  /// seek(断点+N) 的落点根本不可控，实测连跳两次多吃 20 秒剧情。
  ///
  /// 现行方案是**学习式精准跳过**，唯一可靠的边界信号是
  /// 「广告播完时 position 的自然跳变」（广告分片 PTS 归零，播完正片分片
  /// 把它拉回 ≥5s）：
  ///
  ///   1. 掉位 → 查学习表，命中 → 直接 seek 到学到的结束点（精准、零剧情损失）；
  ///   2. 未命中 → seek 回断点**试探**（有些广告跳回去就恢复了）；
  ///   3. 3 秒内又归零 = 落点也是广告 → **绝不盲跳**，转等待模式；
  ///   4. 等待模式：不 seek，等广告播完的跳变 → 把边界写入学习表。
  ///
  /// 也就是说：同一位置的广告，第一次要看完（顺便学边界），之后秒跳。
  ///
  /// ⚠️ 所有分支都必须写 WARNING 级日志（`i()` 不落盘，现场会一片空白）。
  Future<void> _tryAutoSkipAd(Duration target) async {
    if (!GStorage.getSetting(SettingsKeys.autoSkipInsertAd)) {
      _logSkipSkip('开关已关闭');
      return;
    }

    final total = duration;
    if (total <= Duration.zero) {
      _logSkipSkip('当前时长为 0，判断不了广告形态');
      return;
    }

    // 独立播放列表形态：断点超出当前时长，seek 必然失败，只能重新加载正片。
    if (target >= total) {
      KazumiLogger().w(
        'AdSkip: 断点 $target 超出当前时长 $total，广告是独立播放列表',
      );
      await _reloadAtPosition(target);
      return;
    }

    final now = DateTime.now();

    // ① 学习表命中：这个位置的广告之前遇到过、边界已经学到手。
    //    跳变时记下的就是 mpv 自己报的 position，用它做 seek 目标基准一致。
    final learnKey = _adLearnKey(target);
    final learned = _learnedAdEnds[learnKey];
    if (learned != null) {
      final jumpTo = Duration(seconds: learned + 2);
      if (jumpTo < total) {
        KazumiLogger().w(
          'AdSkip: 命中学习表（断点 $target → 已知结束 ${learned}s），'
          '精准跳到 $jumpTo',
        );
        markUserSeek();
        try {
          await mediaPlayer?.seek(jumpTo);
          currentPosition = jumpTo;
          positionBeforeDrop.value = null;
        } catch (error) {
          KazumiLogger().w('AdSkip: 精准跳转失败，转等待模式', error: error);
          _enterWaitMode(target);
        }
        return;
      }
      KazumiLogger().w('AdSkip: 学习点 $learned 超出时长 $total，弃用');
      _learnedAdEnds.remove(learnKey);
    }

    // ② 未学习过：**不 seek**。用户实测证明 seek 只会把广告从头再放一遍
    //    （「广告全按两次出现」就是试探 seek 造成的），且时间轴错位的流上
    //    seek 落点不可控。直接 8 倍速静音等它播完 —— 20 秒广告 2.5 秒过去，
    //    不动时间轴，零剧情损失，播完的跳变顺便写入学习表。
    await _enterWaitMode(target);
  }

  /// 进入「等广告播完」模式：不 seek，把播放速度拉到 8 倍并静音。
  ///
  /// 为什么用倍速而不是 seek：这条流的时间轴错位（mpv 时长比清单多 122 秒），
  /// seek 落点不可控、还会把广告从头重播一遍；而 `speed` 是播放属性、
  /// 完全不碰时间轴 —— 广告播完的跳变信号照常工作。
  ///
  /// 实测（360 线路，用户逐次观察）：广告长 **16 秒**，8 倍速下 2 秒过去。
  /// 曾按用户口述放到过 20 秒、又按时长差推断到过 122 秒，都不准 ——
  /// 最终以这个逐次观察的数字为准。
  Future<void> _enterWaitMode(Duration breakpoint) async {
    _waitingAdEnd = true;
    _waitingBreakpoint = breakpoint;
    positionBeforeDrop.value = null;
    KazumiLogger().w(
      'AdSkip: 广告绕不开也不硬跳（断点 $breakpoint），8 倍速静音等它播完 —— '
      '结束时的位置跳变会记入学习表，下次同位置直接精准跳过',
    );
    await _setMpvProps(const {'speed': '8', 'mute': 'yes'});
  }

  /// 退出等待模式：恢复用户自己的倍速和声音，并把广告边界写入学习表。
  Future<void> _leaveWaitMode(Duration next) async {
    final bp = _waitingBreakpoint;
    _waitingAdEnd = false;
    _waitingBreakpoint = null;
    positionBeforeDrop.value = null;
    if (bp != null) {
      _learnedAdEnds[_adLearnKey(bp)] = next.inSeconds;
      KazumiLogger().w(
        'AdSkip: 广告播完，位置回到 $next —— 已学习边界'
        '（断点 $bp → 结束 ${next.inSeconds}s），下次同位置直接精准跳过',
      );
    } else {
      KazumiLogger().w('AdSkip: 广告段播完，位置回到 $next');
    }
    await _setMpvProps({'speed': '$playerSpeed', 'mute': 'no'});
  }

  /// 设置 mpv 原生属性（speed / mute 这类播放属性，不碰时间轴）。
  Future<void> _setMpvProps(Map<String, String> props) async {
    final player = mediaPlayer;
    if (player == null) return;
    try {
      final pp = player.platform as NativePlayer;
      for (final entry in props.entries) {
        await pp.setProperty(entry.key, entry.value);
      }
    } catch (error) {
      KazumiLogger().w('AdSkip: 设置 mpv 属性失败', error: error);
    }
  }

  /// 广告是独立播放列表时的跳过方式：重新加载正片地址，从 [target] 起播。
  ///
  /// 为什么不直接 `seek(target)`：当前流的 `duration` 是广告的长度（几十秒），
  /// mpv 会判定目标越界；即使不报错，位置也回不到正片的时间轴上。
  /// 只有重新 open 正片地址、把 [target] 作为 `start` 传进去才能落回原位。
  Future<void> _reloadAtPosition(Duration target) async {
    final player = mediaPlayer;
    if (player == null) {
      KazumiLogger().w('AdSkip: 播放器已释放，无法重新加载正片');
      return;
    }

    KazumiDialog.showToast(
      message: '检测到插播广告，正在跳回 ${_formatClock(target)}',
    );

    try {
      // HLS 需要重新指定容器格式，否则重新 open 可能被当成普通文件探测。
      if (_playbackSourceFormat == VideoSourceFormat.hls) {
        try {
          await (player.platform as NativePlayer)
              .setProperty('demuxer-lavf-format', 'hls');
        } catch (error) {
          KazumiLogger().w('AdSkip: 重设 hls demuxer 失败（继续尝试播放）',
              error: error);
        }
      }
      // 走同一个 _preparePlaybackUrl：代理开关生效时，重载后的地址同样要过代理。
      final url = await _preparePlaybackUrl(videoUrl());
      await player.open(
        Media(url, start: target, httpHeaders: _playbackHeaders),
        play: true,
      );
      startOffset = target.inSeconds;
      currentPosition = target;
      positionBeforeDrop.value = null;
      KazumiLogger().w('AdSkip: 已重新加载正片 @ $target');

      // 重新 open 是同一个 player，`glsl-shaders` 这类属性通常能跨文件保留；
      // 再挂一次是对「某些 mpv 版本切文件会清空滤镜链」的兜底。
      // _applySuperResolutionAfterStart 自己会先等画面真的在播，且
      // _startPerformanceGuard 幂等（进去先 stop），重复调用无副作用。
      unawaited(_applySuperResolutionAfterStart(player));
    } catch (error) {
      KazumiLogger().w('AdSkip: 重新加载正片失败，只能手动跳回', error: error);
    }
  }

  /// 广告跳过的「没做」分支统一记一条 WARNING。
  ///
  /// 单独包一层是因为这类日志以前用 `i()` 写、而 `i()` 不落盘 ——
  /// 出问题时日志里一片空白，根本分不清是「没检测到」还是「检测到但主动放弃」。
  void _logSkipSkip(String reason) {
    KazumiLogger().w('AdSkip: 未自动跳过（$reason）');
  }

  String _formatClock(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  /// 日志用的短 URL：去掉查询串（里面常有很长的签名 token），路径过长也截断。
  String _shortUrl(String url) {
    try {
      final uri = Uri.parse(url);
      final path =
          uri.path.length > 64 ? '${uri.path.substring(0, 64)}…' : uri.path;
      return '${uri.host}$path';
    } catch (_) {
      return url.length > 96 ? '${url.substring(0, 96)}…' : url;
    }
  }

  /// 用户主动 seek 时调用，把接下来的位置变化排除在断点检测之外。
  void markUserSeek() {
    _lastUserSeekAt = DateTime.now();
    // 用户主动动了进度条 = 接管播放：若正在 8 倍速等广告，恢复正常倍速和声音。
    if (_waitingAdEnd) {
      _waitingAdEnd = false;
      _waitingBreakpoint = null;
      unawaited(_setMpvProps({'speed': '$playerSpeed', 'mute': 'no'}));
    }
  }

  /// 跳回断点之后清掉标记，按钮恢复成「快进 30 秒」。
  void clearPositionDrop() {
    positionBeforeDrop.value = null;
  }

  Future<void> playOrPause({
    required Future<void> Function() pause,
    required Future<void> Function() play,
  }) async {
    if (playerPlaying) {
      await pause();
    } else {
      await play();
    }
  }

  Future<void> stop() async {
    cachePolicy.stopWatching();
    _stopPerformanceGuard();
    final ownedPlayer = _ownedPlayer;
    _ownedPlayer = null;
    videoController = null;
    playing = false;
    loading = true;
    // media_kit stops playback as part of disposal before releasing native
    // resources. Debug subscriptions can be cancelled concurrently.
    await Future.wait([
      ownedPlayer?.dispose() ?? Future<void>.value(),
      _cancelDebugInfo(),
    ]);
  }

  Future<Uint8List?> screenshotPng() async {
    final player = mediaPlayer;
    if (player == null) {
      return null;
    }
    // Encode the captured frame natively; PlayerState dimensions may be stale.
    return player.safeScreenshot(format: 'image/png');
  }
}
