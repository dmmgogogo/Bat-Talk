// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 拍照发送的测试替身，photo_camera_test.dart 用。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/models/friend_model.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/models/message_model.dart';
import 'package:bat_talk/providers/friend_provider.dart';
import 'package:bat_talk/providers/group_preview_provider.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/file_crypto_service.dart';
import 'package:bat_talk/services/friend_service.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/sync/sync_coordinator.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
// 只用来替换系统相机，随 image_picker 一起装
// ignore: depend_on_referenced_packages
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';

import 'sync_test_helpers.dart';

/// 16×8 的 JPEG：方向 6（要转 90 度显示），带定位、机型和注释。
final exifJpeg = base64Decode(
    '/9j/4AAQSkZJRgABAQAAAQABAAD/4QDcRXhpZgAATU0AKgAAAAgABAEPAAIAAAAMAAAAPgEQAAIAAAAMAAAASgESAAMAAAABAAYAAIglAAQAAAABAAAAVgAAAABTZWNyZXRNYWtlcgBTZWNyZXRNb2RlbAAABQABAAIAAAACTgAAAAACAAUAAAADAAAAmAADAAIAAAACRQAAAAAEAAUAAAADAAAAsAAdAAIAAAALAAAAyAAAAAAAAAABAAAAAQAAABEAAAABAAAAHgAAAAEAAABnAAAAAQAAADMAAAABAAAACgAAAAEyMDI2OjAxOjAyAAD//gAPU2VjcmV0Q29tbWVudP/bAEMADQkKCwoIDQsKCw4ODQ8TIBUTEhITJxweFyAuKTEwLiktLDM6Sj4zNkY3LC1AV0FGTE5SU1IyPlphWlBgSlFST//bAEMBDg4OExETJhUVJk81LTVPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT//AABEIAAgAEAMBIgACEQEDEQH/xAAfAAABBQEBAQEBAQAAAAAAAAAAAQIDBAUGBwgJCgv/xAC1EAACAQMDAgQDBQUEBAAAAX0BAgMABBEFEiExQQYTUWEHInEUMoGRoQgjQrHBFVLR8CQzYnKCCQoWFxgZGiUmJygpKjQ1Njc4OTpDREVGR0hJSlNUVVZXWFlaY2RlZmdoaWpzdHV2d3h5eoOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4eLj5OXm5+jp6vHy8/T19vf4+fr/xAAfAQADAQEBAQEBAQEBAAAAAAAAAQIDBAUGBwgJCgv/xAC1EQACAQIEBAMEBwUEBAABAncAAQIDEQQFITEGEkFRB2FxEyIygQgUQpGhscEJIzNS8BVictEKFiQ04SXxFxgZGiYnKCkqNTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqCg4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2dri4+Tl5ufo6ery8/T19vf4+fr/2gAMAwEAAhEDEQA/AMaiiiuA+uP/2Q==');

const bob = 900, carol = 901, dave = 902, erin = 903, stranger = 904;
const hikers = 77, keyless = 78;

/// 发出去的一条消息。
typedef Sent = ({int to, bool group, int type, String content, String? clientId});

class FakeMessages implements MessageService {
  final sent = <Sent>[];

  /// 每次上传的本机文件路径。
  final uploads = <String>[];

  /// 服务器上的附件密文。
  final stored = <String, Uint8List>{};

  /// 实际上传的名字和内容（加密之前）。
  final uploaded = <({String name, Uint8List bytes})>[];

  /// 设置后，每次上传、发送先等它；抛异常就是失败。
  Future<void> Function(int count)? onUpload;
  Future<void> Function(Sent message)? onSend;
  void Function(int sent, int total)? progress;

  @override
  Future<Map<String, dynamic>> uploadEncryptedFile(XFile file,
      {bool isVoice = false,
      void Function(int sent, int total)? onSendProgress}) async {
    uploads.add(file.path);
    final plain = File(file.path).readAsBytesSync(); // 上传时照片必须还在
    uploaded.add((name: file.name, bytes: plain));
    final n = uploads.length;
    progress = onSendProgress;
    await onUpload?.call(n);
    final sealed = encryptBytesInIsolate(plain);
    final url = '/uploads/messages/$n.bin';
    stored[url] = sealed.encryptedBytes;
    return {
      'url': url,
      'name': file.name,
      'size': plain.length,
      'file_key': sealed.fileKey,
      'file_iv': sealed.fileIv,
    };
  }

  @override
  Future<Map<String, dynamic>> sendMessage({
    required int recipientUserId,
    required String encryptedContent,
    required int messageType,
    String? recipientDeviceId,
    bool isPreKeyMessage = false,
    String? clientMsgId,
  }) async {
    final message = (
      to: recipientUserId,
      group: false,
      type: messageType,
      content: encryptedContent,
      clientId: clientMsgId,
    );
    await onSend?.call(message);
    sent.add(message);
    return {
      'message_id': sent.length,
      'message_key': 'k${sent.length}',
      'sent_at': 1700000000 + sent.length,
      'conversation_id': recipientUserId,
    };
  }

