// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 通话界面组件：只看状态和回调，不碰通话服务。
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/call_signaling.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/call/call_video_view.dart';
import 'package:bat_talk/ui/widgets/sonar/skin_avatar.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _remote = SizedBox.expand(key: ValueKey('remote'));
const _local = SizedBox.expand(key: ValueKey('local'));
final _window = find.byKey(const ValueKey('call_small_window'));

final _selfPane = find.byKey(const ValueKey('call_pane_self'));
final _peerPane = find.byKey(const ValueKey('call_pane_peer'));

/// 记下画面组件被创建了几次：重新创建就可能黑一下。
class _Probe extends StatefulWidget {
  final String name;
  final List<String> created;
  _Probe(this.name, this.created) : super(key: ValueKey(name));
  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> {
  @override
  void initState() {
    super.initState();
    widget.created.add(widget.name);
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

const _sizes = [Size(390, 844), Size(844, 390), Size(900, 600)];

void main() {
  late List<String> log;
  setUp(() => log = []);

  CallViewState state({
    CallState call = CallState.connected,
    CallViewVideo video = CallViewVideo.available,
    CallViewCamera local = CallViewCamera.off,
    bool remote = false,
    CallSecurityPhase security = CallSecurityPhase.emojiReady,
    String name = 'Bob',
    String? notice,
    bool reconnecting = false,
    bool videoCall = false,
    String selfName = '',
  }) =>
      CallViewState(
        contactId: 9,
        contactName: name,
        callState: call,
        statusText: '03:27',
        security: CallSecurity(security, const ['🐶', '🌵', '🚀', '🎸']),
        video: video,
        isVideoCall: videoCall,
        selfName: selfName,
        localCamera: local,
        remoteCameraOn: remote,
        notice: notice,
        reconnecting: reconnecting,
      );

  Future<void> show(
    WidgetTester tester,
    CallViewState s, {
    Size size = const Size(390, 844),
    bool mac = false,
    AppLanguage language = AppLanguage.zh,
    double textScale = 1,
    bool accessible = false,
    bool settle = true,
    Widget remote = _remote,
    Widget local = _local,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    VoidCallback on(String name) => () => log.add(name);
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            accessibleNavigation: accessible,
          ),
          child: CallVideoView(
            state: s,
            text: AppText(language),
            remoteVideo: remote,
            localVideo: local,
            actions: CallViewActions(
              onHangup: on('挂断'),
              onToggleMute: on('静音'),
              onToggleCamera: on('摄像头'),
              onFlipCamera: mac ? null : on('翻转'),
              onToggleSpeaker: mac ? null : on('扬声器'),
              onDevices: mac ? (_) => log.add('设备') : null,
              onToggleFullscreen: mac ? on('全屏') : null,
              onCollapse: mac ? on('收起') : null,
              onAccept: on('接听'),
              onReject: on('拒绝'),
            ),
          ),
        ),
      ),
    ));
    await tester
        .pump(settle ? const Duration(milliseconds: 400) : Duration.zero);
  }

  double opacity(WidgetTester tester) => tester
      .widget<AnimatedOpacity>(find
          .ancestor(
              of: find.byIcon(Icons.call_end_rounded),
              matching: find.byType(AnimatedOpacity))
          .first)
      .opacity;

  Future<void> hide(WidgetTester tester) async {
    await tester.pump(CallVideoView.hideAfter);
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('断线：视频压暗并说明，按钮收起后还在，不挡点击；恢复后消失', (tester) async {
    final dim = find.byKey(const ValueKey('call_reconnecting'));
    for (final (language, label) in [
      (AppLanguage.zh, '正在重新连接…'),
      (AppLanguage.en, 'Reconnecting…'),
      (AppLanguage.ja, '再接続中…'),
    ]) {
      for (final size in _sizes) {
        await show(tester, state(remote: true, reconnecting: true),
            size: size, language: language, textScale: 1.3);
        expect(tester.getSize(dim), size);
        expect(find.text(label), findsOneWidget);
        // 语音没有画面，提示在按钮上方
        await show(tester, state(reconnecting: true),
            size: size, language: language, textScale: 1.3);
        expect(dim, findsNothing);
        expect(find.text(label), findsOneWidget);
        expect(find.text('03:27'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    }
    await show(tester, state(remote: true, reconnecting: true));
    await tester.pump(CallVideoView.hideAfter);
    await tester.pump(const Duration(milliseconds: 400));
    expect(dim, findsOneWidget);
    expect(opacity(tester), 0);
    await tester.tapAt(const Offset(195, 422));
    await tester.pump(const Duration(milliseconds: 400));
    expect(opacity(tester), 1);
    await show(tester, state(remote: true));
    expect(dim, findsNothing);
    expect(find.text('正在重新连接…'), findsNothing);
  });

  testWidgets('通话条：断线时时长旁边有提示，窄的时候不溢出', (tester) async {
    for (final language in AppLanguage.values) {
      for (final width in [320.0, 900.0]) {
        await tester.pumpWidget(MaterialApp(
          home: Center(
            child: SizedBox(
              width: width,
              child: CallCompactBar(
                state: state(
                    name: 'A very long contact name',
                    local: CallViewCamera.on,
                    reconnecting: true),
                text: AppText(language),
                onExpand: () {},
                onToggleMute: () {},
                onHangup: () {},
              ),
            ),
          ),
        ));
        expect(find.text(AppText(language).t('call_reconnecting')),
            findsOneWidget);
        expect(find.text('03:27'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    }
  });

  testWidgets('三种尺寸、三种语言、大字号、长名字都放得下，按钮全在屏幕里', (tester) async {
    for (final size in [
      ..._sizes,
      const Size(320, 568),
      const Size(480, 400)
    ]) {
      for (final language in AppLanguage.values) {
        for (final s in [
          state(local: CallViewCamera.on, remote: true),
          state(local: CallViewCamera.on),
          state(call: CallState.ringing, local: CallViewCamera.on),
          state(call: CallState.incoming),
          state(security: CallSecurityPhase.sasMissing, remote: true),
          state(
              video: CallViewVideo.temporarilyUnavailable,
              name: '名字很长' * 12,
              notice: '对方的版本可能不支持视频通话' * 2),
        ]) {
          await show(tester, s,
              size: size,
              mac: size.width >= 480 && size.height >= 400,
              language: language,
              textScale: 2);
          expect(tester.takeException(), isNull, reason: '$size $language');
          final screen = Offset.zero & size;
          final end = tester.getRect(find.byIcon(Icons.call_end_rounded));
          expect(screen.contains(end.topLeft), isTrue);
          expect(screen.contains(end.bottomRight), isTrue);
        }
      }
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('手机的按钮都接上了回调；电脑没有翻转和扬声器', (tester) async {
    final on = state(local: CallViewCamera.on, remote: true);
    await show(tester, on);
    for (final label in ['摄像头', '翻转', '静音', '扬声器', '挂断']) {
      final button = find
          .ancestor(of: find.text(label), matching: find.byType(Column))
          .first;
      await tester
          .tap(find.descendant(of: button, matching: find.byType(InkWell)));
    }
    expect(log, ['摄像头', '翻转', '静音', '扬声器', '挂断']);

    log.clear();
    await show(tester, on, size: const Size(900, 600), mac: true);
    expect(find.text('翻转'), findsNothing);
    expect(find.text('扬声器'), findsNothing);
    for (final icon in [
      Icons.tune_rounded,
      Icons.fullscreen_rounded,
      Icons.close_fullscreen_rounded,
    ]) {
      await tester.tap(find.byIcon(icon));
    }
    expect(log, ['设备', '全屏', '收起']);

    log.clear();
    await show(tester, state(call: CallState.incoming));
    await tester.tap(find.byIcon(Icons.call_rounded));
    await tester.tap(find.byIcon(Icons.call_end_rounded));
    expect(log, ['接听', '拒绝']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('摄像头按钮：明文通话没有，暂不可用时点不动并提示，可用时能点', (tester) async {
    await show(tester, state(video: CallViewVideo.unavailable));
    expect(find.text('摄像头'), findsNothing);

    for (final video in [
      CallViewVideo.temporarilyUnavailable,
      CallViewVideo.unknown
    ]) {
      await show(tester, state(video: video));
      await tester.tap(find.byIcon(Icons.videocam_off_rounded));
      expect(log, isEmpty);
      expect(find.text('视频暂不可用'),
          video == CallViewVideo.unknown ? findsNothing : findsOneWidget);
    }

    await show(tester, state());
    expect(find.text('翻转'), findsNothing, reason: '摄像头开着才有翻转');
    await tester.tap(find.byIcon(Icons.videocam_off_rounded));
    expect(log, ['摄像头']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('对方关摄像头：画面立刻移除，换成头像和名字', (tester) async {
    await show(tester, state(remote: true, local: CallViewCamera.on));
    expect(find.byKey(const ValueKey('remote')), findsOneWidget);
    expect(find.text('B'), findsNothing);
    await show(tester, state(local: CallViewCamera.on));
    expect(find.byKey(const ValueKey('remote')), findsNothing);
    expect(find.text('B'), findsOneWidget);
    expect(find.text('Bob'), findsOneWidget);
    expect(find.text('对方未开摄像头'), findsOneWidget);
    expect(_window, findsOneWidget);
    // 接通前不显示对方画面
    await show(tester, state(call: CallState.ringing, remote: true));
    expect(find.byKey(const ValueKey('remote')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('对方关摄像头的下一帧就没有画面，不带着最后一帧淡出', (tester) async {
    await show(tester, state(remote: true));
    await show(tester, state(), settle: false);
    expect(find.byKey(const ValueKey('remote')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('自己的画面：等待时铺满，接通后是小窗，关掉就没有', (tester) async {
    await show(
        tester, state(call: CallState.ringing, local: CallViewCamera.on));
    expect(_window, findsNothing);
    expect(tester.getSize(find.byKey(const ValueKey('local'))),
        const Size(390, 844));
    await show(tester, state(local: CallViewCamera.on, remote: true));
    expect(tester.getSize(_window).width, lessThan(130));
    await show(tester, state(local: CallViewCamera.starting));
    expect(find.byKey(const ValueKey('local')), findsNothing);
    expect(_window, findsOneWidget);
    await show(tester, state(remote: true));
    expect(find.byKey(const ValueKey('local')), findsNothing);
    expect(_window, findsOneWidget, reason: '小窗还在，换成自己的头像');
    expect(find.descendant(of: _selfPane, matching: find.byType(SkinAvatar)),
        findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('几秒没操作收起按钮；收起时点挂断的位置只会让按钮再出现', (tester) async {
    await show(tester, state(remote: true, local: CallViewCamera.on));
    expect(opacity(tester), 1);
    await hide(tester);
    expect(opacity(tester), 0);
    expect(_window, findsOneWidget, reason: '摄像头开着，小窗一直在');

    final hangup = tester.getCenter(find.byIcon(Icons.call_end_rounded));
    await tester.tapAt(hangup);
    await tester.pump(const Duration(milliseconds: 400));
    expect(log, isEmpty);
    expect(opacity(tester), 1);
    await tester.tapAt(hangup);
    expect(log, ['挂断']);

    // 每秒的计时重建不会让按钮一直留着
    await tester.pump(const Duration(seconds: 2));
    await show(tester, state(remote: true, local: CallViewCamera.on));
    await tester.pump(const Duration(seconds: 2));
    expect(opacity(tester), 0);

    // 对方关掉画面后按钮回来，并且不再收起
    await show(tester, state(local: CallViewCamera.on));
    expect(opacity(tester), 1);
    await hide(tester);
    expect(opacity(tester), 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('电脑上移动鼠标让按钮再出现；读屏时不收起；没核对成功的警告不收起', (tester) async {
    final s = state(remote: true, security: CallSecurityPhase.sasMissing);
    await show(tester, s, size: const Size(900, 600), mac: true);
    await hide(tester);
    expect(opacity(tester), 0);
    final warning = find.text('校验码未收到，无法核对');
    expect(find.ancestor(of: warning, matching: find.byType(AnimatedOpacity)),
        findsNothing);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(300, 300));
    addTearDown(mouse.removePointer);
    await mouse.moveTo(const Offset(320, 300));
    await tester.pump();
    expect(opacity(tester), 1);

    await tester.pumpWidget(const SizedBox());
    await show(tester, s, accessible: true);
    await hide(tester);
    expect(opacity(tester), 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('小窗：拖动跟手、松手吸到最近的角、不出界、不挡按钮', (tester) async {
    for (final size in _sizes) {
      await show(tester, state(remote: true, local: CallViewCamera.on),
          size: size);
      final screen = Offset.zero & size;
      Rect rect() => tester.getRect(_window);
      final start = rect();
      final buttons = tester.getRect(find.byIcon(Icons.call_end_rounded));
      expect(start.right, size.width - 12);
      expect(start.bottom, lessThan(buttons.top));

      final drag = await tester.startGesture(start.center);
      await drag.moveBy(const Offset(-30, 0));
      await tester.pump();
      final before = rect();
      await drag.moveBy(const Offset(-40, -25));
      await tester.pump();
      expect(rect().topLeft - before.topLeft, const Offset(-40, -25));
      await drag.moveBy(const Offset(-3000, -3000));
      await tester.pump();
      expect(screen.contains(rect().topLeft), isTrue);
      await drag.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(rect().left, 12, reason: '$size');
      expect(rect().center.dy, lessThan(size.height / 2));

      // 短短拖一下，回到原来的角
      final corner = rect();
      await tester.timedDrag(
          _window, const Offset(40, 0), const Duration(seconds: 1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(rect(), corner);
      await tester.pumpWidget(const SizedBox());
    }
  });

  Finder inPane(Finder pane, String key) =>
      find.descendant(of: pane, matching: find.byKey(ValueKey(key)));
  Finder letter(Finder pane, String text) =>
      find.descendant(of: pane, matching: find.text(text));

  Future<void> swap(WidgetTester tester) async {
    await tester.tap(_window);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('四种摄像头组合、互换前后：开着的显示画面，关着的显示头像', (tester) async {
    for (final size in _sizes) {
      for (final (local, remote) in [
        (true, true), (true, false), (false, true), (false, false), //
      ]) {
        final s = state(
            videoCall: true,
            selfName: '小明',
            local: local ? CallViewCamera.on : CallViewCamera.off,
            remote: remote);
        await show(tester, s, size: size);
        for (final swapped in [false, true]) {
          final reason = '$size 自己=$local 对方=$remote 互换=$swapped';
          if (swapped) await swap(tester);
          final big = swapped ? _selfPane : _peerPane;
          final small = swapped ? _peerPane : _selfPane;
          expect(tester.getSize(big), size, reason: reason);
          expect(tester.getSize(small).width, lessThan(size.width / 2),
              reason: reason);
          expect(tester.getRect(_window), tester.getRect(small));
          expect(inPane(_selfPane, 'local'),
              local ? findsOneWidget : findsNothing,
              reason: reason);
          expect(letter(_selfPane, '小'), local ? findsNothing : findsOneWidget,
              reason: reason);
          expect(inPane(_peerPane, 'remote'),
              remote ? findsOneWidget : findsNothing,
              reason: reason);
          expect(letter(_peerPane, 'B'), remote ? findsNothing : findsOneWidget,
              reason: reason);
          expect(find.text('Bob'), findsOneWidget, reason: '名字和时长一直是对方的');
          expect(find.text('03:27'), findsOneWidget);
          // 铺满的是实时画面才收起按钮
          await hide(tester);
          expect(opacity(tester), (swapped ? local : remote) ? 0 : 1,
              reason: reason);
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      }
    }
  });

  testWidgets('等待、接通、互换、拖动、收起按钮，画面组件都只创建一次', (tester) async {
    final created = <String>[];
    Future<void> to(CallViewState s, {bool settle = true}) =>
        show(tester, s,
            settle: settle,
            remote: _Probe('r', created),
            local: _Probe('l', created));
    await to(state(call: CallState.ringing, local: CallViewCamera.on));
    expect(tester.getSize(_selfPane), const Size(390, 844));

    // 接通：从铺满缩成小窗，中间有过渡
    await to(state(videoCall: true, local: CallViewCamera.on, remote: true),
        settle: false);
    await tester.pump(const Duration(milliseconds: 60));
    final half = tester.getSize(_selfPane).width;
    expect(half, inExclusiveRange(110, 388));
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.getSize(_selfPane).width, 108);

    for (var i = 0; i < 4; i++) {
      await swap(tester);
    }
    await tester.timedDrag(
        _window, const Offset(-300, -500), const Duration(seconds: 1));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await swap(tester);
    await hide(tester);
    expect(created, ['l', 'r']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('点小窗互换并让按钮出来；点大画面收起按钮；拖过的角互换后不变', (tester) async {
    final s = state(videoCall: true, local: CallViewCamera.on, remote: true);
    await show(tester, s);
    await tester.timedDrag(
        _window, const Offset(-300, 0), const Duration(seconds: 1));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final corner = tester.getRect(_selfPane);
    expect(corner.left, 12);
    expect(tester.getSize(_peerPane), const Size(390, 844), reason: '拖动不算点');
    await swap(tester);
    expect(tester.getRect(_peerPane), corner);
    expect(opacity(tester), 1);

    await tester.tapAt(const Offset(195, 300));
    await tester.pump(const Duration(milliseconds: 400));
    expect(opacity(tester), 0);
    expect(tester.getSize(_selfPane), const Size(390, 844));
    await swap(tester);
    expect(tester.getSize(_peerPane), const Size(390, 844));
    expect(opacity(tester), 1, reason: '互换时按钮也出来，再点一次就能挂断');
    expect(log, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('小窗上同一位置连点两下不触发任何按钮，按钮收起时也一样', (tester) async {
    for (final size in const [
      Size(320, 568), Size(390, 844), Size(430, 932), Size(844, 390),
      Size(900, 600), //
    ]) {
      for (final left in [false, true]) {
        for (final hidden in [true, false]) {
          final reason = '$size 左=$left 收起=$hidden';
          await show(tester,
              state(videoCall: true, local: CallViewCamera.on, remote: true),
              size: size, mac: size.width == 900);
          if (left) {
            await tester.timedDrag(
                _window, Offset(-size.width, 0), const Duration(seconds: 1));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));
            expect(tester.getRect(_window).left, 12, reason: reason);
          }
          if (hidden) await hide(tester);
          final at = tester.getRect(_window);
          final buttons = find.byType(CallRoundButton);
          for (var i = 0; i < buttons.evaluate().length; i++) {
            expect(tester.getRect(buttons.at(i)).overlaps(at), isFalse,
                reason: reason);
          }
          for (final point in [at.center, at.bottomCenter - const Offset(0, 2)]) {
            await tester.tapAt(point);
            await tester.pump(const Duration(milliseconds: 80));
            await tester.tapAt(point);
            await tester.pump(const Duration(milliseconds: 400));
          }
          expect(log, isEmpty, reason: reason);
          await tester.pumpWidget(const SizedBox());
        }
      }
    }
  });

  testWidgets('刚互换完 300 毫秒内按钮点不动，之后恢复', (tester) async {
    await show(tester,
        state(videoCall: true, local: CallViewCamera.on, remote: true));
    final hangup = tester.getCenter(find.byIcon(Icons.call_end_rounded));
    await tester.tap(_window);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.tapAt(hangup);
    expect(log, isEmpty);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    await tester.tapAt(hangup);
    expect(log, ['挂断']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('互换后对方关摄像头：下一帧小窗就是头像；自己关掉，按钮回来不再收起', (tester) async {
    await show(tester,
        state(videoCall: true, local: CallViewCamera.on, remote: true));
    await swap(tester);
    await hide(tester);
    expect(opacity(tester), 0);
    await show(tester, state(videoCall: true, local: CallViewCamera.on),
        settle: false);
    expect(find.byKey(const ValueKey('remote')), findsNothing);
    expect(letter(_peerPane, 'B'), findsOneWidget);
    expect(find.text('对方未开摄像头'), findsOneWidget);
    await show(tester, state(videoCall: true), settle: false);
    expect(find.byKey(const ValueKey('local')), findsNothing);
    await tester.pump(const Duration(milliseconds: 400));
    expect(opacity(tester), 1);
    await hide(tester);
    expect(opacity(tester), 1);
    expect(tester.getSize(_selfPane), const Size(390, 844), reason: '布局不自己换回去');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('语音通话没有小窗；中途任一方开摄像头就有，关掉后还在', (tester) async {
    for (final s in [
      state(local: CallViewCamera.starting),
      state(local: CallViewCamera.on, videoCall: true),
      state(remote: true, videoCall: true),
    ]) {
      await show(tester, state());
      expect(_window, findsNothing);
      expect(_selfPane, findsNothing);
      await show(tester, s);
      expect(_window, findsOneWidget);
      if (s.isVideoCall) {
        await show(tester, state(videoCall: true));
        expect(_window, findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox());
    }
    // 接通前也没有
    await show(tester, state(call: CallState.ringing, videoCall: true));
    expect(_window, findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('互换后断线：只压暗对方的小窗，文字在按钮上方；自己的画面不压暗', (tester) async {
    CallViewState s(bool lost) => state(
        videoCall: true,
        local: CallViewCamera.on,
        remote: true,
        reconnecting: lost);
    await show(tester, s(true));
    final full = find.byKey(const ValueKey('call_reconnecting'));
    final small = find.byKey(const ValueKey('call_reconnecting_small'));
    expect(full, findsOneWidget);
    expect(small, findsNothing);
    await tester.tap(_window);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(full, findsNothing);
    expect(tester.getRect(small), tester.getRect(_window));
    expect(find.text('正在重新连接…'), findsOneWidget);
    await show(tester, s(false));
    expect(small, findsNothing);
    expect(find.text('正在重新连接…'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('下一通恢复默认布局；拖到一半双画面没了，不会卡住', (tester) async {
    final s = state(videoCall: true, local: CallViewCamera.on, remote: true);
    await show(tester, s);
    await tester.timedDrag(
        _window, const Offset(-300, -500), const Duration(seconds: 1));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await swap(tester);
    final drag = await tester.startGesture(tester.getCenter(_window));
    await drag.moveBy(const Offset(40, 40));
    await drag.moveBy(const Offset(40, 40));
    await tester.pump();
    await show(tester, state(call: CallState.ended));
    expect(_window, findsNothing);
    await drag.up();
    await show(tester, state(call: CallState.idle));
    await show(tester, s);
    expect(tester.getSize(_peerPane), const Size(390, 844));
    expect(tester.getRect(_selfPane).right, 378);
    await hide(tester);
    expect(opacity(tester), 0, reason: '拖动状态清掉了，按钮照常收起');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('接通后没有常驻动画，关掉后没有剩下的计时器', (tester) async {
    await show(tester, state(call: CallState.ringing));
    expect(tester.binding.hasScheduledFrame, isTrue, reason: '等待时头像在动');
    await show(tester, state());
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(tester.binding.hasScheduledFrame, isFalse);
    await show(tester, state(remote: true));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('通话条：点条展开，点按钮不展开；按钮靠右；窄了省略名字', (tester) async {
    for (final width in [900.0, 320.0]) {
      log.clear();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: width,
            child: CallCompactBar(
              state: state(local: CallViewCamera.on, name: '名字很长' * 30),
              text: const AppText(AppLanguage.zh),
              onExpand: () => log.add('展开'),
              onToggleMute: () => log.add('静音'),
              onHangup: () => log.add('挂断'),
            ),
          ),
        ),
      ));
      tester.view.physicalSize = const Size(900, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byIcon(Icons.videocam_rounded), findsOneWidget);
      expect(tester.getRect(find.byIcon(Icons.call_end_rounded)).right,
          greaterThan(width - 30));
      await tester.tap(find.byIcon(Icons.mic_rounded));
      await tester.tap(find.byIcon(Icons.call_end_rounded));
      await tester.tap(find.text('03:27'));
      expect(log, ['静音', '挂断', '展开']);
    }
  });

  for (final (name, size) in [
    ('手机竖屏', const Size(390, 844)),
    ('手机横屏', const Size(844, 390)),
    ('电脑浮层', const Size(760, 720)),
  ]) {
    testWidgets('$name：纯白画面上，顶部文字和按钮文字的对比度够 4.5', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const text = AppText(AppLanguage.zh);
      await tester.pumpWidget(MaterialApp(
        home: CallVideoView(
          text: text,
          state: const CallViewState(
            contactId: 7,
            contactName: 'Bob',
            callState: CallState.connected,
            statusText: '03:27',
            security: CallSecurity(
                CallSecurityPhase.emojiReady, ['1', '2', '3', '4']),
            remoteCameraOn: true,
          ),
          actions: CallViewActions(onHangup: () {}, onToggleMute: () {}),
          remoteVideo: const ColoredBox(color: Colors.white),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 400));

      double contrast(String scrim, Finder label, {required bool top}) {
        final box = find.byKey(ValueKey(scrim));
        final gradient = (tester.widget<Container>(box).decoration!
            as BoxDecoration)
            .gradient! as LinearGradient;
        final area = tester.getRect(box), at = tester.getRect(label);
        // 离屏幕边最远、暗角最浅的那一侧
        final t = top
            ? (at.bottom - area.top) / area.height
            : (area.bottom - at.top) / area.height;
        final stops = gradient.stops!;
        final i = stops.lastIndexWhere((s) => s <= t).clamp(0, 2);
        final color = Color.lerp(gradient.colors[i], gradient.colors[i + 1],
            (t - stops[i]) / (stops[i + 1] - stops[i]))!;
        final behind = Color.alphaBlend(color, Colors.white);
        return 1.05 / (behind.computeLuminance() + 0.05);
      }

      expect(tester.getRect(find.byKey(const ValueKey('call_scrim_top'))).bottom,
          lessThanOrEqualTo(tester
              .getRect(find.byKey(const ValueKey('call_scrim_bottom')))
              .top),
          reason: '上下暗角不重叠');
      for (final s in ['Bob', '03:27', text.t('sonar_sas_hint')]) {
        expect(contrast('call_scrim_top', find.text(s), top: true),
            greaterThanOrEqualTo(4.5),
            reason: s);
      }
      if (size.height > 480) {
        expect(
            contrast('call_scrim_bottom', find.text(text.t('call_hangup')),
                top: false),
            greaterThanOrEqualTo(4.5));
      }
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('收起条放不下「对方可能不在线」时省略，不溢出', (tester) async {
    const text = AppText(AppLanguage.ja);
    final status = text.t('call_ringing_offline');
    await tester.pumpWidget(MaterialApp(
      home: Center(
        child: SizedBox(
          width: 360,
          child: CallCompactBar(
            state: CallViewState(
              contactId: 9,
              contactName: '名字很长很长很长很长的联系人',
              callState: CallState.ringing,
              statusText: status,
            ),
            text: text,
            onExpand: () {},
            onToggleMute: () {},
            onHangup: () {},
          ),
        ),
      ),
    ));
    expect(tester.takeException(), isNull);
    expect(find.text(status), findsOneWidget);
  });
}
