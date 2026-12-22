import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:emoji_picker_flutter/emoji_picker_flutter.dart'
    show EmojiPickerUtils;
import 'package:flutter/material.dart'
    show GlobalKey, PaintingBinding, ScaffoldMessenger;
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';
import 'package:path_provider/path_provider.dart';

import '../config/app_config.dart';
import '../main.dart' show navigatorKey;
import '../platform/desktop_caps.dart';
import '../ui/screens/chat/widgets/encrypted_image.dart';
import '../utils/debug_log_buffer.dart';
import 'chat_local_state.dart';
import 'desktop_notifier.dart';
import 'device_identity.dart';
import 'local_store.dart';
import 'message_cache_service.dart';
import 'sync/sync_state_store.dart';

/// 退出登录、设备被移除、token 失效时，删掉一个账号留在本机的可读内容。
///
/// 删：消息缓存和它的同步游标、置顶消息、解密后的图片、语音、附件。
/// 不删：身份密钥和群密钥、消息去重账本（规格要求永久保存）、「仅为我删除」和
/// 清除历史的记录（删了的话，删过的消息重新登录后又会出现）。
///
/// 图片、语音、附件缓存不分账号，会全部删掉；其他账号再看时重新下载。
///
/// 桌面主动登出、被其他设备移除时不用上面这种，用 [wipeEverything]：连密钥一起清。
class LocalContentCleaner {
  LocalContentCleaner._();

  static const String _pendingKey = 'content_wipe_pending';

  /// 桌面的全部清除还没做完。存在期间不能登录，见 [finishWipeEverything]。
  static const String _everythingKey = 'full_wipe_pending';
  static final Logger _logger = createLogger();

  static int _epoch = 0;
  static Future<void> _running = Future.value();

  /// 每次清理加一。下载前后不一致，说明途中已退出，解密结果不能再写到磁盘。
  static int get epoch => _epoch;

  @visibleForTesting
  static Future<void> get idle => _running;

  /// 清理最多等这么久，之后中止。
  @visibleForTesting
  static Duration waitLimit = const Duration(seconds: 5);

  /// 中止一次加一。每一步之前核对，不一致的清理不再往下做。
  static int _run = 0;

  static void _abort() {
    _logger.w('清理超时，中止');
    _run++;
    _running = Future.value(); // 卡住的不能挡住以后的清理
  }

  /// 登录 [account] 成功后、使用它的缓存之前调用：等进行中的清理结束，太久就中止它，
  /// 不与新会话重叠。上次没删干净的也不再补删，否则下次启动会删掉新的缓存。
  static Future<void> beginSession(String account) async {
    // 登录请求之前已经清完。还留着就不能继续：之后补删会删掉这次拿到的密钥
    if (_everythingPending) throw StateError('上次退出的清除还没有完成');
    await _running.timeout(waitLimit, onTimeout: _abort);
    await _unmark(account);
  }

  static Future<void> _unmark(String account) async {
    final pending = _pending;
    if (!pending.remove(account)) return;
    await _save(_pendingKey, pending);
  }

  static Future<void> _save(String key, List<String> value) async {
    try {
      await Hive.box(AppConfig.settingsBox).put(key, value);
    } catch (e) {
      _logger.w('保存清理记录失败: $e');
    }
  }

  /// [account] 是账号前缀，见 [MessageCacheService.accountPrefix]。不抛异常。
  /// 没删干净的记下来，下次启动由 [resume] 再删。
  static Future<void> wipe(String account) {
    _leave(account);
    // 现在就记下，前面的清理卡住时也能在下次启动补删
    unawaited(_save(_pendingKey, {..._pending, account}.toList()));
    final run = _run;
    return _running = _running.then((_) => _wipe(account, () => run != _run));
  }

  /// 退出时马上要做的：旧页面不能再写缓存，界面、通知里不留内容。
  static void _leave(String? account) {
    _epoch++;
    if (account != null) MessageCacheService.revoke(account);
    // 发送失败的提示里有原文，不能留到登录页上
    final context = navigatorKey.currentContext;
    if (context != null) {
      ScaffoldMessenger.maybeOf(context)?.clearMaterialBanners();
    }
    if (DesktopCaps.isDesktop) unawaited(DesktopNotifier.instance.reset());
  }

