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

/// 没有公钥记录的人给的群密钥，等用户决定是否信任。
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

/// 群密钥的分发和领取。所有分发都经过这里，而且只在用户主动选择后调用，
/// 不得由服务器事件触发。
class GroupKeyDistributor {
  GroupKeyDistributor(this._groups, {SignalProtocolService? signal})
      : _signal = signal ?? SignalProtocolService();

  final GroupService _groups;
  final SignalProtocolService _signal;
  final _logger = createLogger();

  /// 把本机最高版本的群密钥分发给 [memberIds]，返回没有分发成功的成员和原因。
  ///
  /// [memberIds] 必须是用户亲手选的，不能取自服务器的响应或推送。
  /// [requireVerified]：成员现在不是已验证就不分发。
  /// 单个成员失败不影响其他人；上传失败抛异常。
  Future<Map<int, Object>> distribute({
    required int groupId,
    required Set<int> memberIds,
    required bool requireVerified,
  }) async {
    final groupKey = await _signal.currentGroupKey(groupId);
    if (groupKey == null) throw StateError('本机没有这个群的密钥');
    final failures = <int, Object>{};
    final keys = <Map<String, dynamic>>[];
    for (final id in memberIds) {
      // 自己的密钥不上传服务器
      if (id == _signal.currentUserId) continue;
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
    }
    if (keys.isNotEmpty) {
      await _groups.distributeGroupKey(
        groupId: groupId,
        keyVersion: groupKey.version,
        keys: keys,
      );
    }
    return failures;
  }

  /// 本机没有群密钥时，从服务器领取并保存。
  ///
  /// 解不开抛 [GroupKeyUnwrapFailedException] 或 [GroupKeyDistributorChangedException]，
  /// 与其他群的密钥相同抛 [GroupKeyReusedException]，不该用旧格式的抛
  /// [GroupKeyLegacyWrapException]。
  /// 分发者还没有公钥记录时抛 [GroupKeyNeedsTrustException]，什么都不记录、不保存。
  Future<GroupKeyReceipt> receive(int groupId) async {
    if (await _signal.currentGroupKey(groupId) != null) {
      return GroupKeyReceipt.ready;
    }
    final data = await _groups.fetchGroupKey(groupId);
    if (data == null) return GroupKeyReceipt.waiting;
    final encryptedGroupKey = data['encrypted_key'] as String;
    final distributorUserId = (data['distributor_user_id'] as num).toInt();
    final keyVersion = (data['key_version'] as num).toInt();
    final Uint8List groupKey;
    try {
      groupKey = await _signal.decryptGroupKey(
        encryptedGroupKey: encryptedGroupKey,
        distributorUserId: distributorUserId,
        groupId: groupId,
        keyVersion: keyVersion,
      );
    } on GroupKeyDistributorUnknownException {
      final userId = _signal.currentUserId!;
      final session =
          await _signal.contactKeys.previewFirstKey(distributorUserId);
      // 用这把公钥解不开就不用问了
      final unwrapped = await _signal.unwrapGroupKey(encryptedGroupKey, session,
          distributorUserId: distributorUserId,
          groupId: groupId,
          keyVersion: keyVersion);
      if (unwrapped == null) {
        throw const GroupKeyUnwrapFailedException();
      }
      throw GroupKeyNeedsTrustException(GroupKeyOffer(
        userId: userId,
        groupId: groupId,
        distributorUserId: distributorUserId,
        distributorKey: session.contactKey,
        encryptedGroupKey: encryptedGroupKey,
        keyVersion: keyVersion,
      ));
    }
    await _signal.saveGroupKey(groupId, groupKey, keyVersion);
    return GroupKeyReceipt.ready;
  }

  /// 用户同意信任 [offer] 的分发者：记录询问时的那把公钥，解开询问时的那份包裹并保存。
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
    );
    if (_signal.currentUserId != offer.userId) {
      throw const IdentityAccountChangedException();
    }
    await _signal.saveGroupKey(offer.groupId, groupKey, offer.keyVersion);
  }

  /// 还没有群密钥的成员 ID。名单来自服务器，只用来显示，不能据此直接分发。
  /// 不含自己和群主：群主的密钥只存在他本机，服务器上本来就没有记录。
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
