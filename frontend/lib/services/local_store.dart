import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show kDebugMode, visibleForTesting;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:hive/hive.dart';
// Hive 没有公开自己的目录。升级 hive 后这里若不再适用会直接编译失败
// ignore: implementation_imports
import 'package:hive/src/hive_impl.dart' show HiveImpl;

import '../config/app_config.dart';
import '../platform/desktop_caps.dart';
import 'local_content_cleaner.dart';

/// 取不到本地数据的主钥。[reason] 只进日志，不含密钥内容，不直接显示给用户。
class LocalStoreUnavailable implements Exception {
  const LocalStoreUnavailable(this.reason);

  final String reason;

  @override
  String toString() => 'LocalStoreUnavailable: $reason';
}

/// 打开 Hive box 的唯一入口（方案 3.1）。
///
/// 手机：不加密，等同直接调用 Hive，磁盘格式不变。
/// 桌面：用钥匙串里的主钥加密全部 box。
///
/// Hive 用错误的钥（或用钥打开明文 box）时不会报错，而是当成文件损坏把
/// 内容截断。所以主钥缺失或与现有数据不匹配时，必须在打开任何 box 之前就抛错。
class LocalStore {
  LocalStore._();

  /// 测试里替换 [init] 的行为，用完还原成 null。
  @visibleForTesting
  static Future<void> Function()? debugInit;

  /// 测试是调试构建，设为 true 才走钥匙串，用完还原。
  @visibleForTesting
  static bool debugUseKeychain = false;

  /// 模拟重新启动：忘掉内存里的主钥。
  @visibleForTesting
  static void debugReset() => _cipher = null;

  static const String _keyName = 'hive_master_key_v1';

  /// 主钥的校验值，和 box 放在一起。主钥是 32 字节随机数，从校验值推不出来。
  static const String _checkFile = 'master_key.check';

  static const FlutterSecureStorage _keychain = FlutterSecureStorage(
    // 插件默认用数据保护钥匙串，那要额外的签名权限（方案 3.2）
    mOptions: MacOsOptions(useDataProtectionKeyChain: false),
  );
  static const Duration _keychainTimeout = Duration(seconds: 10);

  static HiveCipher? _cipher;

  /// 在 Hive.initFlutter() 之后、打开任何 box 之前调用；失败后可以再次调用重试。
  /// 手机：什么都不做。桌面：从钥匙串取主钥，没有且本机没有任何 box 文件时生成并写入。
  /// 失败一律抛 [LocalStoreUnavailable]，不返回空钥、不退回明文。
  static Future<void> init() async {
    final override = debugInit;
    if (override != null) return override();
    if (!DesktopCaps.isDesktop || _cipher != null) return;
    try {
      _cipher = HiveAesCipher(await _loadKey());
    } on LocalStoreUnavailable {
      rethrow;
    } on PlatformException catch (e) {
      // message 和 details 由原生给出，只取其中的状态码
      final status = e.details;
      throw LocalStoreUnavailable(
          '钥匙串出错 ${e.code} ${status is int ? status : ''}');
    } catch (e) {
      // 异常的内容可能带着密钥，只留类型
      throw LocalStoreUnavailable('取主钥失败 ${e.runtimeType}');
    }
  }

  static Future<List<int>> _loadKey() async {
    final dir = _directory;
    final hasData = (await _boxNames(dir)).isNotEmpty;
    final stored = await _readKey(dir);
    var key = _decodeKey(stored);
    if (key == null) {
      if (hasData) {
        throw LocalStoreUnavailable(
            stored == null ? '没有主钥，但本机已有数据' : '主钥格式不对，但本机已有数据');
      }
      key = Hive.generateSecureKey();
      final encoded = base64Encode(key);
      await _writeKey(dir, encoded);
      if (await _readKey(dir) != encoded) {
        throw const LocalStoreUnavailable('主钥写入后读回的不一致');
      }
    }
    final check = File('${dir.path}/$_checkFile');
    final expected = _checkValue(key);
    final saved = await check.exists() ? await check.readAsString() : null;
    if (saved == expected) return key;
    if (hasData) {
      throw LocalStoreUnavailable(
          saved == null ? '缺少主钥的校验值，不能确认它属于本机数据' : '主钥与本机数据不匹配');
    }
    await _replaceFile(check, expected);
    return key;
  }

  static List<int>? _decodeKey(String? encoded) {
    if (encoded == null) return null;
    try {
      final key = base64Decode(encoded);
      return key.length == 32 ? key : null;
    } on FormatException {
      return null;
    }
  }

  static String _checkValue(List<int> key) =>
      sha256.convert([...utf8.encode('bat_talk/$_keyName/check'), ...key]).toString();

  /// 没有这一项时返回 null，读取出错一律抛异常。
  static Future<String?> _readKey(Directory dir) async {
    if (kDebugMode && !debugUseKeychain) return _readDebugKey(dir);
    return _keychain.read(key: _keyName).timeout(_keychainTimeout);
  }

  static Future<void> _writeKey(Directory dir, String encoded) async {
    if (kDebugMode && !debugUseKeychain) return _writeDebugKey(dir, encoded);
    return _keychain
        .write(key: _keyName, value: encoded)
        .timeout(_keychainTimeout);
  }

  // 调试版是临时签名，每次重编都变，传统钥匙串不认，主钥改存容器里的文件。
  // kDebugMode 是编译期常量，发布版里没有下面两个函数；发版脚本按标记串核对。
  static const String _debugKeyFile = 'debug_master_key';

