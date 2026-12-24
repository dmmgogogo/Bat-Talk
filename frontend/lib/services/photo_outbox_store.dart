// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'chat_local_state.dart';
import 'local_content_cleaner.dart';
import 'message_cache_service.dart';

/// 一次还没发完的照片，应用被关掉后据此提示。只有编号，不存说明文字和名字。
@immutable
class UnsentPhoto {
  const UnsentPhoto({
    required this.id,
    required this.isGroup,
    required this.file,
    required this.at,
    required this.mid,
    this.imageSent = false,
    this.hadCaption = false,
  });

  /// 联系人或群的编号。
  final int id;
  final bool isGroup;

  /// 照片的文件名。iOS 更新后应用目录会变，不能存完整路径。
  final String file;
  final DateTime at;

  /// 照片消息的 id，重试时沿用：上次其实发到了的话，服务端据此去重。
  final Uint8List mid;

  /// 照片发出去了，只差说明文字。
  final bool imageSent;
  final bool hadCaption;

  Map<String, Object> toJson() => {
        'id': id,
        'group': isGroup,
        'file': file,
        'at': at.millisecondsSinceEpoch,
        'mid': mid,
        'image_sent': imageSent,
        'caption': hadCaption,
      };

  static UnsentPhoto? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'], file = json['file'], at = json['at'];
    final mid = json['mid'];
    if (id is! int || file is! String || at is! int || mid is! List) {
      return null;
    }
    if (mid.length != 16 || file.contains('/')) return null;
    return UnsentPhoto(
      id: id,
      isGroup: json['group'] == true,
      file: file,
      at: DateTime.fromMillisecondsSinceEpoch(at),
      mid: Uint8List.fromList(mid.cast<int>()),
      imageSent: json['image_sent'] == true,
      hadCaption: json['caption'] == true,
    );
  }
}

/// 没发完的照片名单，按账号分开存在本机。退出登录时和置顶消息一起清掉。
class PhotoOutboxStore {
  /// 照片最多留这么久，过期只提示、不能重试。
  static const maxAge = Duration(hours: 24);

  static Future<void> _writing = Future.value();

  @visibleForTesting
  static Future<void> get idle => _writing;

  /// 上一条界面测试的假时钟里排着的写入不会再完成。
  @visibleForTesting
  static void debugReset() => _writing = Future.value();

  /// 写入 [account] 的名单，空的就删掉。按调用顺序写，[read] 到写的时候才取。
  static Future<void> save(String account, List<UnsentPhoto> Function() read) =>
      _writing = _writing.then((_) async {
        try {
          await ChatLocalState(account: account)
              .saveUnsentPhotos([for (final p in read()) p.toJson()]);
        } catch (e) {
          debugPrint('保存没发完的照片名单失败: $e');
        }
      });

  /// 当前账号的名单。读不出来当作没有。
  static Future<List<UnsentPhoto>> load() async {
    final account = MessageCacheService.currentAccount;
    if (account == null) return const [];
    try {
      final local = ChatLocalState(account: account);
      final raw = (await local.open()).get(local.unsentPhotos);
      return [
        if (raw is List)
          for (final item in raw)
            if (UnsentPhoto.fromJson(item) case final photo?) photo
      ];
    } catch (e) {
      debugPrint('读取没发完的照片名单失败: $e');
      return const [];
    }
  }

  static bool expired(DateTime at) {
    final age = DateTime.now().difference(at);
    return age > maxAge || age.isNegative;
  }

  /// 照片还在、也没过期就返回完整路径。
  static Future<String?> usablePath(UnsentPhoto photo) async {
    if (expired(photo.at)) return null;
    final path = '${(await getTemporaryDirectory()).path}/'
        '${LocalContentCleaner.photoDir}/${photo.file}';
    return await File(path).exists() ? path : null;
  }
}
