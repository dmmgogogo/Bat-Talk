import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';

import '../../platform/desktop_caps.dart';
import '../../services/desktop_bridge.dart';
import '../../services/local_content_cleaner.dart';
import '../../utils/attachment_name.dart';
import '../../utils/debug_log_buffer.dart';
import '../i18n/app_language_provider.dart';
import '../i18n/app_text.dart';
import '../theme/tg_mac_metrics.dart';
import '../widgets/centered_scroll.dart';

/// 发送确认过的文件。返回的 Future 要等全部发完（或失败）才完成：完成后副本就删了。
typedef SendLocalFiles = Future<void> Function(List<String> paths);

/// 按图片消息发送的文件，其余按文件消息发。HEIC 发送时转成 PNG。
bool isImageFileName(String name) =>
    const {'jpg', 'jpeg', 'png', 'gif', 'webp'}
        .contains(name.split('.').last.toLowerCase()) ||
    _isHeic(name);

bool _isHeic(String name) =>
    const {'heic', 'heif'}.contains(name.split('.').last.toLowerCase());

/// 聊天页的文件拖放区（方案 1.7），包在 _buildChatBody 外面。
///
/// 手机直接返回 [child]。桌面用 desktop_drop 的 DropTarget，拖入时盖一层提示，
/// 松开后走 [confirmAndSendFiles]。页面被别的页面或弹窗盖住时不接受。
class ChatDropRegion extends StatelessWidget {
  const ChatDropRegion({
    super.key,
    required this.child,
    required this.recipient,
    required this.onFiles,
    this.enabled = true,
  });

  final Widget child;

  /// 发给谁（联系人名或群名），写在确认框标题里。
  final String recipient;

  /// 用户确认要发送的文件，都是应用临时目录里的副本，不含发不了的。
  /// 传页面的 sendLocalFiles。
  final SendLocalFiles onFiles;

  /// 当前不能发消息（如已不在群里）时传 false，不接受拖放。
  final bool enabled;

  @override
  Widget build(BuildContext context) => DesktopLayout.enabled
      ? _DropArea(
          recipient: recipient,
          onFiles: onFiles,
          enabled: enabled,
          child: child)
      : child;
}

class _DropArea extends ConsumerStatefulWidget {
  const _DropArea(
      {required this.child,
      required this.recipient,
      required this.onFiles,
      required this.enabled});

  final Widget child;
  final String recipient;
  final SendLocalFiles onFiles;
  final bool enabled;

  @override
  ConsumerState<_DropArea> createState() => _DropAreaState();
}

class _DropAreaState extends ConsumerState<_DropArea> {
  bool _hovering = false;

  /// 插件只按坐标判断，被盖住了也会收到：右栏的下级页、根导航上的弹窗都要看。
  bool get _onTop {
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    final outer = Navigator.maybeOf(context)?.context;
    return outer == null || (ModalRoute.of(outer)?.isCurrent ?? true);
  }

  void _setHovering(bool value) {
    if (mounted && _hovering != value) setState(() => _hovering = value);
  }

