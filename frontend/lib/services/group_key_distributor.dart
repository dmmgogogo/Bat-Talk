// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:typed_data';

import '../models/group_model.dart';
import '../utils/debug_log_buffer.dart';
import 'contact_key_service.dart';
import 'e2ee/identity_key_record.dart';
import 'group_service.dart';
import 'signal_protocol_service.dart';

/// 本机能把群密钥分发给谁（docs/e2ee-hardening-implementation.md 1.3「群密钥分发」）。
enum GroupKeyGrant {
  /// 没有群密钥，不能分发。
  none,

  /// 普通持钥成员：只能给自己已验证的联系人。
  verifiedOnly,

  /// 群主和管理员：可以给待确认成员，由用户逐个勾选。
  anyMember;

  static GroupKeyGrant of({required GroupRole? myRole, required bool hasKey}) {
    if (!hasKey) return none;
    return myRole == GroupRole.owner || myRole == GroupRole.admin
        ? anyMember
        : verifiedOnly;
  }

  /// 能否勾选公钥状态为 [status] 的成员。公钥有未确认的变更时一律不能。
  bool allows(ContactKeyStatus status) => switch (status) {
        ContactKeyStatus.changed || ContactKeyStatus.unreadable => false,
        ContactKeyStatus.verified => this != none,
        ContactKeyStatus.unknown ||
        ContactKeyStatus.unverified =>
          this == anyMember,
      };
}

/// 从服务器领取群密钥的结果。
enum GroupKeyReceipt {
  /// 本机已经有了，或刚领取并保存。
  ready,

  /// 服务器上还没有给我的包裹：等群主、管理员或认识我的成员确认。
  waiting,
}

/// 没有验证过、本机也没有主动联系过的人给的群密钥，等用户决定是否信任。
///
/// 内容在询问时就定下来：同意时只用这里的分发者、公钥和包裹，不再向服务器取，
/// 服务器在询问期间换人或换钥都不起作用。
class GroupKeyOffer {
  /// 询问时登录的账号。
  final int userId;
  final int groupId;
  final int distributorUserId;
  final IdentityPublicKey distributorKey;
  final String encryptedGroupKey;
  final int keyVersion;

  const GroupKeyOffer({
    required this.userId,
    required this.groupId,
    required this.distributorUserId,
    required this.distributorKey,
    required this.encryptedGroupKey,
    required this.keyVersion,
  });
}

/// 领取到的群密钥要用户先确认是否信任分发者。
class GroupKeyNeedsTrustException implements Exception {
  final GroupKeyOffer offer;

  const GroupKeyNeedsTrustException(this.offer);

  @override
  String toString() => 'Group key distributor is not trusted yet';
}

/// 服务器给的群密钥包裹不能接受，不询问也不保存。
class GroupKeyRejectedException implements Exception {
  final String reason;

  const GroupKeyRejectedException(this.reason);

  @override
  String toString() => 'Group key rejected: $reason';
}

/// 群密钥的分发和领取。所有分发都经过这里，而且只在用户主动选择后调用，
/// 不得由服务器事件触发。
class GroupKeyDistributor {
  GroupKeyDistributor(this._groups, {SignalProtocolService? signal})
      : _signal = signal ?? SignalProtocolService();

  final GroupService _groups;
  final SignalProtocolService _signal;
  final _logger = createLogger();

  static final _distributed = StreamController<int>.broadcast();

  /// 本机刚给成员分发过群密钥的群。服务器只通知收到密钥的人，界面靠它更新。
  static Stream<int> get distributed => _distributed.stream;

