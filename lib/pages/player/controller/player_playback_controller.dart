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
    _autoSkipStrikes = 0;
    _autoSkipDisabled = false;
    _lastAutoSkipAt = null;
    _lastSkipTarget = null;
    _adSeekAttempts = 0;
    _waitingAdEnd = false;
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
    // 等待广告自然播完：这期间 position 归零是正常现象（广告还在播），
    // 全部忽略。position 跳回 ≥5s 就是正片分片 PTS 恢复、广告结束的信号。
    if (_waitingAdEnd) {
      if (next >= const Duration(seconds: 5)) {
        _waitingAdEnd = false;
        positionBeforeDrop.value = null;
        KazumiLogger().w('AdSkip: 广告段播完，位置已自然回到 $next，退出等待');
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

  /// 自动跳过的冷却起点与连续触发计数（防横跳）。
  DateTime? _lastAutoSkipAt;
  int _autoSkipStrikes = 0;

  /// 判定为「该源时间轴异常」后，**本次播放内**不再自动动手。
  ///
  /// 之前只靠 60 秒冷却间接实现，但冷却一过又会重试 —— 对每段都重置 PTS 的源
  /// 就是无限循环。改成硬开关，换集/重开播放时在 createVideoController 里复位。
  bool _autoSkipDisabled = false;

  /// 上一次自动跳转的目标位置 —— 「落点是广告」时用来做位移重试的基准。
  Duration? _lastSkipTarget;

  /// 因「落点是广告」已经位移重试过几次（最多 [adShiftMaxAttempts] 次）。
  int _adSeekAttempts = 0;

  /// 位移用完后进入的「等广告播完」模式。
  ///
  /// 不再 seek 的理由：每多 seek 一次就多损失一段剧情（用户实测 30 秒步长
  /// 连跳两次跳掉 20 秒正片）。而广告分片的 PTS 归零，播完后下一个正片分片
  /// 会把 position 拉回 ≥5s —— 那个跳变就是「广告结束」的天然信号，
  /// [_detectPositionDrop] 看到跳变就退出等待，正片自动接上，零剧情损失。
  bool _waitingAdEnd = false;

  /// 落点被广告污染时，**首次**往后挪多少。
  ///
  /// 22 秒 = 广告实测约 20 秒 + 2 秒余量。之前用 30 秒，用户实测反馈：
  /// 连跳两次会连带跳掉 20 秒正常剧情 —— 因为每多 10 秒步长就多损失 10 秒正片。
  static const Duration adShiftStep = Duration(seconds: 22);

  /// 后续小步步长。首次没跨过去（比如两个广告连播）时，用小步挪，
  /// 宁可多试一次也别多跳剧情。
  static const Duration adShiftFineStep = Duration(seconds: 8);

  /// 位移最多试几次。之后改为等广告自然播完（见 [_waitingAdEnd]）。
  static const int adShiftMaxAttempts = 2;

  /// 检测到插播广告 → 越过整个广告段。
  ///
  /// 先看**当前流的总时长**，它决定广告是什么形态、该用哪种跳过方式：
  ///
  /// - `target < total`：广告只是把播放位置打回了开头，**时间轴还是整片的**。
  ///   直接 `seek(target)` 即可，无黑屏、无中断。
  ///
  /// - `target >= total`：广告是**独立播放列表** —— 播放器被切到了一条时长只有
  ///   几十秒的流上，`duration` 也跟着变成了广告长度。在这种流里 seek 到第 30
  ///   分钟必然失败（目标超出范围），所以只能**重新 open 正片地址并从断点起播**。
  ///   代价是黑屏 1~2 秒，但比盯着赌博广告强。
  ///
  /// 四层保护，任何一条不满足就只保留「手动跳回」按钮、不自动动手：
  ///   1. 用户开着「自动跳过插播广告」开关；
  ///   2. 本次播放内没有判定过「时间轴异常」；
  ///   3. 60 秒冷却，避免短时间内反复触发；
  ///   4. 冷却期内又触发第二次 → 说明这条路不管用，就此收手交回给用户。
  ///
  /// ⚠️ 所有分支都必须写 WARNING 级日志。之前这里全是静默 `return`，用户反馈
  /// 广告还在时完全无从判断走了哪条路径 —— 而 `i()` 级别的日志根本不落盘。
  Future<void> _tryAutoSkipAd(Duration target) async {
    if (!GStorage.getSetting(SettingsKeys.autoSkipInsertAd)) {
      _logSkipSkip('开关已关闭');
      return;
    }
    if (_autoSkipDisabled) {
      _logSkipSkip('本次播放已判定时间轴异常，不再自动跳过');
      return;
    }

    final total = duration;
    if (total <= Duration.zero) {
      _logSkipSkip('当前时长为 0，判断不了广告形态');
      return;
    }

    final now = DateTime.now();
    final last = _lastAutoSkipAt;
    if (last != null && now.difference(last) < const Duration(seconds: 60)) {
      // 3 秒内又掉位：这**不是「广告又来了」**，而是上一次 seek 的落点本身就是广告。
      //
      // 实测依据（360资源《生化危机3》，时长 1:36:08）：playlist 共 2823 个分片，
      // 其中 2821 个都是 2.0 秒、#EXT-X-DISCONTINUITY 为 0、分片全在同一域名。
      // 也就是说广告被切成**同样 2 秒的分片**混在正片里，从清单上完全看不出哪几片
      // 是广告。mpv 按 EXTINF 找到第 235 片去播，那片恰好是广告，播 1 秒后 PTS 归零，
      // 于是又被拽回开头 —— 表现就是「跳了，但一秒后广告又出来」。
      //
      // 这种情况再 seek 回原断点毫无意义（只会落回同一段广告），
      // 所以改为**往后挪过广告区间**，落到广告之后的真正片段上。
      if (now.difference(last) < const Duration(seconds: 3)) {
        if (_adSeekAttempts < adShiftMaxAttempts) {
          _adSeekAttempts++;
          // 首次按「广告 20 秒 + 余量」跨；之后小步挪，尽量少跳正片。
          final shift = _adSeekAttempts == 1 ? adShiftStep : adShiftFineStep;
          final shifted = (_lastSkipTarget ?? target) + shift;
          if (shifted < total - const Duration(seconds: 5)) {
            KazumiLogger().w(
              'AdSkip: 落点本身就是广告（分片级插入、清单无任何标记），'
              '第 $_adSeekAttempts 次位移 ${shift.inSeconds}s → $shifted',
            );
            _lastSkipTarget = shifted;
            _lastAutoSkipAt = now;
            try {
              // 标记为用户 seek，避免位移后的位置变化又触发一轮检测
              markUserSeek();
              await mediaPlayer?.seek(shifted);
              currentPosition = shifted;
              positionBeforeDrop.value = null;
            } catch (error) {
              KazumiLogger().w('AdSkip: 位移 seek 失败', error: error);
            }
            return;
          }
        }
        // 位移用完仍落在广告里：**不再硬跳**。每多 seek 一次就多损失一段剧情
        // （这正是用户反馈的问题），而广告分片的 PTS 归零、播完后正片分片会把
        // position 拉回 ≥5s —— 那个跳变就是「广告结束」的天然信号，
        // 到时候正片自动接上，零剧情损失。见 _detectPositionDrop 的等待分支。
        _waitingAdEnd = true;
        positionBeforeDrop.value = null;
        KazumiLogger().w(
          'AdSkip: 位移 $_adSeekAttempts 次仍落在广告里，停止 seek，'
          '改为等广告播完（position 跳回 ≥5s 即视为结束）',
        );
        return;
      }

      _autoSkipStrikes++;
      if (_autoSkipStrikes >= 2) {
        _autoSkipDisabled = true;
        KazumiLogger().w(
          'AdSkip: 连续两次自动跳过都无效，本次播放内停止自动跳过'
          '（该源时间轴异常，只能手动跳回）',
        );
      } else {
        KazumiLogger().w('AdSkip: 60 秒内二次触发，本次跳过已省略');
      }
      return;
    }

    _autoSkipStrikes = 0;
    _adSeekAttempts = 0;
    _lastAutoSkipAt = now;

    if (target < total) {
      // 常规情形：时间轴看起来还是整片的，先按常规 seek。
      try {
        KazumiLogger().w('AdSkip: 检测到插播广告，尝试直接跳回 $target（时长 $total）');
        // 记下这次的目标：若 3 秒内又掉位，说明落点落在广告分片上，
        // 位移重试要以它为基准往后挪（见上面冷却段的注释）。
        _lastSkipTarget = target;
        await mediaPlayer?.seek(target);
        currentPosition = target;
        positionBeforeDrop.value = null;

        // 但 `duration` 不一定可靠 —— mpv 的时长/位置事件不保证谁先到，
        // 广告是独立播放列表时，判断的那一刻 duration 可能还没缩水。
        // 所以 seek 完等一拍，看落点是否真的到位；不到位就走重载。
        await Future<void>.delayed(const Duration(milliseconds: 900));
        final landed = currentPosition;
        if ((landed - target).abs() > const Duration(seconds: 10)) {
          KazumiLogger().w(
            'AdSkip: seek 未落到目标（落点 $landed / 目标 $target），判定为独立广告流',
          );
          await _reloadAtPosition(target);
        }
      } catch (error) {
        KazumiLogger().w('AdSkip: 直接 seek 失败，保留手动跳回按钮', error: error);
      }
      return;
    }

    KazumiLogger().w(
      'AdSkip: 断点 $target 超出当前时长 $total，广告是独立播放列表',
    );
    await _reloadAtPosition(target);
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
    // 用户主动动了进度条 = 接管播放，退出「等广告播完」的等待模式，
    // 否则广告结束后自动恢复正片时会被误当成异常。
    _waitingAdEnd = false;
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
