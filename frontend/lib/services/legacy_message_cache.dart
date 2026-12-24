// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

import '../config/app_config.dart';
import '../platform/desktop_caps.dart';
import 'e2ee/identity_key_record.dart';
import 'local_store.dart';
import 'message_cache_service.dart';

/// 1.9.0 及以前的消息缓存文件名里没有账号（`chat_msg_5`、`group_msg_7`），同一台手机换过账号的，
/// 几个账号的混在一起，里面可能有明文。
///
/// 逐个判断归属，能确证是当前账号的才改名归到它名下。其余的原样留着，等真正的主人登录时再认领：
/// 新版只按带账号的名字读缓存，没认领的不会出现在任何界面上，对应的会话照常从服务器拉。
/// 身份在别处重置过的，换证后从服务器拉不到历史，认领来的这份是唯一能看的。
class LegacyMessageCache {
  LegacyMessageCache._();

  static final RegExp _file = RegExp(r'^(chat|group)_msg_(\d+)\.(?:hive|hivec)$');

  /// 登录着的 [userId] 认领自己的。启动时、登录之后都要在使用缓存之前调用。不抛异常。
  static Future<void> claim(int userId) async {
    if (kIsWeb || DesktopCaps.isDesktop) return; // 都没有过 1.9.0
    try {
      final path = Hive.box(AppConfig.settingsBox).path;
      if (path == null) return;
      final dir = File(path).parent;
      final found = <String, (String, int)>{};
      await for (final entity in dir.list()) {
        final name = entity.uri.pathSegments.last;
        final match = _file.firstMatch(name);
        if (entity is File && match != null) {
          found['${match[1]}_msg_${match[2]}'] =
              (match[1]!, int.parse(match[2]!));
        }
      }
      if (found.isEmpty) return;

      final evidence = _Evidence.read(userId);
      // 手上的凭据没变，上次认不出的这次也认不出，不用每次启动都打开一遍
      final settings = Hive.box(AppConfig.settingsBox);
      final doneKey = 'legacy_cache_checked_${evidence.account}';
      final stamp = evidence.stamp;
      if (settings.get(doneKey) == stamp) return;
      var failed = false;
      for (final MapEntry(key: name, value: (kind, id)) in found.entries) {
        try {
          if (!await _isMine(dir, name, kind, id, evidence)) continue;
          await _rename(dir, name, '${kind}_msg_${evidence.account}$id');
        } catch (e) {
          failed = true;
          debugPrint('认领旧消息缓存失败: ${e.runtimeType}');
        }
      }
      if (!failed) await settings.put(doneKey, stamp);
    } catch (e) {
      debugPrint('认领旧消息缓存失败: ${e.runtimeType}');
    }
  }

  static const String _copyName = 'legacy_cache_copy';

  static Future<bool> _isMine(Directory dir, String name, String kind, int id,
      _Evidence evidence) async {
    if (kind == 'group' && evidence.groupIds.contains(id)) return true;
    // 看副本：Hive 打开损坏的文件会截断它，不能动别人的原件
    await Hive.deleteBoxFromDisk(_copyName);
    var source = File('${dir.path}/$name.hive');
    if (!await source.exists()) source = File('${dir.path}/$name.hivec');
    await source.copy('${dir.path}/$_copyName.hive');
    final box = await LocalStore.openBox(_copyName);
    try {
      final messages = box.get('messages');
      if (messages is! List) return false;
      return messages.any((m) =>
          m is Map &&
          (kind == 'group'
              ? m['from_user_id'] == evidence.userId
              : m['sender_user_id'] == evidence.userId ||
                  evidence.inEnvelope(m['encrypted_content'])));
    } finally {
      await box.deleteFromDisk();
    }
  }

  /// 本机存着的 [account] 的身份公钥（当前的和归档的）的指纹。
  static Set<String> fingerprintsOf(String account) {
    final box = Hive.box(AppConfig.keysBox);
    final fingerprints = <String>{};
    for (final key in box.keys) {
      if (key is! String || !key.startsWith(account)) continue;
      final name = key.substring(account.length);
      if (name != 'local_keypair' && !name.startsWith('archived_keypair_')) {
        continue;
      }
      try {
        final pair = jsonDecode(box.get(key) as String) as Map;
        fingerprints.add(
            IdentityPublicKey.fromBase64(pair['publicKey'] as String)
                .fingerprint);
      } catch (_) {
        // 损坏的钥当作没有
      }
    }
    return fingerprints;
  }

  /// 私聊密文外层（v2 起）写着双方公钥的指纹，看里面有没有 [fingerprints] 之一。
  static bool sealedWith(Set<String> fingerprints, Object? content) {
    if (content is! String || fingerprints.isEmpty) return false;
    try {
      final outer = jsonDecode(utf8.decode(base64Decode(content))) as Map;
      return fingerprints.contains(outer['sfp']) ||
          fingerprints.contains(outer['rfp']);
    } catch (_) {
      return false;
    }
  }

  static Future<void> _rename(Directory dir, String from, String to) async {
    // 新名字已经有了，是从服务器拉的，比这份新
    final exists = await File('${dir.path}/$to.hive').exists() ||
        await File('${dir.path}/$to.hivec').exists();
    for (final extension in ['hive', 'hivec']) {
      final file = File('${dir.path}/$from.$extension');
      if (!await file.exists()) continue;
      if (exists) {
        await file.delete();
      } else {
        await file.rename('${dir.path}/$to.$extension');
      }
    }
    final lock = File('${dir.path}/$from.lock');
    if (await lock.exists()) await lock.delete();
  }
}

/// 能证明缓存属于 [userId] 的东西，都来自本机。
class _Evidence {
  _Evidence(this.userId, this.account, this.fingerprints, this.groupIds);

  final int userId;

  /// 账号前缀，如 `prod_u1_`。
  final String account;

  /// 本机存着的这个账号的身份公钥（当前的和归档的）的指纹。
  final Set<String> fingerprints;

  /// 本机有群密钥的群：只有成员才会收到。
  final Set<int> groupIds;

  String get stamp => [
        ...fingerprints.toList()..sort(),
        ...groupIds.toList()..sort(),
      ].join(',');

  factory _Evidence.read(int userId) {
    final account = MessageCacheService.accountPrefix(userId);
    final box = Hive.box(AppConfig.keysBox);
    final groupKey = RegExp('^${RegExp.escape(account)}group_keys?_(\\d+)\$');
    final groupIds = <int>{};
    for (final key in box.keys) {
      if (key is! String) continue;
      final group = groupKey.firstMatch(key);
      if (group != null) groupIds.add(int.parse(group[1]!));
    }
    return _Evidence(userId, account,
        LegacyMessageCache.fingerprintsOf(account), groupIds);
  }

  /// 缓存里没有接收人字段，只收不发的会话只能靠它认。
  /// 更早的 v1 没有指纹，认不出来，留着不动。
  bool inEnvelope(Object? content) =>
      LegacyMessageCache.sealedWith(fingerprints, content);
}