  static Future<String?> _readDebugKey(Directory dir) async {
    final file = File('${dir.path}/$_debugKeyFile');
    if (!await file.exists()) return null;
    return (await file.readAsString()).replaceFirst('DEBUG_MASTER_KEY_FILE:', '');
  }

  static Future<void> _writeDebugKey(Directory dir, String encoded) =>
      _replaceFile(File('${dir.path}/$_debugKeyFile'),
          'DEBUG_MASTER_KEY_FILE:$encoded');

  /// 先写临时文件再改名，中途退出不会留下写了一半的内容。
  static Future<void> _replaceFile(File file, String content) async {
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(content, flush: true);
    await temp.rename(file.path);
  }

  static Directory get _directory {
    // ignore: invalid_use_of_visible_for_testing_member
    final path = (Hive as HiveImpl).homePath;
    if (path == null) throw const LocalStoreUnavailable('Hive 还没有初始化');
    return Directory(path);
  }

  static final RegExp _boxFile = RegExp(r'^(.+)\.(hive|hivec|lock)$');

  /// 磁盘上的 box。只剩 `.lock` 的没有数据，[withLocks] 为 true 时才算。
  static Future<Set<String>> _boxNames(Directory dir,
      {bool withLocks = false}) async {
    if (!await dir.exists()) return {};
    return {
      await for (final entity in dir.list(followLinks: false))
        if (_boxFile.firstMatch(entity.uri.pathSegments.last) case final match?)
          if (withLocks || match.group(2) != 'lock') match.group(1)!
    };
  }

  /// 手机恒为 null。
  static HiveCipher? get cipher => DesktopCaps.isDesktop ? _cipher : null;

  /// 等同 Hive.openBox，带上 [cipher]。
  static Future<Box<T>> openBox<T>(String name) async {
    if (DesktopCaps.isDesktop && _cipher == null) {
      // 按明文打开会截断已加密的文件，或把内容明文落盘
      throw const LocalStoreUnavailable('还没有取得主钥，不能打开 box');
    }
    return Hive.openBox<T>(name, encryptionCipher: cipher);
  }

  /// 桌面主动登出、被其他设备移除时调用（方案 3.3）：关闭并删除 settingsBox 以外的
  /// 全部 box 文件（含密钥）和解密缓存目录，保留钥匙串里的主钥。手机不得调用。
  /// 没删干净要抛错，不能让调用方以为已经清除。
  static Future<void> wipeAllExceptSettings() async {
    _requireDesktop();
    // 启动时打开、之后到处同步读取的几个，删完要马上重新打开
    const alwaysOpen = {AppConfig.keysBox, AppConfig.sessionsBox};
    final dir = _directory;
    var failed = false;

    Future<bool> remains(String name) async {
      if (name == AppConfig.settingsBox) return false;
      final kept = alwaysOpen.contains(name) || name == AppConfig.userBox;
      if (!kept || !Hive.isBoxOpen(name)) return true;
      return await File('${dir.path}/$name.hivec').exists() ||
          await File('${dir.path}/$name.hive').length() > 0;
    }

    Future<void> remove(String name) async {
      final reopen = alwaysOpen.contains(name) && Hive.isBoxOpen(name);
      try {
        if (name == AppConfig.userBox && Hive.isBoxOpen(name)) {
          // 登录态随时有人同步读取，不能有关着的间隙。清空会把文件截断到 0
          await Hive.box(name).clear();
        } else {
          // 关掉之后，还拿着旧 box 的写入会失败，不会把密钥写回来
          await Hive.deleteBoxFromDisk(name);
        }
        // 必须在重新打开之前删：Hive 打开时会把它恢复成正式文件
        final compacted = File('${dir.path}/$name.hivec');
        if (await compacted.exists()) await compacted.delete();
      } finally {
        if (reopen) await openBox(name);
      }
    }

    // 删除期间可能有正在打开的 box 又建出文件，多看一遍
    for (var pass = 0; pass < 3; pass++) {
      failed = false;
      for (final name in await _boxNames(dir, withLocks: true)) {
        if (!await remains(name)) continue;
        failed = true;
        try {
          await remove(name);
        } catch (_) {
          // 其余的照删，下一遍再试
        }
      }
      if (!failed) break;
    }
    if (failed) {
      failed = false;
      for (final name in await _boxNames(dir)) {
        if (await remains(name)) failed = true;
      }
    }
    await LocalContentCleaner.deleteDecryptedFiles();
    if (failed) throw const FileSystemException('本机数据没有删干净');
  }

  /// 只给错误页的「清除本机数据并重新登录」用，用户二次确认之后调用，此时没有打开
  /// 任何 box。删除**全部** box 文件（settingsBox 也是旧钥加密的，留着就仍打不开，
  /// [init] 也不会生成新钥）和解密缓存目录。不在这里生成新钥，由之后的 [init] 处理。
  /// 没删干净要抛错。
  static Future<void> wipeAll() async {
    _requireDesktop();
    final dir = _directory;
    for (final name in await _boxNames(dir, withLocks: true)) {
      try {
        await Hive.deleteBoxFromDisk(name);
      } catch (_) {
        // 其余的照删，最后核对
      }
    }
    if ((await _boxNames(dir)).isNotEmpty) {
      throw const FileSystemException('本机数据没有删干净');
    }
    _cipher = null;
    await LocalContentCleaner.deleteDecryptedFiles();
  }

  static void _requireDesktop() {
    if (!DesktopCaps.isDesktop) throw StateError('手机一律保留密钥，不能全部清除');
  }
}
