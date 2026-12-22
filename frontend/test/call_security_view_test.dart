// 通话页的安全状态显示：所有皮肤都显示 emoji，明文不能标成加密，超时不留白。
import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/call_signaling.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/call/call_screen.dart';
import 'package:bat_talk/ui/screens/call/call_security_view.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

void main() {
  const emoji = ['🐶', '🐱', '🐭', '🐹', '🐰', '🦊'];
  final security = CallService().security as ValueNotifier<CallSecurity>;
  late AppText t;

  setUp(() async {
    await openMemoryBox(AppConfig.settingsBox);
    t = AppText(AppLanguageNotifier.currentLanguage());
  });
  tearDown(Hive.close);

  final skins = {'默认': ThemeData.dark(), '声呐': AppSkin.sonarDarkTheme()};
  for (final MapEntry(key: name, value: theme) in skins.entries) {
    testWidgets('$name皮肤：各状态的显示', (tester) async {
      security.value = const CallSecurity(CallSecurityPhase.pending);
      await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
          theme: theme,
          home: const CallScreen(
              contactId: 9, contactName: 'Bob', isOutgoing: false),
        ),
      ));
      await tester.pump();
      final badge = t.t(name == '声呐' ? 'sonar_call_p2p' : 'call_e2e_encrypted');
      expect(find.text(badge), findsOneWidget);
      expect(find.text(t.t('call_sas_missing')), findsNothing);

      security.value = const CallSecurity(CallSecurityPhase.emojiReady, emoji);
      await tester.pump();
      for (final e in emoji) {
        expect(find.text(e), findsOneWidget);
      }

      security.value = const CallSecurity(CallSecurityPhase.sasMissing);
      await tester.pump();
      expect(find.text(t.t('call_sas_missing')), findsOneWidget);
      expect(find.text(emoji.first), findsNothing);

      security.value = const CallSecurity(CallSecurityPhase.plain);
      await tester.pump();
      expect(find.text(t.t('call_signal_plain')), findsOneWidget);
      expect(find.text(badge), findsNothing);
      expect(find.text(t.t('sonar_code_verified')), findsNothing);
      expect(find.text(emoji.first), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  test('每种原因、每种语言都有文案', () {
    for (final language in AppLanguage.values) {
      final text = AppText(language);
      final all = {
        for (final n in CallNotice.values) callNoticeText(n, text),
        for (final key in [
          'call_signal_plain',
          'call_sas_missing',
          'call_notice_missed'
        ])
          text.t(key),
      };
      expect(all, hasLength(CallNotice.values.length + 3));
      expect(all.where((s) => RegExp(r'^[a-z_]+$').hasMatch(s)), isEmpty);
    }
  });
}
