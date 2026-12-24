// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../../services/call_service.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../widgets/sonar/skin_avatar.dart';
import 'call_session_view.dart';
import 'call_video_view.dart';
import 'phone_call.dart';

/// 收起后的通话小窗，浮在所有页面上面。可以拖，松手靠边；点一下回到整页。
///
/// 只有小窗自己接收点击，其余地方照常操作下面的页面。
class CallMiniWindow extends ConsumerStatefulWidget {
  final PhoneCall call;
  const CallMiniWindow({super.key, required this.call});

  static const videoSize = Size(108, 152);
  static const voiceSize = Size(92, 104);

  @override
  ConsumerState<CallMiniWindow> createState() => _CallMiniWindowState();
}

class _CallMiniWindowState extends ConsumerState<CallMiniWindow> {
  bool _left = false;

  /// 离上边的距离。null 时在标题栏下面。
  double? _top;
  Offset? _dragging;

  @override
  Widget build(BuildContext context) {
    final call = widget.call;
    final text = AppText(ref.watch(appLanguageProvider));
    return LayoutBuilder(
      builder: (context, box) => ListenableBuilder(
        listenable: call.controller,
        builder: (context, _) {
          final state = callViewState(context, call.controller, text,
              contactName: call.contactName,
              contactAvatar: call.contactAvatar);
          final size = state.isVideoCall
              ? CallMiniWindow.videoSize
              : CallMiniWindow.voiceSize;
          final range =
              _range(box.biggest, size, MediaQuery.of(context));
          final rest = Offset(_left ? range.left : range.right,
              (_top ?? range.top + 56).clamp(range.top, range.bottom));
          return Stack(children: [
            AnimatedPositioned.fromRect(
              duration: _dragging != null
                  ? Duration.zero
                  : const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              rect: (_dragging ?? rest) & size,
              child: Semantics(
                key: const ValueKey('call_mini_window'),
                button: true,
                label: '${text.t('call_expand')} '
                    '${state.contactName} ${state.statusText}',
                excludeSemantics: true,
                onTap: call.expand,
                child: GestureDetector(
                  onTap: call.expand,
                  onPanStart: (_) => setState(() => _dragging = rest),
                  onPanUpdate: (d) {
                    final p = (_dragging ?? rest) + d.delta;
                    setState(() => _dragging = Offset(
                          p.dx.clamp(range.left, range.right),
                          p.dy.clamp(range.top, range.bottom),
                        ));
                  },
                  onPanCancel: () => setState(() => _dragging = null),
                  onPanEnd: (d) {
                    // 甩出去的算上惯性
                    final p = (_dragging ?? rest) +
                        d.velocity.pixelsPerSecond * 0.15;
                    setState(() {
                      _left = p.dx < range.center.dx;
                      _top = p.dy.clamp(range.top, range.bottom);
                      _dragging = null;
                    });
                  },
                  child: _Card(state: state, remote: call.controller.remoteVideo),
                ),
              ),
            ),
          ]);
        },
      ),
    );
  }

  /// 左上角能到的范围，让开刘海和键盘。
  static Rect _range(Size screen, Size size, MediaQueryData media) {
    final left = media.padding.left + 8, top = media.padding.top + 8;
    final bottom = media.viewInsets.bottom > media.padding.bottom
        ? media.viewInsets.bottom
        : media.padding.bottom;
    return Rect.fromLTRB(
      left,
      top,
      (screen.width - media.padding.right - 8 - size.width)
          .clamp(left, double.infinity),
      (screen.height - bottom - 8 - size.height).clamp(top, double.infinity),
    );
  }
}

class _Card extends StatelessWidget {
  final CallViewState state;
  final RTCVideoRenderer? remote;
  const _Card({required this.state, required this.remote});

  @override
  Widget build(BuildContext context) {
    final s = state;
    final renderer = remote;
    // 对方关掉摄像头时立刻换回头像，不留最后一帧
    final live =
        s.callState == CallState.connected && s.remoteCameraOn && renderer != null;
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.2,
      child: DecoratedBox(
        decoration: const BoxDecoration(
          borderRadius: BorderRadius.all(Radius.circular(14)),
          boxShadow: [
            BoxShadow(
                color: Color(0x66000000), blurRadius: 16, offset: Offset(0, 4)),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(14),
          child: Material(
            color: const Color(0xFF10141C),
            child: Ink(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: callBackground(s),
                ),
              ),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (live)
                    RTCVideoView(renderer,
                        objectFit: RTCVideoViewObjectFit
                            .RTCVideoViewObjectFitCover)
                  else
                    Align(
                      alignment: const Alignment(0, -0.35),
                      child: SkinAvatar(
                        seed: s.avatarSeed ?? '${s.contactId}-${s.contactName}',
                        label: s.contactName.isEmpty
                            ? '?'
                            : s.contactName.characters.first.toUpperCase(),
                        size: 48,
                        avatarUrl: s.contactAvatar,
                      ),
                    ),
                  if (s.reconnecting)
                    const ColoredBox(
                      color: Color(0xA6000000),
                      child: Center(
                        child: SizedBox.square(
                          dimension: 22,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.white70),
                        ),
                      ),
                    ),
                  Align(
                    alignment: Alignment.bottomCenter,
                    child: Container(
                      width: double.infinity,
                      color: live ? const Color(0x73000000) : null,
                      padding: const EdgeInsets.fromLTRB(6, 4, 6, 6),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          if (s.isMuted) ...[
                            const Icon(Icons.mic_off_rounded,
                                size: 14, color: Colors.white),
                            const SizedBox(width: 4),
                          ],
                          Flexible(
                            child: Text(
                              s.statusText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                fontFeatures: [FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
