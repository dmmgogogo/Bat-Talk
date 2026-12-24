// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/photo_outbox_provider.dart';
import '../../../services/photo_capture.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/tg/tg_sheet.dart';
import '../../widgets/tg/tg_widgets.dart';
import 'photo_flow.dart';
import 'photo_recipients_screen.dart';

typedef PhotoPreviewResult = ({
  CapturedPhoto photo,
  String caption,
  List<PhotoRecipient> recipients,
});

/// 拍完的预览：重拍、加一句说明、选人发送。没有发送就离开时删掉照片。
class PhotoPreviewScreen extends ConsumerStatefulWidget {
  const PhotoPreviewScreen({super.key, required this.photo});

  final CapturedPhoto photo;

  @override
  ConsumerState<PhotoPreviewScreen> createState() => _PhotoPreviewScreenState();
}

class _PhotoPreviewScreenState extends ConsumerState<PhotoPreviewScreen> {
  static const _maxCaption = 1000;

  final _caption = TextEditingController();
  late CapturedPhoto _photo = widget.photo;
  bool _handedOver = false;
  bool _busy = false;

  @override
  void dispose() {
    _caption.dispose();
    if (!_handedOver) _discard(_photo);
    super.dispose();
  }

  void _discard(CapturedPhoto photo) {
    // 解码后的画面也不留在内存里
    unawaited(FileImage(File(photo.path)).evict());
    unawaited(photo.delete());
  }

  Future<void> _retake(AppText text) async {
    if (_busy) return;
    _busy = true;
    try {
      final photo = await takePhoto(context, text);
      if (photo == null) return; // 取消了就还用原来那张
      if (!mounted) return photo.delete();
      final old = _photo;
      setState(() => _photo = photo);
      _discard(old);
    } finally {
      _busy = false;
    }
  }

  Future<void> _send() async {
    if (_busy) return;
    _busy = true;
    try {
      FocusScope.of(context).unfocus();
      final recipients = await showTgSheet<List<PhotoRecipient>>(
          context, (_) => const PhotoRecipientsScreen());
      if (recipients == null || recipients.isEmpty || !mounted) return;
      _handedOver = true;
      Navigator.pop<PhotoPreviewResult>(context, (
        photo: _photo,
        caption: _caption.text.trim(),
        recipients: recipients,
      ));
    } finally {
      _busy = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));
    const style = TextStyle(
        fontSize: Tg.fieldTextSize,
        height: 1.25,
        letterSpacing: 0,
        color: Colors.white);
    return Scaffold(
      backgroundColor: Colors.black,
      body: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: SafeArea(
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  Tg.side, Tg.headerTop, Tg.side, Tg.headerBottom),
              child: Row(children: [
                TgButton(
                  icon: Icons.close_rounded,
                  iconSize: 29,
                  tooltip: text.t('close'),
                  onPressed: () => Navigator.maybePop(context),
                ),
                const SizedBox(width: Tg.side),
                Expanded(
                  child: Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: TgButton(
                        label: text.t('photo_retake'),
                        onPressed: () => _retake(text),
                      ),
                    ),
                  ),
                ),
              ]),
            ),
            Expanded(
              child: GestureDetector(
                onTap: () => FocusScope.of(context).unfocus(),
                child: SizedBox.expand(
                  child: Image.file(
                    File(_photo.path),
                    key: ValueKey(_photo.path),
                    fit: BoxFit.contain,
                    semanticLabel: text.t('preview_image'),
                    errorBuilder: (_, __, ___) => const Center(
                      child: Icon(Icons.broken_image_outlined,
                          size: 48, color: Colors.white54),
                    ),
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(Tg.side, 10, Tg.side, 10),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _caption,
                      minLines: 1,
                      maxLines: 4,
                      maxLength: _maxCaption,
                      style: style,
                      cursorColor: Colors.white,
                      keyboardAppearance: Brightness.dark,
                      decoration: InputDecoration(
                        hintText: text.t('photo_caption_hint'),
                        hintStyle: style.copyWith(color: Colors.white60),
                        counterText: '',
                        isDense: true,
                        filled: true,
                        fillColor: const Color(0xFF2C2C2E),
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 11),
                        border: _border,
                        enabledBorder: _border,
                        focusedBorder: _border,
                      ),
                    ),
                  ),
                  const SizedBox(width: Tg.headerButtonGap),
                  TgButton(
                    icon: Icons.arrow_upward_rounded,
                    filled: true,
                    tooltip: text.t('photo_send'),
                    onPressed: _send,
                  ),
                ],
              ),
            ),
          ]),
        ),
      ),
    );
  }

  static final _border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(Tg.field / 2),
      borderSide: BorderSide.none);
}
