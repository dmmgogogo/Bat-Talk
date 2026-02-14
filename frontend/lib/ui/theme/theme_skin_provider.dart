import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';
import '../../config/app_config.dart';

enum AppThemeSkin {
  classic,
  darkTech,
  stellarGray,
}

class ThemeSkinNotifier extends StateNotifier<AppThemeSkin> {
  static const String _skinKey = 'theme_skin';

  ThemeSkinNotifier() : super(_readInitialSkin());

  static AppThemeSkin _readInitialSkin() {
    final box = Hive.box(AppConfig.settingsBox);
    final raw = box.get(_skinKey) as String?;
    if (raw == AppThemeSkin.darkTech.name) {
      return AppThemeSkin.darkTech;
    }
    if (raw == AppThemeSkin.classic.name) {
      return AppThemeSkin.classic;
    }
    if (raw == AppThemeSkin.stellarGray.name) {
      return AppThemeSkin.stellarGray;
    }
    // 首次启动默认使用暗色科技风
    return AppThemeSkin.darkTech;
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