  // ============= 桌面的全部清除 =============

  static bool get _everythingPending =>
      DesktopCaps.isDesktop &&
      Hive.box(AppConfig.settingsBox).get(_everythingKey) == true;

  /// 正在进行的全部清除。同一时刻只有一次，后来的等它：排队再清一次会删掉期间的新登录。
  static Future<void>? _everything;

  /// 决定要全部清除时、清登录态之前调用：之后任何时候退出，下次启动都会补做。
  static Future<void> markWipeEverything() async {
    if (!DesktopCaps.isDesktop) return;
    try {
      final settings = Hive.box(AppConfig.settingsBox);
      await settings.put(_everythingKey, true);
      await settings.flush();
    } catch (e) {
      _logger.w('保存清理记录失败: $e');
    }
  }

  /// 桌面主动登出、被其他设备移除时调用，登录态已经清掉（方案 3.3）：删掉本机全部账号的
  /// 密钥和内容，只留设置。不抛异常；没删干净的由下次启动或下次登录之前补做。
  /// 手机不得调用。
  static Future<void> wipeEverything(String? account) async {
    _leave(account);
    try {
      await _startWipeEverything();
    } catch (e) {
      _logger.w('全部清除没有完成: $e');
    }
  }

  /// 发登录请求之前调用：等全部清除做完，没做完就再做一次，仍不成就抛异常。
  /// 不能登录之后再补：那时密钥可能是刚用手机授权拿回来的。
  static Future<void> finishWipeEverything() async {
    if (!DesktopCaps.isDesktop) return;
    if (_everything == null && !_everythingPending) return;
    await _startWipeEverything().timeout(waitLimit);
  }

  static Future<void> _startWipeEverything() => _everything ??=
      _wipeEverything().whenComplete(() => _everything = null);

  static Future<void> _wipeEverything() async {
    await markWipeEverything();
    // 按账号的清理会重新建出它要清的 box，先等它结束
    await _running.timeout(waitLimit, onTimeout: _abort);
    _clearImageMemory();
    try {
      await EmojiPickerUtils().clearRecentEmojis(key: GlobalKey());
    } catch (e) {
      _logger.w('清除最近使用的表情失败: $e');
    }
    await LocalStore.wipeAllExceptSettings();
    final settings = Hive.box(AppConfig.settingsBox);
    await settings.deleteAll([_everythingKey, _pendingKey]);
    await settings.flush();
  }

  static Future<void> _resumeDesktop() async {
    // 上次异常退出可能留下解密后的文件
    try {
      await deleteDecryptedFiles().timeout(waitLimit);
    } catch (e) {
      _logger.w('清理附件缓存失败: $e');
    }
    if (!_everythingPending) return;
    if (AuthSession.token.isNotEmpty) {
      // 清登录态之前就退出了，等于没有登出。登录着的账号的密钥不能在这里删
      await Hive.box(AppConfig.settingsBox).delete(_everythingKey);
      return;
    }
    try {
      await _startWipeEverything().timeout(waitLimit);
    } catch (e) {
      _logger.w('补做全部清除没有完成: $e');
    }
  }

  /// 启动时、使用缓存之前调用：补做上次没完成的清理。
  /// 跳过登录着的账号：标记是上次退出时留下的，现在的缓存是重新登录后的。
  static Future<void> resume() async {
    if (DesktopCaps.isDesktop) await _resumeDesktop();
    final userId = AuthSession.userId;
    if (userId != null) {
      await _unmark(MessageCacheService.accountPrefix(userId));
    }
    for (final account in _pending) {
      await wipe(account).timeout(waitLimit, onTimeout: _abort);
    }
  }

  static List<String> get _pending {
    try {
      final v = Hive.box(AppConfig.settingsBox).get(_pendingKey);
      return v is List ? v.whereType<String>().toList() : [];
    } catch (_) {
      return [];
    }
  }

