// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/conversation_model.dart';
import '../models/friend_model.dart';
import 'friend_provider.dart';
import 'message_provider.dart';

/// 联系人字母头像的取色种子，全应用用这一种，同一个人处处同色。
///
/// 用用户名而不是显示名：改了备注颜色也不变。
String contactAvatarSeed(int userId, String username) => '$userId-$username';

/// 手上只有用户 id 时用：从已经加载的会话和好友里找用户名，不为它发请求。
/// 都没有时只按 id 取色。
String contactAvatarSeedOf(BuildContext context, int userId) {
  final container = ProviderScope.containerOf(context, listen: false);
  // 没人用时会销毁，用 exists 避免重新请求
  if (container.exists(conversationsProvider)) {
    for (final c in container.read(conversationsProvider).valueOrNull ??
        const <Conversation>[]) {
      if (c.contactUserId == userId) {
        return contactAvatarSeed(userId, c.contactUsername);
      }
    }
  }
  if (container.exists(friendListProvider)) {
    for (final f
        in container.read(friendListProvider).valueOrNull ?? const <Friend>[]) {
      if (f.userId == userId) return contactAvatarSeed(userId, f.username);
    }
  }
  return contactAvatarSeed(userId, '');
}