  Future<void> _onDrop(List<DropItem> items) async {
    final opened = <Uint8List>[];
    try {
      if (!_onTop) return;
      // 沙盒里读拖进来的文件要先取得访问权
      for (final item in items) {
        final bookmark = item.extraAppleBookmark;
        if (bookmark == null) continue;
        try {
          if (await DesktopDrop.instance
              .startAccessingSecurityScopedResource(bookmark: bookmark)) {
            opened.add(bookmark);
          }
        } catch (e) {
          DebugLogBuffer.instance.add('[ChatDropRegion] 取得访问权失败: $e');
        }
      }
      if (!mounted) return;
      await confirmAndSendFiles(context,
          paths: [for (final item in items) item.path],
          recipient: widget.recipient,
          onFiles: widget.onFiles);
    } finally {
      for (final bookmark in opened) {
        DesktopDrop.instance
            .stopAccessingSecurityScopedResource(bookmark: bookmark)
            .ignore();
      }
      // 从浏览器、邮件拖来的，系统先存了一份在本应用的临时目录
      for (final item in items) {
        if (item.fromPromise) await _deleteQuietly(File(item.path));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));
    return DropTarget(
      enable: widget.enabled,
      onDragEntered: (_) => _setHovering(_onTop),
      onDragExited: (_) => _setHovering(false),
      onDragDone: (details) => _onDrop(details.files),
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          widget.child,
          if (_hovering)
            Positioned.fill(
              child: IgnorePointer(
                child: ColoredBox(
                  color: theme.colorScheme.surface.withValues(alpha: 0.72),
                  child: Container(
                    margin: const EdgeInsets.all(16),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: theme.colorScheme.primary.withValues(alpha: 0.08),
                      border: Border.all(
                          color: theme.colorScheme.primary, width: 1.5),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.file_upload_outlined,
                            size: 30, color: theme.colorScheme.primary),
                        const SizedBox(height: 10),
                        Text(
                          text.t('desktop_drop_hint'),
                          style: TextStyle(
                            fontSize: TgMac.titleSize,
                            fontWeight: FontWeight.w600,
                            color: theme.colorScheme.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 剪贴板里有文件或图片时弹确认框并发送，返回 true；都没有返回 false，按文字粘贴。
/// 发完才返回，[onRead] 在读完剪贴板时调用。
Future<bool> pasteClipboardFiles(BuildContext context, SendLocalFiles onFiles,
    {required String recipient, VoidCallback? onRead}) async {
  final clipboard = await DesktopBridge.readClipboard();
  onRead?.call();
  if (clipboard.isEmpty) return false;
  if (!context.mounted) return true;
  if (clipboard.files.isNotEmpty) {
    await confirmAndSendFiles(context,
        paths: clipboard.files, recipient: recipient, onFiles: onFiles);
    return true;
  }
  final messenger = ScaffoldMessenger.maybeOf(context);
  final text = _textOf(context);
  Directory? dir;
  try {
    dir = await _outgoingDirectory();
    final stamp = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());
    final file = File('${dir.path}/image_$stamp.png');
    await file.writeAsBytes(clipboard.imagePng!);
    if (context.mounted) {
      await confirmAndSendFiles(context,
          paths: [file.path], recipient: recipient, onFiles: onFiles);
    }
  } on FileSystemException catch (e) {
    DebugLogBuffer.instance.add('[ChatDropRegion] 保存剪贴板图片失败: $e');
    _notify(messenger, text.t('send_image_failed'));
  } finally {
    if (dir != null) await _deleteQuietly(dir);
  }
  return true;
}

bool _confirming = false;

/// 列出 [paths] 让用户确认，确认后把能发的复制到临时目录交给 [onFiles]，发完删掉副本。
/// 过大、类型不支持的和文件夹标红，不发。标题写明发给 [recipient]。
///
/// [context] 所在的聊天页在确认之前被换掉（如点了别的会话的通知）时，关掉确认框、不发送。
Future<void> confirmAndSendFiles(BuildContext context,
    {required List<String> paths,
    required String recipient,
    required SendLocalFiles onFiles}) async {
  if (_confirming || paths.isEmpty) return;
  final page = ModalRoute.of(context);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final text = _textOf(context);
  final List<_LocalFile> files;
  final bool? confirmed;
  _confirming = true;
  try {
    files = [for (final path in paths) await _LocalFile.inspect(path)];
    if (!context.mounted) return;
    Route<dynamic>? dialog;
    // 确认框在根导航上，右栏换页时不会跟着关
    page?.popped.then((_) {
      if (dialog?.isActive ?? false) dialog!.navigator!.removeRoute(dialog!);
    });
    confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        dialog = ModalRoute.of(dialogContext);
        return _SendFilesDialog(files: files, recipient: recipient, text: text);
      },
    );
  } finally {
    _confirming = false;
  }
  if (confirmed != true || !context.mounted) return;

  final epoch = LocalContentCleaner.epoch;
  Directory? dir;
  try {
    dir = await _outgoingDirectory();
    final copies = <String>[];
    for (final (i, file) in files.where((f) => f.canSend).indexed) {
      // 各放一个子目录：不同文件夹里的文件可能重名，名字要原样发给对方
      final copy = '${dir.path}/$i/${file.name}';
      await Directory('${dir.path}/$i').create();
      await File(file.path).copy(copy);
      copies.add(copy);
    }
    if (epoch != LocalContentCleaner.epoch) return; // 途中已退出登录
    await onFiles(copies);
  } on FileSystemException catch (e) {
    DebugLogBuffer.instance.add('[ChatDropRegion] 复制文件失败: $e');
    _notify(messenger, text.t('send_file_failed'));
  } finally {
    if (dir != null) await _deleteQuietly(dir);
  }
}

AppText _textOf(BuildContext context) =>
    AppText(ProviderScope.containerOf(context, listen: false)
        .read(appLanguageProvider));

void _notify(ScaffoldMessengerState? messenger, String message) {
  if (messenger == null || !messenger.mounted) return;
  messenger.showSnackBar(SnackBar(content: Text(message)));
}

/// 每次一个新目录，放在 LocalContentCleaner 退出登录时会清掉的 attachments 下面。
Future<Directory> _outgoingDirectory() async {
  final base =
      Directory('${(await getTemporaryDirectory()).path}/attachments');
  await base.create(recursive: true);
  return base.createTemp('outgoing_');
}

Future<void> _deleteQuietly(FileSystemEntity entity) async {
  try {
    await entity.delete(recursive: true);
  } on FileSystemException catch (e) {
    DebugLogBuffer.instance.add('[ChatDropRegion] 删除临时文件失败: $e');
  }
}

class _LocalFile {
  const _LocalFile(this.path, this.size, this.rejectKey);

  final String path;
  final int size;

  /// 不能发的原因（文案 key），能发为 null。
  final String? rejectKey;

  bool get canSend => rejectKey == null;
  String get name => path.split('/').last;
  bool get isImage => isImageFileName(name);

  static Future<_LocalFile> inspect(String path) async {
    try {
      final stat = await FileStat.stat(path);
      final reason = switch (stat.type) {
        FileSystemEntityType.file =>
          // 转成 PNG 才发，按转之后的后缀判断
          attachmentRejectReason(
              _isHeic(path) ? '.png' : path.split('/').last, stat.size),
        FileSystemEntityType.notFound => 'send_file_failed',
        _ => 'attachment_type_unsupported', // 文件夹
      };
      return _LocalFile(
          path,
          stat.type == FileSystemEntityType.file ? stat.size : 0,
          reason == 'attachment_file_too_large'
              ? 'desktop_send_too_large'
              : reason);
    } on FileSystemException {
      return _LocalFile(path, 0, 'send_file_failed');
    }
  }
}

String _formatSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// 发送前的确认框：文件名、大小、合计；发不了的标红。回车发送，Esc 取消。
class _SendFilesDialog extends StatelessWidget {
  const _SendFilesDialog(
      {required this.files, required this.recipient, required this.text});

  final List<_LocalFile> files;
  final String recipient;
  final AppText text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sendable = files.where((f) => f.canSend).toList();
    final total = sendable.fold(0, (sum, f) => sum + f.size);
    final single = files.length == 1 && sendable.length == 1;
    return AlertDialog(
      title: Text(
        text
            .t(files.every((f) => f.isImage)
                ? 'desktop_send_images_title'
                : 'desktop_send_files_title')
            .replaceAll('{name}', recipient),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      contentPadding: dialogContentPadding,
      content: SizedBox(
        width: 384,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (single && files.single.isImage)
              Padding(
                padding: const EdgeInsets.only(right: 24, bottom: 12),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 220),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Image.file(
                        File(files.single.path),
                        cacheWidth: 720,
                        fit: BoxFit.contain,
                        errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                      ),
                    ),
                  ),
                ),
              ),
            Flexible(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 260),
                child: ListView.builder(
                  padding: dialogScrollPadding,
                  shrinkWrap: true,
                  itemCount: files.length,
                  itemBuilder: (context, i) => _buildFile(files[i], cs),
                ),
              ),
            ),
            if (sendable.isNotEmpty && !single) ...[
              const SizedBox(height: 10),
              Text(
                text
                    .t('desktop_send_total')
                    .replaceAll('{count}', '${sendable.length}')
                    .replaceAll('{size}', _formatSize(total)),
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          autofocus: sendable.isEmpty,
          onPressed: () => Navigator.pop(context, false),
          child: Text(text.t('cancel')),
        ),
        FilledButton(
          autofocus: sendable.isNotEmpty,
          onPressed:
              sendable.isEmpty ? null : () => Navigator.pop(context, true),
          child: Text(text.t('desktop_send_confirm')),
        ),
      ],
    );
  }

  Widget _buildFile(_LocalFile file, ColorScheme cs) {
    final reject = file.rejectKey;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Icon(
            file.isImage
                ? Icons.image_outlined
                : Icons.insert_drive_file_outlined,
            size: 22,
            color: reject == null ? cs.onSurfaceVariant : cs.error,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  displayFileName(file.name,
                      fallback: text.t('unknown_file')),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 14,
                      color: reject == null ? cs.onSurface : cs.error),
                ),
                if (reject != null)
                  Text(text.t(reject),
                      style: TextStyle(fontSize: 12, color: cs.error)),
              ],
            ),
          ),
          if (file.size > 0) ...[
            const SizedBox(width: 10),
            Text(
              _formatSize(file.size),
              style: TextStyle(
                  fontSize: 12,
                  color: reject == null ? cs.onSurfaceVariant : cs.error),
            ),
          ],
        ],
      ),
    );
  }
}
