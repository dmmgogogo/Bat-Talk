import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/painting.dart' show PaintingBinding;
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';
import 'package:path_provider/path_provider.dart';

import '../config/app_config.dart';
import '../ui/screens/chat/widgets/encrypted_image.dart';
import '../utils/debug_log_buffer.dart';
import 'chat_local_state.dart';
import 'message_cache_service.dart';
import 'sync/sync_state_store.dart';

/// 退出登录、设备被移除、token 失效时，删掉一个账号留在本机的可读内容。
///
/// 删：消息缓存和它的同步游标、置顶消息、解密后的图片、语音、附件。
/// 不删：身份密钥和群密钥、消息去重账本（规格要求永久保存）、「仅为我删除」和
/// 清除历史的记录（删了的话，删过的消息重新登录后又会出现）。
///
/// 图片、语音、附件缓存不分账号，会全部删掉；其他账号再看时重新下载。
class LocalContentCleaner {
  LocalContentCleaner._();

  static const String _pendingKey = 'content_wipe_pending';
  static final Logger _logger = createLogger();

  static int _epoch = 0;
  static Future<void> _running = Future.value();

  /// 每次清理加一。下载前后不一致，说明途中已退出，解密结果不能再写到磁盘。
  static int get epoch => _epoch;

  /// 进行中的清理结束后完成。新登录要等它，免得刚写的缓存被删。
  static Future<void> get idle => _running;

  /// [account] 是账号前缀，见 [MessageCacheService.accountPrefix]。不抛异常。
  /// 没删干净的记下来，下次启动由 [resume] 再删。
  static Future<void> wipe(String account) {
    _epoch++;
    MessageCacheService.revoke(account);
    return _running = _running.then((_) => _wipe(account));
  }

  /// 启动时、使用缓存之前调用：补做上次没完成的清理。
  static Future<void> resume() async {
    for (final account in _pending) {
      await wipe(account);
    }
  }

  static List<String> get _pending {
    try {
      final v = Hive.box(AppConfig.settingsBox).get(_pendingKey);
      return v is List ? v.whereType<String>().toList() : const [];
    } catch (_) {
      return const [];
    }
  }

  static Future<void> _wipe(String account) async {
    var failed = false;
    Future<void> step(String what, Future<void> Function() action) async {
      try {
        await action();
      } catch (e) {
        failed = true;
        _logger.w('清理$what失败: $e');
      }
    }

    Future<void> savePending(List<String> accounts) =>
        Hive.box(AppConfig.settingsBox).put(_pendingKey, accounts);

    await step('标记', () => savePending({..._pending, account}.toList()));
    // 先删游标：只删了缓存的话，重新登录后从旧游标往后拉，之前的历史就没了
    await step('同步游标', () async {
      final state = await HiveSyncState.open((prefix: account, userId: 0));
      await state.reset(state.initializedKeys.toList());
    });
    await step('消息缓存', () => MessageCacheService.deleteAll(account));
    await step('置顶消息', () => ChatLocalState(account: account).clearPinned());
    // 旧版的缓存，现在已经不用
    await step('旧缓存', () async {
      await Hive.deleteBoxFromDisk(AppConfig.messagesBox);
      await Hive.deleteBoxFromDisk(AppConfig.conversationsBox);
    });
    EncryptedImage.clearMemory();
    try {
      PaintingBinding.instance.imageCache.clear();
    } catch (_) {
      // 界面还没有初始化，没有图片可清
    }
    if (!kIsWeb) await step('附件缓存', _deleteFiles);
    if (!failed) {
      await step('标记',
          () => savePending([..._pending.where((a) => a != account)]));
    }
  }

  /// 临时目录里的解密内容：图片、收到的语音、本机录音、打开过的附件和它们的分享副本。
  static final RegExp _contentFile = RegExp(r'^(dec_voice_|voice_\d+\.)');
  static const _contentDirs = {'encrypted_images', 'attachments', 'share_plus'};

  static Future<void> _deleteFiles() async {
    Object? error;
    Future<void> delete(FileSystemEntity entity) async {
      try {
        await entity.delete(recursive: true);
      } on PathNotFoundException {
        // 已经没有了
      } catch (e) {
        error = e;
      }
    }

    await for (final entity
        in (await getTemporaryDirectory()).list(followLinks: false)) {
      final name = entity.path.split(Platform.pathSeparator).last;
      if (entity is File && _contentFile.hasMatch(name)) {
        await delete(entity);
      } else if (entity is Directory && _contentDirs.contains(name)) {
        // 目录本身留着，图片缓存记住了它的路径
        await for (final child in entity.list(followLinks: false)) {
          await delete(child);
        }
      }
    }
    if (error != null) throw error!;
  }
}