  static Future<void> _wipe(String account, bool Function() stopped) async {
    var failed = false;
    Future<void> step(String what, Future<void> Function() action) async {
      if (stopped()) return;
      try {
        await action();
      } catch (e) {
        failed = true;
        _logger.w('清理$what失败: $e');
      }
    }

    // 先删游标：只删了缓存的话，重新登录后从旧游标往后拉，之前的历史就没了
    await step('同步游标', () async {
      final state = await HiveSyncState.open((prefix: account, userId: 0));
      await state.reset(state.initializedKeys.toList());
    });
    await step('消息缓存', () => MessageCacheService.deleteAll(account, stopped));
    await step('置顶消息', () => ChatLocalState(account: account).clearPinned());
    // 旧版的缓存，现在已经不用
    await step('旧缓存', () async {
      await Hive.deleteBoxFromDisk(AppConfig.messagesBox);
      await Hive.deleteBoxFromDisk(AppConfig.conversationsBox);
    });
    if (stopped()) return;
    _clearImageMemory();
    if (!kIsWeb) await step('附件缓存', () => _deleteFiles(stopped));
    if (!failed && !stopped()) await _unmark(account);
  }

  static void _clearImageMemory() {
    EncryptedImage.clearMemory();
    try {
      PaintingBinding.instance.imageCache.clear();
    } catch (_) {
      // 界面还没有初始化，没有图片可清
    }
  }

  /// 临时目录里的内容。本应用写的：图片、收到的语音、本机录音、打开过的附件。
  /// 插件写的（路径都对照过插件源码）：
  /// - share_plus：Android 上的分享副本
  /// - file_picker：Android 上选中文件的副本
  /// - image_picker：Android 的缩放图（scaled_）、拍照（UUID 加数字 .jpg）和
  ///   相册原图（UUID 目录）
  static const _uuid = r'[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}';
  static final RegExp _contentFile =
      RegExp('^(dec_voice_|voice_\\d+\\.|scaled_|$_uuid\\d+\\.jpg\$)');
  /// 系统下载中的临时文件和隐藏文件。
  static final RegExp _systemFile = RegExp(r'^(\.|CFNetworkDownload_)');
  static final RegExp _pickedDir = RegExp('^$_uuid\$');
  static const _contentDirs = {
    'encrypted_images', 'attachments', 'share_plus', 'file_picker', //
  };

  @visibleForTesting
  static bool? debugIsIOS;

  /// 删掉解密后落在临时目录里的全部图片、语音、附件。有删不掉的，删完其余的再抛异常。
  static Future<void> deleteDecryptedFiles() => _deleteFiles(() => false);

  static Future<void> _deleteFiles(bool Function() stopped) async {
    Object? error;
    Future<void> delete(FileSystemEntity entity) async {
      if (stopped()) return;
      try {
        await entity.delete(recursive: true);
      } on PathNotFoundException {
        // 已经没有了
      } catch (e) {
        error = e;
      }
    }

    Future<void> deleteChildren(Directory dir) async {
      await for (final child in dir.list(followLinks: false)) {
        await delete(child);
      }
    }

    final cache = await getTemporaryDirectory();
    await for (final entity in cache.list(followLinks: false)) {
      final name = entity.path.split(Platform.pathSeparator).last;
      if (entity is File && _contentFile.hasMatch(name)) {
        await delete(entity);
      } else if (entity is Directory && _contentDirs.contains(name)) {
        // 目录本身留着，图片缓存记住了它的路径
        await deleteChildren(entity);
      } else if (entity is Directory && _pickedDir.hasMatch(name)) {
        await delete(entity);
      }
    }
    if (debugIsIOS ?? Platform.isIOS) {
      // 上面是 <容器>/Library/Caches，插件写在 <容器>/tmp：image_picker 用 image_picker_ 开头，
      // file_picker 用原文件名（认不出来，只能全删），导入途中经过 <包名>-Inbox。
      // 子目录里还有系统的 MediaCache 和调试运行时的资源，不动。
      final tmp = Directory('${cache.parent.parent.path}/tmp');
      if (await tmp.exists()) {
        await for (final entity in tmp.list(followLinks: false)) {
          final name = entity.path.split(Platform.pathSeparator).last;
          if (entity is Directory && name.endsWith('-Inbox')) {
            await deleteChildren(entity);
          } else if (entity is File && !_systemFile.hasMatch(name)) {
            await delete(entity);
          }
        }
      }
    }
    if (error != null) throw error!;
  }
}
