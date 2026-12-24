// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/foundation.dart';

import 'group_key_distributor.dart';
import 'group_service.dart';
import 'signal_protocol_service.dart';

/// 邀请 [memberIds] 进群并给他们分发群密钥，建群和「邀请好友」共用。
/// 返回没拿到密钥的人数；邀请本身失败时抛出。
///
/// 调用前先 [SignalProtocolService.ensureIdentityWritable]：下面逐人加密失败不会报错，
/// 会邀请进来却没分发密钥。
Future<int> inviteWithGroupKey(
  GroupService service, {
  required int groupId,
  required Set<int> memberIds,
  VoidCallback? onInvited,
}) async {
  // 等待期间勾选可能变化，全程用提交时的名单
  final invited = {...memberIds};
  final signal = SignalProtocolService();
  final myId = signal.currentUserId;
  await service.inviteMember(groupId: groupId, userIds: invited.toList());
  onInvited?.call();
  await signal.contactKeys.markContacted(invited, asUserId: myId);
  try {
    // 只按自己勾选的名单，不看服务器返回的
    final failures = await GroupKeyDistributor(service).distribute(
      groupId: groupId,
      memberIds: invited,
      requireVerified: false,
    );
    return failures.length;
  } catch (e) {
    // 已经邀请进群了，不能报「邀请失败」。没拿到密钥的人会出现在待确认成员里
    debugPrint('分发群密钥失败: $e');
    return invited.length;
  }
}
