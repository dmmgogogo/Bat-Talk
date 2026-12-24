// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../services/call_service.dart';
import '../../../services/chat_visibility.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import 'call_session_view.dart';
import 'phone_call.dart';

/// 手机的通话页，语音和视频共用：整页的 [CallSessionView]。
///
/// 返回按钮和安卓返回键都是收成小窗，见 [PhoneCall.minimize]。
class CallScreen extends ConsumerStatefulWidget {
  final PhoneCall call;

  /// 自己新建一通。
  CallScreen({
    super.key,
    required int contactId,
    required String contactName,
    String? contactAvatar,
    required bool isOutgoing,

    /// 拨的是视频，来电不用传。
    bool video = false,
    @visibleForTesting CallService? callService,
  }) : call = PhoneCall(
          contactId: contactId,
          contactName: contactName,
          contactAvatar: contactAvatar,
          isOutgoing: isOutgoing,
          video: video,
          service: callService,
        );

  const CallScreen.session(this.call, {super.key});

  @override
  ConsumerState<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends ConsumerState<CallScreen> {
  /// 外层重建时可能传进来新的，一直用最初那一通。
  late final PhoneCall _call = widget.call;
  Route<void>? _route;
  bool _attached = false;

  @override
  void initState() {
    super.initState();
    ChatVisibility.callPageOpened(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_attached) return;
    _attached = true;
    _route = ModalRoute.of(context) as Route<void>?;
    _call.attach(context);
  }

  @override
  void dispose() {
    ChatVisibility.callPageClosed(this);
    _call.detach(_route);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        // 直接退出的话通话和摄像头还开着，却没有画面和挂断按钮，所以返回时留下小窗
        child: PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) _call.minimize();
          },
          child: Scaffold(
            body: CallSessionView(
              call: _call.controller,
              text: AppText(ref.watch(appLanguageProvider)),
              contactName: _call.contactName,
              contactAvatar: _call.contactAvatar,
              onBack: _call.minimize,
            ),
          ),
        ),
      );
}
