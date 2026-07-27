import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';
import '../../config/app_config.dart';

enum AppThemeSkin {
  modernBusiness,
  cream,
  graphitePurple,
  sonar,
}

class ThemeSkinNotifier extends StateNotifier<AppThemeSkin> {
  static const String _skinKey = 'theme_skin';

  ThemeSkinNotifier() : super(_readInitialSkin());

  static AppThemeSkin _readInitialSkin() {
    final box = Hive.box(AppConfig.settingsBox);
    final raw = box.get(_skinKey) as String?;
    // 仅识别当前在用的三套皮肤；老版本已删除的皮肤
    // （classic / darkTech / stellarGray）在持久化中残留时一律降级到默认，
    // 避免读到无效枚举后崩溃。
    for (final skin in AppThemeSkin.values) {
      if (raw == skin.name) return skin;
    }
    // 首次启动 / 老皮肤降级：默认使用极简商务风
    return AppThemeSkin.modernBusiness;
  }

  Future<void> setSkin(AppThemeSkin skin) async {
    if (state == skin) return;
    state = skin;
    final box = Hive.box(AppConfig.settingsBox);
    await box.put(_skinKey, skin.name);
  }
}

final appThemeSkinProvider =
    StateNotifierProvider<ThemeSkinNotifier, AppThemeSkin>(
  (ref) => ThemeSkinNotifier(),
);
