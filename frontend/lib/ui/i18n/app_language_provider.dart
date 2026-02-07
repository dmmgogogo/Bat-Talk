import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';
import '../../config/app_config.dart';

enum AppLanguage {
  en('en'),
  zh('zh'),
  ja('ja');

  final String code;
  const AppLanguage(this.code);
}

class AppLanguageNotifier extends StateNotifier<AppLanguage> {
  static const String _languageKey = 'app_language';

  AppLanguageNotifier() : super(_readInitialLanguage());

  /// 从 Hive 直接读取当前语言（供非 Widget 代码使用）
  static AppLanguage currentLanguage() => _readInitialLanguage();

  static AppLanguage _readInitialLanguage() {
    final box = Hive.box(AppConfig.settingsBox);
    final raw = box.get(_languageKey) as String?;
    if (raw == AppLanguage.zh.code) return AppLanguage.zh;
    if (raw == AppLanguage.ja.code) {
      return AppLanguage.ja;
    }
    return AppLanguage.en;
  }

  Future<void> setLanguage(AppLanguage language) async {
    if (state == language) return;
    state = language;
    final box = Hive.box(AppConfig.settingsBox);
    await box.put(_languageKey, language.code);
  }
}

final appLanguageProvider =
    StateNotifierProvider<AppLanguageNotifier, AppLanguage>(
  (ref) => AppLanguageNotifier(),
);
