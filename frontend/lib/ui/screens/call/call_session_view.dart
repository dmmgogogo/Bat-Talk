// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../../providers/contact_avatar_seed.dart';
import '../../../providers/user_provider.dart';
import '../../../models/user_profile.dart';
import '../../../services/call_control.dart';
import '../../../services/call_service.dart';
import '../../i18n/app_text.dart';
import 'call_camera.dart';
import 'call_session_controller.dart';
import 'call_video_view.dart';
import 'call_voice_wave.dart';

/// 已经加载的本人资料，没有就是 null，不为它发请求。
UserProfile? _selfProfile(BuildContext context) {
  final container = ProviderScope.containerOf(context, listen: false);
  // 没人用时会销毁，用 exists 避免重新创建
  return container.exists(userProfileProvider)
      ? container.read(userProfileProvider).valueOrNull
      : null;
}

/// 把 [call] 的状态变成 [CallVideoView] 和 [CallCompactBar] 要显示的内容。
CallViewState callViewState(
  BuildContext context,
  CallSessionController call,
  AppText text, {
  required String contactName,
  String? contactAvatar,
  bool isFullscreen = false,
}) {
  final video = call.video;
  final self = _selfProfile(context);
  return CallViewState(
    contactId: call.contactId,
    contactName: contactName,
    contactAvatar: contactAvatar,
    avatarSeed: contactAvatarSeedOf(context, call.contactId),
    selfName: self?.displayName ?? '',
    selfAvatar: self?.avatarUrl,
    // 和个人页同一个种子
    selfSeed: self?.username,
    isVideoCall: video.isVideoCall,
    callState: call.state,
    statusText: call.statusText(text),
    security: call.security,
    video: switch (video.availability) {
      CallVideoAvailability.unknown => CallViewVideo.unknown,
      CallVideoAvailability.available => CallViewVideo.available,
      CallVideoAvailability.temporarilyUnavailable =>
        CallViewVideo.temporarilyUnavailable,
      CallVideoAvailability.unavailable => CallViewVideo.unavailable,
    },
    localCamera: switch (video.localCamera) {
      CallCameraState.off => CallViewCamera.off,
      CallCameraState.on => CallViewCamera.on,
      // 还没发给对方，但本机已经有画面了：照样显示，也能关
      CallCameraState.starting => call.localVideo == null
          ? CallViewCamera.starting
          : CallViewCamera.on,
    },
    remoteCameraOn: video.remoteCamera,
    isMuted: call.isMuted,
    isSpeakerOn: call.isSpeakerOn,
    isFullscreen: isFullscreen,
    reconnecting: call.reconnecting,
    notice: call.noticeText(text),
  );
}

/// 一通电话的界面：接好状态、画面和按钮的 [CallVideoView]。手机整页和电脑浮层共用，
/// [call] 由使用方创建、开始和释放。后几个回调是电脑浮层的，不传就没有那个按钮。
class CallSessionView extends StatelessWidget {
  final CallSessionController call;
  final AppText text;
  final String contactName;
  final String? contactAvatar;

  /// 电脑没有听筒和外放之分。
  final bool showsSpeaker;

  /// 电脑的摄像头不分前后。
  final bool showsFlip;
  final bool isFullscreen;
  final ValueChanged<BuildContext>? onDevices;
  final VoidCallback? onToggleFullscreen;
  final VoidCallback? onCollapse;

  /// 手机整页左上角的返回，收成小窗。
  final VoidCallback? onBack;

  const CallSessionView({
    super.key,
    required this.call,
    required this.text,
    required this.contactName,
    this.contactAvatar,
    this.showsSpeaker = true,
    this.showsFlip = true,
    this.isFullscreen = false,
    this.onDevices,
    this.onToggleFullscreen,
    this.onCollapse,
    this.onBack,
  });

  /// 用户点摄像头。第一次打开前先说明，之后才会触发系统权限框。
  static Future<void> toggleCamera(
      BuildContext context, CallSessionController call, AppText text) async {
    if (call.video.localCamera == CallCameraState.off &&
        !await confirmCameraIntro(context, text, closeOn: call.whenEnded)) {
      return;
    }
    await call.toggleCamera();
  }

  Widget _video(RTCVideoRenderer renderer, {bool mirror = false}) =>
      RTCVideoView(
        renderer,
        mirror: mirror,
        objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
      );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: call,
        builder: (context, _) {
          final local = call.localVideo, remote = call.remoteVideo;
          return CallVideoView(
            state: callViewState(
              context,
              call,
              text,
              contactName: contactName,
              contactAvatar: contactAvatar,
              isFullscreen: isFullscreen,
            ),
            text: text,
            layout: call.layout,
            remoteVideo: remote == null ? null : _video(remote),
            // 前置的像照镜子，对方收到的不是镜像
            localVideo: local == null
                ? null
                : _video(local,
                    mirror: call.video.cameraFacing == CallCameraFacing.front),
            voiceWave: call.state == CallState.connected
                ? CallVoiceWave(
                    readLevel: call.readAudioLevel, color: Colors.white70)
                : null,
            actions: CallViewActions(
              onHangup: call.hangup,
              onToggleMute: call.toggleMute,
              onToggleSpeaker: showsSpeaker ? call.toggleSpeaker : null,
              onToggleCamera: () => toggleCamera(context, call, text),
              onFlipCamera: showsFlip ? call.flipCamera : null,
              onDevices: onDevices,
              onToggleFullscreen: onToggleFullscreen,
              onCollapse: onCollapse,
              onBack: onBack,
              onAccept: call.accept,
              onReject: call.reject,
            ),
          );
        },
      );
}