  /// 把本机最高版本的群密钥分发给 [memberIds]，返回没有分发成功的成员和原因。
  ///
  /// [memberIds] 必须是用户亲手选的，不能取自服务器的响应或推送。
  /// [requireVerified]：成员现在不是已验证就不分发。
  /// 单个成员失败、被服务器拒绝不影响其他人；上传失败抛异常。
  /// 不算本机主动联系过：批准陌生人进群不等于信任他给的群密钥。
  /// 这个群的密钥与另一个群相同、用户还没处理时抛 [GroupKeyReusedException]。
  Future<Map<int, Object>> distribute({
    required int groupId,
    required Set<int> memberIds,
    required bool requireVerified,
  }) async {
    _signal.ensureNoGroupKeyConflict(groupId);
    final groupKey = await _signal.currentGroupKey(groupId);
    if (groupKey == null) throw StateError('本机没有这个群的密钥');
    final failures = <int, Object>{};
    final keys = <Map<String, dynamic>>[];
    // 同时包：查公钥的请求会合并，逐个查很快就超过接口的次数限制
    await Future.wait(memberIds.map((id) async {
      // 给自己的由 GroupKeySelfWrapService 上传，只有群主需要
      if (id == _signal.currentUserId) return;
      try {
        keys.add({
          'user_id': id,
          'encrypted_key': await _signal.encryptGroupKeyForMember(
            groupKey: groupKey.key,
            groupId: groupId,
            keyVersion: groupKey.version,
            memberUserId: id,
            requireVerified: requireVerified,
          ),
        });
      } catch (e) {
        _logger.w('群密钥没有分发: group=$groupId, user=$id, err=$e');
        failures[id] = e;
      }
    }));
    if (keys.isNotEmpty) {
      final rejected = await _groups.distributeGroupKey(
        groupId: groupId,
        keyVersion: groupKey.version,
        keys: keys,
      );
      failures.addAll({
        for (final MapEntry(key: id, value: reason) in rejected.entries)
          id: GroupKeyRejectedException(reason),
      });
      _distributed.add(groupId);
    }
    return failures;
  }

  /// 本机没有群密钥时，从服务器领取并保存。
  ///
  /// 解不开抛 [GroupKeyUnwrapFailedException] 或 [GroupKeyDistributorChangedException]，
  /// 与其他群的密钥相同抛 [GroupKeyReusedException]（用户处理之前不再领取），
  /// 不该用旧格式的抛 [GroupKeyLegacyWrapException]，分发者是我自己或版本不对抛
  /// [GroupKeyRejectedException]。
  /// 我是群主的群只认自包，解不开就当没有包裹。
  /// 分发者没有验证过、本机也没有主动联系过时抛 [GroupKeyNeedsTrustException]，
  /// 什么都不记录、不保存。
  Future<GroupKeyReceipt> receive(int groupId) async {
    _signal.ensureNoGroupKeyConflict(groupId);
    if (await _signal.currentGroupKey(groupId) != null) {
      return GroupKeyReceipt.ready;
    }
    final data = await _groups.fetchGroupKey(groupId);
    if (data == null) return GroupKeyReceipt.waiting;
    final encryptedGroupKey = data['encrypted_key'] as String;
    final distributorUserId = (data['distributor_user_id'] as num).toInt();
    final keyVersion = (data['key_version'] as num).toInt();
    // 现在的客户端只会生成版本 1。放行更高的版本，服务器就能用它顶掉发送用的密钥
    // （发送取最高版本）。以后做群密钥更换时再放开，那时要一并核对换钥的人有没有权限
    if (keyVersion != 1) {
      throw GroupKeyRejectedException('version $keyVersion');
    }
    final myId = _signal.currentUserId!;
    if (await _ownedByMe(groupId, myId)) {
      final own = await _signal.unwrapOwnGroupKey(
          encryptedGroupKey: encryptedGroupKey,
          groupId: groupId,
          keyVersion: keyVersion);
      if (own == null) return GroupKeyReceipt.waiting;
      final receipt = await _save(myId, groupId, own, keyVersion);
      // 自包解得开、服务器也说我是群主：记下来，以后不再听服务器的
      if (_signal.currentUserId == myId) await _signal.markOwnGroup(groupId);
      return receipt;
    }
    // 我不会给别人的群自包
    if (distributorUserId == myId) {
      throw const GroupKeyRejectedException('distributed by myself');
    }
    final Uint8List groupKey;
    try {
      groupKey = await _signal.decryptGroupKey(
        encryptedGroupKey: encryptedGroupKey,
        distributorUserId: distributorUserId,
        groupId: groupId,
        keyVersion: keyVersion,
      );
    } on GroupKeyDistributorUnknownException catch (e) {
      final userId = _signal.currentUserId!;
      var distributorKey = e.recordedKey;
      if (distributorKey == null) {
        final ContactSession session;
        try {
          session =
              await _signal.contactKeys.previewFirstKey(distributorUserId);
        } on ContactKeyUnavailableException {
          throw const GroupKeyUnwrapFailedException(); // 分发者已不在这个群
        }
        // 用这把公钥解不开就不用问了
        final unwrapped = await _signal.unwrapGroupKey(
            encryptedGroupKey, session,
            distributorUserId: distributorUserId,
            groupId: groupId,
            keyVersion: keyVersion);
        if (unwrapped == null) {
          throw const GroupKeyUnwrapFailedException();
        }
        distributorKey = session.contactKey;
      }
      throw GroupKeyNeedsTrustException(GroupKeyOffer(
        userId: userId,
        groupId: groupId,
        distributorUserId: distributorUserId,
        distributorKey: distributorKey,
        encryptedGroupKey: encryptedGroupKey,
        keyVersion: keyVersion,
      ));
    }
    return _save(myId, groupId, groupKey, keyVersion);
  }

