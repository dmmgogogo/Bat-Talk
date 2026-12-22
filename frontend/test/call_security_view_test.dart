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
      final ready = t.t(name == '声呐' ? 'sonar_call_p2p' : 'call_e2e_encrypted');
      final neutral = t.t('call_e2e_encrypted');
      Color? colorOf(String label) =>
          tester.widget<Text>(find.text(label)).style?.color;
      Future<void> show(CallSecurity value) async {
        security.value = value;
        await tester.pump();
      }

      // 还没有校验码：只说加密，不用已核对的口吻和颜色
      expect(find.text(neutral), findsOneWidget);
      expect(find.text(t.t('sonar_call_p2p')), findsNothing);
      expect(find.text(t.t('call_sas_missing')), findsNothing);
      final neutralColor = colorOf(neutral);

      await show(const CallSecurity(CallSecurityPhase.emojiReady, emoji));
      for (final e in emoji) {
        expect(find.text(e), findsOneWidget);
      }
      expect(colorOf(ready), isNot(neutralColor));

      await show(const CallSecurity(CallSecurityPhase.sasMissing));
      expect(find.text(t.t('call_sas_missing')), findsOneWidget);
      expect(colorOf(t.t('call_unverified')), Colors.orange);
      expect(find.text(ready), findsNothing);
      expect(find.text(neutral), findsNothing);
      expect(find.text(emoji.first), findsNothing);

      await show(const CallSecurity(CallSecurityPhase.plain));
      expect(colorOf(t.t('call_signal_plain')), Colors.orange);
      expect(find.text(ready), findsNothing);
      expect(find.text(neutral), findsNothing);
      expect(find.text(emoji.first), findsNothing);

      // 通话已结束：可能是明文通话，不能标成加密
      await show(const CallSecurity(CallSecurityPhase.none));
      expect(find.text(ready), findsNothing);
      expect(find.text(neutral), findsNothing);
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
          'call_notice_missed',
          'call_unverified',
        ])
          text.t(key),
      };
      expect(all, hasLength(CallNotice.values.length + 4));
      expect(all.where((s) => RegExp(r'^[a-z_]+$').hasMatch(s)), isEmpty);
    }
  });

  test('被拒来电的提示带来电人名字，名字里的占位符不展开', () {
    const call = RefusedCall(9, CallNotice.clockSkew);
    for (final language in AppLanguage.values) {
      final text = AppText(language);
      final shown = refusedCallText(call, 'Bob{reason}', text);
      expect(shown, contains('Bob{reason}'));
      expect(shown, contains(callNoticeText(call.notice, text)));
      expect(shown, isNot(contains('{name}')));
    }
  });
}
