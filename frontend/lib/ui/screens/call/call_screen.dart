// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/message_provider.dart';
import '../../../services/call_service.dart';
import '../../../services/chat_visibility.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../../utils/dialogs.dart';
import 'call_camera.dart';
import 'call_session_controller.dart';
import 'call_session_view.dart';

/// 手机的通话页，语音和视频共用：整页的 [CallSessionView]。
class CallScreen extends ConsumerStatefulWidget {
  final int contactId;
  final String contactName;
  final String? contactAvatar;
  final bool isOutgoing;

  /// 拨的是视频，来电不用传。
  final bool video;

  @visibleForTesting
  final CallService? callService;

  const CallScreen({
    super.key,
    required this.contactId,
    required this.contactName,
    this.contactAvatar,
    required this.isOutgoing,
    this.video = false,
    this.callService,
  });

  @override
  ConsumerState<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends ConsumerState<CallScreen> {
  late final CallSessionController _call = CallSessionController(
    contactId: widget.contactId,
    isOutgoing: widget.isOutgoing,
    video: widget.video,
    callService: widget.callService,
    onConfirmCamera: () async =>
        mounted &&
        await confirmCameraIntro(
            context, AppText(ref.read(appLanguageProvider)),
            closeOn: _call.whenEnded),
    onEnded: _showEndMessage,
    onClose: _close,
    onRecordSent: () => ref.invalidate(conversationsProvider),
  );

  @override
  void initState() {
    super.initState();
    ChatVisibility.callPageOpened(this);
    _call.start();
  }

  @override
  void dispose() {
    ChatVisibility.callPageClosed(this);
    _call.dispose();
    super.dispose();
  }

  void _showEndMessage(CallStateEvent event) {
    final end = CallSessionController.endMessage(
        event, AppText(ref.read(appLanguageProvider)));
    if (end == null) return;
    showToastOn(ScaffoldMessenger.of(context), end.message,
        duration: end.duration);
  }

  /// 只关自己这一页：上面可能已经弹出下一通来电。
  void _close() {
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    route.isCurrent
        ? Navigator.of(context).pop()
        : Navigator.of(context).removeRoute(route);
  }

  @override
  Widget build(BuildContext context) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        // 返回手势不能关掉页面：通话和摄像头还开着，却没有画面和挂断按钮了
        child: PopScope(
          canPop: false,
          child: Scaffold(
            body: CallSessionView(
              call: _call,
              text: AppText(ref.watch(appLanguageProvider)),
              contactName: widget.contactName,
              contactAvatar: widget.contactAvatar,
            ),
          ),
        ),
      );
}
