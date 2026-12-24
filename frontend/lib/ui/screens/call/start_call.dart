// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../platform/desktop_caps.dart';
import '../../../services/call_service.dart';
import '../../../services/photo_capture.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../utils/dialogs.dart';
import '../../route_stack.dart';
import '../../i18n/app_text.dart';
import 'call_camera.dart';
import 'call_screen.dart';

/// 要显示的一通电话。
@immutable
class CallTarget {
  final int contactId;
  final String contactName;
  final String? contactAvatar;
  final bool isOutgoing;

  /// 拨出的类型，或来电的类型。
  final bool video;

  const CallTarget({
    required this.contactId,
    required this.contactName,
    this.contactAvatar,
    required this.isOutgoing,
    this.video = false,
  });
}

/// 显示通话界面，拨出和接听共用。返回的 Future 在界面收起之后完成。
///
/// 拨出时由界面里的 `CallSessionController.start()` 真正拨打。
/// 来电时电话还没有接听：界面就位、可以做耗时的原生调用时调一次 [onReady]，
/// 不调就不会接听。
typedef CallPresenter = Future<void> Function(
    NavigatorState navigator, CallTarget call,
    {VoidCallback? onReady});

/// 现在用哪种方式显示。手机推整页；电脑启动时换成主窗口里的浮层。
CallPresenter presentCall = pushCallScreen;

/// 发起通话，所有入口共用。通话界面收起后返回 true；没有发起时返回 false。
/// 对方公钥变更、麦克风权限等在 CallService.makeCall 里检查，由通话界面提示。
Future<bool> startCall(
  BuildContext context,
  AppText text, {
  required int contactId,
  required String contactName,
  String? contactAvatar,
  bool video = false,
}) async {
  if (!DesktopCaps.calls || _refused(context, text)) return false;
  if (video) {
    if (!await confirmCameraIntro(context, text)) return false;
    // 看说明的时候可能来了电话
    if (!context.mounted || _refused(context, text)) return false;
  }
  await presentCall(
    Navigator.of(context),
    CallTarget(
      contactId: contactId,
      contactName: contactName,
      contactAvatar: contactAvatar,
      isOutgoing: true,
      video: video,
    ),
  );
  return true;
}

/// 菜单里的「语音通话」「视频通话」两行。先关掉菜单 [sheet] 再拨。
List<Widget> callMenuTiles(BuildContext sheet, AppText text,
        {required void Function(bool video) onCall}) =>
    [
      for (final (video, icon, key) in const [
        (false, Icons.call, 'voice_call'),
        (true, Icons.videocam, 'call_video'),
      ])
        ListTile(
          leading: Icon(icon),
          title: Text(text.t(key)),
          onTap: () {
            Navigator.pop(sheet);
            onCall(video);
          },
        ),
    ];

bool _refused(BuildContext context, AppText text) {
  final reason = SignalProtocolService().identityReadOnly
      ? 'identity_read_only'
      : CallService().state != CallState.idle
          ? 'call_still_active'
          : null;
  if (reason == null) return false;
  showSnackBar(context, text.t(reason));
  return true;
}

/// 手机：推一个整页。
Future<void> pushCallScreen(NavigatorState navigator, CallTarget call,
    {VoidCallback? onReady}) {
  // 接听时系统相机可能开着，盖住通话页，还占着摄像头
  if (!call.isOutgoing) unawaited(PhotoCapture.dismissCamera());
  final route = MaterialPageRoute<void>(
    settings: const IndependentRoute(),
    builder: (_) => CallScreen(
      contactId: call.contactId,
      contactName: call.contactName,
      contactAvatar: call.contactAvatar,
      isOutgoing: call.isOutgoing,
      video: call.video,
    ),
  );
  final closed = navigator.push(route);
  if (onReady != null) _afterTransition(route, onReady);
  return closed;
}

/// 通话页滑入动画结束后再接听。
///
/// 接听要建 PeerConnection、切音频会话、开麦克风、设扬声器路由，都是原生调用；
/// iOS 上它们和 Flutter 画帧共用主线程，放在转场中间会让滑入动画明显卡一下。
/// 动画被打断（滑入途中被关掉等）拿不到 completed，用兜底计时保证照样接听，
/// 和改动前「推页面后必接听」的行为一致；answerCall 自己会检查是否仍在来电状态。
///
/// 不能看 push 后的「当前状态」：Hero 机制会在推入那一帧把新页面设成 offstage，
/// 此时 route.animation 临时指向恒为 completed 的动画；所以只认之后发生的
/// 「变成 completed」这次通知。
void _afterTransition(ModalRoute<void> route, VoidCallback onReady) {
  final animation = route.animation;
  if (animation == null) {
    onReady();
    return;
  }

  var done = false;
  late final AnimationStatusListener listener;
  void ready() {
    if (done) return;
    done = true;
    animation.removeStatusListener(listener);
    onReady();
  }

  listener = (status) {
    if (status == AnimationStatus.completed) ready();
  };
  animation.addStatusListener(listener);
  // 兜底时长要明显长于 iOS 滑入动画（约 500ms），慢机首帧拖长时也不至于半路开始接听。
  Future<void>.delayed(const Duration(milliseconds: 1200), ready);
}
