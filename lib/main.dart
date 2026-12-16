import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:perzutv/app_module.dart';
import 'package:perzutv/app_widget.dart';
import 'package:flutter_modular/flutter_modular.dart';
import 'package:perzutv/bean/settings/theme_provider.dart';
import 'package:path_provider/path_provider.dart';
import 'package:perzutv/services/storage/storage.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:perzutv/services/network/metered_network_service.dart';
import 'package:perzutv/services/network/ech_http_licenses.dart';
import 'package:perzutv/services/network/proxy_manager.dart';
import 'package:perzutv/services/network/system_proxy_service.dart';
import 'package:perzutv/services/movie/remote_source_catalog.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:window_manager/window_manager.dart';
import 'package:perzutv/pages/error/storage_error_page.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:perzutv/utils/device.dart';
import 'package:perzutv/services/platform/desktop_window_config.dart';
import 'package:perzutv/services/platform/webview_feature_service.dart';
import 'package:perzutv/bean/dialog/dialog_helper.dart';
import 'package:perzutv/navigation.dart';
import 'package:perzutv/services/storage/legacy_data_migration.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  registerEchHttpLicenses();
  MediaKit.ensureInitialized();
  if (Platform.isAndroid || Platform.isIOS) {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarDividerColor: Colors.transparent,
      statusBarColor: Colors.transparent,
    ));
  }

  if (Platform.isAndroid) {
    await WebViewFeatureService.initialize();
  }

  try {
    // 改名后 Windows 的数据目录会变（由 exe 版本信息推导），首次启动先把旧数据搬过来。
    await migrateLegacyWindowsAppDataIfNeeded();
    final hivePath = '${(await getApplicationSupportDirectory()).path}/hive';
    await Hive.initFlutter(hivePath);
    await GStorage.init();
  } catch (e) {
    debugPrint('Storage initialization failed: $e');

    if (isDesktop()) {
      await windowManager.ensureInitialized();
      windowManager.waitUntilReadyToShow(null, () async {
        // window_manager controls desktop visibility to avoid startup flicker.
        await windowManager.show();
        await windowManager.focus();
      });
    }
    runApp(MaterialApp(
        title: '初始化失败',
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        supportedLocales: const [
          Locale.fromSubtags(
              languageCode: 'zh', scriptCode: 'Hans', countryCode: "CN")
        ],
        locale: const Locale.fromSubtags(
            languageCode: 'zh', scriptCode: 'Hans', countryCode: "CN"),
        builder: (context, child) {
          return const StorageErrorPage();
        }));
    return;
  }
  final showWindowButton = DesktopWindowConfig.showWindowButton;
  if (isDesktop()) {
    await windowManager.ensureInitialized();
    final lowResolution = await isLowResolution();
    final windowOptions = WindowOptions(
      size: lowResolution ? const Size(840, 600) : const Size(1280, 860),
      center: true,
      skipTaskbar: false,
      // macOS embeds native buttons in the Flutter view.
      titleBarStyle: (Platform.isMacOS || !showWindowButton)
          ? TitleBarStyle.hidden
          : TitleBarStyle.normal,
      windowButtonVisibility: showWindowButton,
      title: 'Perzutv',
    );
    windowManager.waitUntilReadyToShow(windowOptions, () async {
      // window_manager controls desktop visibility to avoid startup flicker.
      await windowManager.show();
      await windowManager.focus();
    });
  }
  if (Platform.isWindows) {
    SystemProxyService.init();
  }
  await MeteredNetworkService.refresh();
  ProxyManager.applyProxy();
  // 远端源目录：先用上次缓存的（同步读 Hive），过期了再后台静默刷新。
  // 必须赶在第一次 MovieSourceManager.all() 之前 load，否则首屏会先闪一下兜底名单。
  RemoteSourceCatalog.loadFromCache();
  unawaited(RemoteSourceCatalog.refreshIfStale());
  runApp(
    ModularApp(
      module: appModule,
      navigatorKey: rootNavigatorKey,
      navigatorObservers: [KazumiDialog.observer, rootRouteObserver],
      defaultTransition: TransitionType.material,
      provide: (scoped) {
        scoped.addChangeNotifier<ThemeProvider>(ThemeProvider.new);
      },
      child: const AppWidget(),
    ),
  );
}