  Future<GroupKeyReceipt> _save(
      int asUserId, int groupId, Uint8List groupKey, int keyVersion) async {
    if (_signal.currentUserId != asUserId) {
      throw const IdentityAccountChangedException();
    }
    await _signal.saveGroupKey(groupId, groupKey, keyVersion);
    return GroupKeyReceipt.ready;
  }

  /// 我是不是群主。查不到就抛异常，不能按「不是」处理。
  ///
  /// 先看本机记下的自己的群（建群时记，并同步给我的其他设备），服务器否认不了。
  /// 没记过的才问服务器：谎称我是群主，我只会领不到密钥，因为自包造不出来；
  /// 谎称我不是，就按普通成员的规则，仍要分发者已验证、主动联系过或经用户同意。
  Future<bool> _ownedByMe(int groupId, int myId) async =>
      _signal.isOwnGroup(groupId) ||
      (await _groups.getGroup(groupId)).ownerId == myId;

  /// 包裹解不开时重新申请：服务器删掉给我的包裹，我重新出现在「待确认成员」里，
  /// 仍要群主或管理员确认。群主自己的群不能申请。
  ///
  /// 本机身份只读时抛 [IdentityReadOnlyException]：那份包裹可能是给另一台设备的。
  Future<void> rerequest(int groupId) {
    _signal.ensureIdentityWritable();
    return _groups.rerequestGroupKey(groupId);
  }

  /// 用户同意信任 [offer] 的分发者：记录询问时的那把公钥，解开询问时的那份包裹并保存。
  /// 只对这个群有效，不算本机主动联系过他。
  ///
  /// 期间切换了账号抛 [IdentityAccountChangedException]；分发者有了不同的公钥记录时
  /// 抛 [IdentityKeyMismatchException] 或 [IdentityKeyChangedException]，都不保存群密钥。
  Future<void> acceptOffer(GroupKeyOffer offer) async {
    if (_signal.currentUserId != offer.userId) {
      throw const IdentityAccountChangedException();
    }
    await _signal.contactKeys.trustFirstKey(offer.distributorUserId,
        shownKey: offer.distributorKey);
    final groupKey = await _signal.decryptGroupKey(
      encryptedGroupKey: offer.encryptedGroupKey,
      distributorUserId: offer.distributorUserId,
      groupId: offer.groupId,
      keyVersion: offer.keyVersion,
      confirmedKey: offer.distributorKey,
    );
    if (_signal.currentUserId != offer.userId) {
      throw const IdentityAccountChangedException();
    }
    await _signal.saveGroupKey(offer.groupId, groupKey, offer.keyVersion);
  }

  /// 还没有群密钥的成员 ID。名单来自服务器，只用来显示，不能据此直接分发。
  /// 不含自己和群主：群主只认自己包的，别人给不了。
  Future<Set<int>> membersWaiting(int groupId, {required int ownerId}) async {
    final status = await _groups.getGroupKeyStatus(groupId);
    final raw = status['members_without_key'];
    if (raw is! List) return {};
    return {
      for (final v in raw)
        if (v is int ? v : int.tryParse('$v') case final int id
            when id > 0 && id != ownerId && id != _signal.currentUserId)
          id,
    };
  }
}
