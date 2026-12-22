import 'dart:async';
import 'package:flutter/material.dart';
import '../../../../services/audio_service.dart';
import '../../../../config/app_config.dart';

/// 语音消息气泡组件
///
/// 支持加密和非加密两种模式：
/// - 有 [fileKey] 和 [fileIv] 时：下载加密文件 → 解密 → 播放
/// - 无加密信息时：直接播放 URL（向后兼容旧消息）
class VoiceMessageBubble extends StatefulWidget {
  final String audioUrl;
  final int duration; // 秒
  final bool isMine;
  final String? fileKey; // AES 密钥 (base64)，null 表示未加密
  final String? fileIv; // AES IV (base64)
  final String? fileName; // payload 里的原文件名，用来判断音频格式
  final BoxDecoration? decoration;
  final Color? foregroundColor;
  final Color? secondaryColor;
  final Widget? footer;

  const VoiceMessageBubble({
    super.key,
    required this.audioUrl,
    required this.duration,
    required this.isMine,
    this.fileKey,
    this.fileIv,
    this.fileName,
    this.decoration,
    this.foregroundColor,
    this.secondaryColor,
    this.footer,
  });

  @override
  State<VoiceMessageBubble> createState() => _VoiceMessageBubbleState();
}

class _VoiceMessageBubbleState extends State<VoiceMessageBubble>
    with SingleTickerProviderStateMixin {
  final AudioService _audioService = AudioService();
  bool _isPlaying = false;
  StreamSubscription<AudioPlayState>? _playSub;
  late AnimationController _waveController;

  @override
  void initState() {
    super.initState();
    _waveController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 800),
    );

    _playSub = _audioService.playStateStream.listen((state) {
      if (!mounted) return;
      final resolvedUrl = AppConfig.resolveFileUrl(widget.audioUrl);
      if (state.url == resolvedUrl) {
        setState(() => _isPlaying = state.isPlaying);
        if (state.isPlaying) {
          _waveController.repeat();
        } else {
          _waveController.stop();
          _waveController.reset();
        }
      }
    });
  }

  @override
  void dispose() {
    _playSub?.cancel();
    _waveController.dispose();
    super.dispose();
  }

  void _togglePlay() {
    final resolvedUrl = AppConfig.resolveFileUrl(widget.audioUrl);
    if (widget.fileKey != null && widget.fileIv != null) {
      // E2EE 加密文件：下载 → 解密 → 播放
      _audioService.playEncryptedVoice(
        resolvedUrl,
        widget.fileKey!,
        widget.fileIv!,
        resolvedUrl, // 用 resolvedUrl 作为播放状态 key
        name: widget.fileName,
      );
    } else {
      // 兼容旧消息：直接 URL 播放
      _audioService.playVoice(resolvedUrl);
    }
  }

  String _formatDuration(int seconds) {
    if (seconds < 60) return '$seconds"';
    final min = seconds ~/ 60;
    final sec = seconds % 60;
    return '$min\'${sec.toString().padLeft(2, '0')}"';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    // 宽度根据时长动态调整 (最小 100, 最大 220)
    final width = (100.0 + widget.duration * 3).clamp(100.0, 220.0);

    return GestureDetector(
      onTap: _togglePlay,
      child: Container(
        width: width,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: widget.decoration ??
            BoxDecoration(
              gradient: widget.isMine
                  ? LinearGradient(
                      colors: [
                        theme.colorScheme.secondary,
                        theme.colorScheme.primary,
                      ],
                    )
                  : null,
              color: widget.isMine
                  ? null
                  : theme.colorScheme.surfaceContainerHighest
                      .withValues(alpha: 0.9),
              border: Border.all(
                color: widget.isMine
                    ? theme.colorScheme.secondary.withValues(alpha: 0.12)
                    : theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
              ),
              borderRadius: BorderRadius.only(
                topLeft: const Radius.circular(18),
                topRight: const Radius.circular(18),
                bottomLeft: widget.isMine
                    ? const Radius.circular(18)
                    : const Radius.circular(4),
                bottomRight: widget.isMine
                    ? const Radius.circular(4)
                    : const Radius.circular(18),
              ),
            ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!widget.isMine) ...[
                  _buildPlayButton(theme),
                  const SizedBox(width: 8),
                  Expanded(child: _buildWaveform(theme)),
                  const SizedBox(width: 8),
                  _buildDuration(theme),
                ] else ...[
                  _buildDuration(theme),
                  const SizedBox(width: 8),
                  Expanded(child: _buildWaveform(theme)),
                  const SizedBox(width: 8),
                  _buildPlayButton(theme),
                ],
              ],
            ),
            if (widget.footer != null) ...[
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.bottomRight,
                child: widget.footer!,
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPlayButton(ThemeData theme) {
    final color = widget.foregroundColor ??
        (widget.isMine
            ? theme.colorScheme.onSecondary
            : theme.colorScheme.primary);

    return Icon(
      _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
      color: color,
      size: 24,
    );
  }

  Widget _buildWaveform(ThemeData theme) {
    final color = widget.secondaryColor ??
        (widget.isMine
            ? theme.colorScheme.onSecondary.withValues(alpha: 0.7)
            : theme.colorScheme.primary.withValues(alpha: 0.5));

    return AnimatedBuilder(
      animation: _waveController,
      builder: (context, _) {
        return CustomPaint(
          size: const Size(double.infinity, 20),
          painter: _WaveformPainter(
            color: color,
            progress: _isPlaying ? _waveController.value : 0,
            isPlaying: _isPlaying,
          ),
        );
      },
    );
  }

  Widget _buildDuration(ThemeData theme) {
    final color = widget.secondaryColor ??
        (widget.isMine
            ? theme.colorScheme.onSecondary.withValues(alpha: 0.8)
            : theme.colorScheme.onSurfaceVariant);

    return Text(
      _formatDuration(widget.duration),
      style: TextStyle(
        color: color,
        fontSize: 12,
        fontWeight: FontWeight.w500,
      ),
    );
  }
}

/// 声波动画画笔
class _WaveformPainter extends CustomPainter {
  final Color color;
  final double progress;
  final bool isPlaying;

  _WaveformPainter({
    required this.color,
    required this.progress,
    required this.isPlaying,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round;

    const barCount = 12;
    final barWidth = size.width / (barCount * 2);
    final maxHeight = size.height * 0.85;

    // 预设的波形高度比例
    const heights = [
      0.3,
      0.5,
      0.8,
      0.6,
      1.0,
      0.4,
      0.7,
      0.9,
      0.5,
      0.3,
      0.6,
      0.4
    ];

    for (int i = 0; i < barCount; i++) {
      final x = i * barWidth * 2 + barWidth;
      var h = heights[i % heights.length] * maxHeight;

      if (isPlaying) {
        // 播放时添加动态效果
        final offset = (progress * 2 * 3.14159 + i * 0.5);
        final sin = ((offset % (2 * 3.14159)) / (2 * 3.14159) * 2 - 1).abs();
        h = h * (0.4 + sin * 0.6);
      } else {
        h = h * 0.5; // 未播放时较低
      }

      final y1 = (size.height - h) / 2;
      final y2 = y1 + h;

      canvas.drawLine(
        Offset(x, y1),
        Offset(x, y2),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _WaveformPainter oldDelegate) {
    return oldDelegate.progress != progress ||
        oldDelegate.isPlaying != isPlaying;
  }
}