  List<Conversation> conversations = [];
  @override
  Future<List<Conversation>> getConversations(
          {int page = 1, int pageSize = 20}) async =>
      conversations;
  @override
  Stream<int> get contactKeyChanges => const Stream.empty();
  @override
  Future<void> markConversationRead(int conversationId) async {}
  @override
  Future<Message> redecryptLocally(Message message, int contactUserId) async =>
      message;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeGroups extends GroupService {
  FakeGroups(this.messages);
  final FakeMessages messages;

  @override
  Future<List<Group>> getUserGroups() async =>
      [_group(hikers, '爬山群'), _group(keyless, '新加入的群')];
  Group _group(int id, String name) => Group(
        id: id,
        groupName: name,
        ownerId: 1,
        memberCount: 6,
        maxMembers: 500,
        isPrivate: false,
        createdAt: DateTime(2026),
        lastMessageAt: DateTime(2026, 3, id == hikers ? 2 : 1),
      );
  @override
  Future<Group> getGroup(int groupId) async => _group(groupId, '爬山群');
  @override
  Future<List<GroupMember>> getGroupMembers(int groupId) async => [];
  @override
  Future<Map<String, dynamic>?> fetchGroupKey(int groupId) async => null;
  @override
  Future<Map<String, dynamic>> getGroupKeyStatus(int groupId) async => {};
  @override
  Future<void> markAllGroupMessagesRead(int groupId) async {}

  @override
  Future<int> sendGroupMessage({
    required int groupId,
    required int messageType,
    required String ciphertext,
    required String messageKey,
    String? encryptedMetadata,
  }) async {
    final message = (
      to: groupId,
      group: true,
      type: messageType,
      content: ciphertext,
      clientId: messageKey,
    );
    await messages.onSend?.call(message);
    messages.sent.add(message);
    return messages.sent.length;
  }
}

class FakeFriends extends FriendService {
  static Friend friend(int id, String name,
          [FriendStatus status = FriendStatus.accepted]) =>
      Friend(
        userId: id,
        username: 'user$id',
        nickname: name,
        status: status,
        isInitiator: false,
        createdAt: DateTime(2026),
      );
  static List<Friend> list = [];
  static void reset() => list = [
        friend(bob, '小林'),
        friend(carol, '阿静'),
        friend(dave, '老周', FriendStatus.blocked),
        friend(erin, '小满'),
      ];
  @override
  Future<List<Friend>> getFriendList() async => list;
  @override
  Future<List<Friend>> getPendingRequests() async => [];
}

Conversation chatWith(int id, String name, String last, int minutes) =>
    Conversation(
      id: id,
      contactUserId: id,
      contactUsername: 'user$id',
      contactDisplayName: name,
      lastMessage: last,
      lastMessageType: AppConfig.messageTypeText,
      lastActiveAt:
          DateTime(2026, 3, 1, 12, minutes).millisecondsSinceEpoch ~/ 1000,
      unreadCount: 0,
    );

class FakeCamera extends ImagePickerPlatform {
  /// 依次拍出的照片，null 是取消。
  final shots = <Uint8List?>[];
  final sources = <ImageSource>[];

  /// 相册选中的文件，设置后不用 [shots]。
  String? picked;
  Exception? error;
  late Directory dir;
  int opened = 0, lostQueries = 0;
  ImagePickerOptions? options;
  Uint8List? lost;
  Future<void> Function()? whileOpen;

  /// 像安卓插件那样：原图和缩放图都在缓存目录里，返回缩放图。
  XFile _write(Uint8List bytes) {
    final name = '00000000-0000-0000-0000-00000000000$opened$lostQueries.jpg';
    File('${dir.path}/$name').writeAsBytesSync(bytes);
    File('${dir.path}/scaled_$name').writeAsBytesSync(bytes);
    return XFile('${dir.path}/scaled_$name');
  }

  @override
  Future<XFile?> getImageFromSource({
    required ImageSource source,
    ImagePickerOptions options = const ImagePickerOptions(),
  }) async {
    sources.add(source);
    opened++;
    this.options = options;
    if (error case final e?) throw e;
    if (picked case final path?) return XFile(path);
    final shot = shots.removeAt(0);
    final file = shot == null ? null : _write(shot);
    await whileOpen?.call();
    return file;
  }

  @override
  Future<LostDataResponse> getLostData() async {
    lostQueries++;
    final bytes = lost;
    if (bytes == null) return LostDataResponse.empty();
    final file = _write(bytes);
    return LostDataResponse(
        file: file, files: [file], type: RetrieveType.image);
  }
}

List<Override> photoOverrides(FakeMessages messages) => [
      messageServiceProvider.overrideWithValue(messages),
      groupServiceProvider.overrideWithValue(FakeGroups(messages)),
      friendServiceProvider.overrideWithValue(FakeFriends()),
      // 不同步：聊天页只显示本机发出的
      syncCoordinatorProvider.overrideWithValue(SyncCoordinator.test(
          api: GroupServiceSyncApi(FakeGroups(messages)),
          currentAccount: () => null)),
      groupPreviewProvider
          .overrideWith((ref) => GroupPreviewNotifier(open: (_) => throw '')),
    ];
