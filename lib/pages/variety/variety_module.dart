import 'package:flutter_modular/flutter_modular.dart';
import 'package:perzutv/pages/variety/variety_controller.dart';
import 'package:perzutv/pages/variety/variety_page.dart';

/// 「综艺」Tab，挂在 `/tab` 下 → 完整路径 `/tab/variety`。
///
/// 与 [animeModule] 完全同构：[VarietyController] 在模块里注册成单例，
/// Tab 状态在切换 Tab 之间保留。数据层见 `services/movie/variety_catalog_service.dart`
/// —— 那是动漫那份的副本而非共用，理由见该文件头部注释。
final varietyModule = createModule(
  path: '/variety',
  register: (c) {
    c
      ..addSingleton<VarietyController>(VarietyController.new)
      ..route(
        '/',
        transition: TransitionType.none,
        child: (context, state) => VarietyPage(
          controller: inject<VarietyController>(),
        ),
      );
  },
);
