// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../../../platform/desktop_caps.dart';
import '../../../../services/audio_service.dart';
import '../../../i18n/app_language_provider.dart';
import '../../../i18n/app_text.dart';
import '../../../../utils/dialogs.dart';
import '../../call/phone_call.dart';
import 'chat_composer.dart';

/// 语音录制按钮（点击开始录音）
///
/// 点击 → 通知父组件进入录音模式
class VoiceRecorderButton extends StatelessWidget {
  final VoidCallback onTap;

  const VoiceRecorderButton({super.key, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return ComposerCircleButton(
        icon: Icons.mic_none_rounded,
        iconSize: 30,
        onPressed: () {
          if (!refuseVoiceInCall(context)) onTap();
        });
  }
}

/// 录音中的控制面板（替换整个输入栏）
///
/// 显示: [取消] ---- 🎙 00:11 ---- [发送]
class VoiceRecordingPanel extends StatefulWidget {
  final void Function(VoiceRecordResult result) onSend;
  final VoidCallback onCancel;

  const VoiceRecordingPanel({
    super.key,
    required this.onSend,
    required this.onCancel,
  });

  @override
  State<VoiceRecordingPanel> createState() => _VoiceRecordingPanelState();
}

class _VoiceRecordingPanelState extends State<VoiceRecordingPanel>
    with SingleTickerProviderStateMixin {
  final AudioService _audioService = AudioService();
  int _duration = 0;
  StreamSubscription<int>? _durationSub;
  StreamSubscription<void>? _interruptedSub;
  late AnimationController _pulseController;
  bool _started = false;

  /// 桌面用：录音时 Esc 取消、回车发送
  final FocusNode _keysFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 800),
    )..repeat(reverse: true);
    _startRecording();
    if (DesktopLayout.enabled) {
      // 换下来的输入框这一帧之后才放开焦点
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _keysFocus.requestFocus();
      });
    }
  }

  @override
  void dispose() {
    _durationSub?.cancel();
    _interruptedSub?.cancel();
    _pulseController.dispose();
    _keysFocus.dispose();
    // 如果组件销毁时还在录音，取消录音
    if (_started && _audioService.isRecording) {
      _audioService.cancelRecording();
    }
    super.dispose();
  }

  Future<void> _startRecording() async {
    final ok = await _audioService.startRecording();
    if (!mounted) {
      // 等系统授权时已经取消或离开了，不能在后台一直录
      if (ok) await _audioService.cancelRecording();
      return;
    }
    if (!ok) {
      if (mounted) {
        showToastOn(
            ScaffoldMessenger.of(context),
            AppText(AppLanguageNotifier.currentLanguage())
                .t('voice_mic_denied'),
            kind: ToastKind.error);
        widget.onCancel();
      }
      return;
    }

    _started = true;
    // 接了电话，录音已经丢弃
    _interruptedSub = _audioService.interruptedStream.listen((_) {
      _durationSub?.cancel();
      _started = false;
      if (mounted) widget.onCancel();
    });
    _durationSub = _audioService.recordDurationStream.listen((d) {
      if (mounted) setState(() => _duration = d);
      // 最长 60 秒自动发送
      if (d >= 60) _send();
    });
  }

  Future<void> _send() async {
    _durationSub?.cancel();
    final result = await _audioService.stopRecording();
    if (result != null) {
      widget.onSend(result);
    } else {
      widget.onCancel();
    }
  }

  Future<void> _cancel() async {
    _durationSub?.cancel();
    await _audioService.cancelRecording();
    _started = false;
    widget.onCancel();
  }

  String _formatDuration(int seconds) {
    final min = seconds ~/ 60;
    final sec = seconds % 60;
    return '${min.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    final panel = Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.92),
        border: Border(
          top: BorderSide(
            color: theme.colorScheme.secondary.withValues(alpha: 0.15),
          ),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.35),
            offset: const Offset(0, -2),
            blurRadius: 18,
          ),
        ],
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            // 取消按钮
            ChatComposerStyle.clickable(GestureDetector(
              onTap: _cancel,
              child: Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: theme.colorScheme.error.withValues(alpha: 0.12),
                ),
                child: Icon(
                  Icons.delete_outline,
                  color: theme.colorScheme.error,
                  size: 22,
                ),
              ),
            )),

            // 中间录音状态
            Expanded(
              child: AnimatedBuilder(
                animation: _pulseController,
                builder: (context, _) {
                  return Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      // 脉冲红点
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: theme.colorScheme.error.withValues(
                            alpha: 0.5 + _pulseController.value * 0.5,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      // 计时器
                      Text(
                        _formatDuration(_duration),
                        style: TextStyle(
                          color: theme.colorScheme.onSurface,
                          fontSize: DesktopLayout.enabled ? 14 : 18,
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),

            // 发送按钮
            ChatComposerStyle.clickable(GestureDetector(
              onTap: _duration >= 1 ? _send : null,
              child: Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: _duration >= 1
                      ? LinearGradient(
                          colors: [
                            theme.colorScheme.secondary,
                            theme.colorScheme.primary,
                          ],
                        )
                      : null,
                  color: _duration < 1
                      ? theme.colorScheme.surfaceContainerHighest
                      : null,
                ),
                child: Icon(
                  Icons.send_rounded,
                  color: _duration >= 1
                      ? theme.colorScheme.onSecondary
                      : theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
                  size: 22,
                ),
              ),
            )),
          ],
        ),
      ),
    );
    if (!DesktopLayout.enabled) return panel;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape, includeRepeats: false):
            _cancel,
        const SingleActivator(LogicalKeyboardKey.enter, includeRepeats: false):
            () {
          if (_duration >= 1) _send();
        },
      },
      child: Focus(focusNode: _keysFocus, child: panel),
    );
  }
}
