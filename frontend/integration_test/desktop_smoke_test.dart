// 桌面冒烟：注册、首页各标签、收发文字、发图片和文件、播放语音。
//
// 会在后端注册两个新账号，只能对着本机测试后端跑。先把 AppConfig.currentEnvironment
// 临时改成 development（不要提交），再执行：
//   flutter test integration_test/desktop_smoke_test.dart -d macos
//
// 系统的选择框自动化点不到，图片和文件的选择用假实现代替，之后的加密、上传、发送是真的。
// 截图写到沙盒容器的临时目录，路径会打印出来。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/main.dart';
import 'package:bat_talk/services/audio_service.dart';
import 'package:bat_talk/services/e2ee/message_codec_v3.dart';
import 'package:bat_talk/services/friend_service.dart';
import 'package:bat_talk/services/local_store.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/ui/screens/auth/login_screen.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/widgets/sonar/sonar_bottom_nav.dart';
import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart' hide Headers;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show MethodChannel, rootBundle;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
// 只用来替换系统选择框，随 image_picker 一起装
// ignore: depend_on_referenced_packages
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:integration_test/integration_test.dart';
import 'package:intl/date_symbol_data_local.dart';

const _password = 'smoke-Test-2026';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('注册、首页、收发文字、图片、文件、语音播放', (tester) async {
    // 本机有程序在用辅助功能接口时，macOS 会在中途要求 App 开启语义，Flutter 为此一直持有
    // 一个 SemanticsHandle，测试框架会当成泄漏报错。这里不响应系统的要求
    tester.platformDispatcher.semanticsEnabledTestValue = false;
    addTearDown(tester.platformDispatcher.clearSemanticsEnabledTestValue);
    if (AppConfig.isProduction) {
      fail('当前是正式环境，这个测试会注册账号，只能连本机测试后端');
    }
    // 原生桥（NativeBridge.swift）实现之前没有这个通道，聊天页进出时的调用会抛
    // MissingPluginException，未捕获的异常会让测试失败
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('secure_chat/push'), (_) async => null);

    final dir = await Directory.systemTemp.createTemp('desktop_smoke_');
    debugPrint('冒烟输出目录: ${dir.path}');
    // 数据放临时目录，不动本机已登录的账号
    Hive.init('${dir.path}/hive');
    await LocalStore.init();
    for (final box in [
      AppConfig.userBox,
      AppConfig.settingsBox,
      AppConfig.keysBox,
      AppConfig.sessionsBox,
    ]) {
      await LocalStore.openBox(box);
    }
    await initializeDateFormatting('en_US', null);

    final stamp = DateTime.now().millisecondsSinceEpoch.toString();
    final phoneTail = stamp.substring(stamp.length - 9);
    final username = 'smoke$phoneTail';

    await tester.pumpWidget(const ProviderScope(child: SecureChatApp()));

    // 登录页、注册
    await _waitFor(tester, find.byType(LoginScreen));
    await _pumpFor(tester, const Duration(seconds: 1));
    await _shot(tester, dir, '01_login');
    await _tap(tester, find.text('Register Now'));
    await tester.enterText(_field(Icons.phone_outlined), '2$phoneTail');
    await _tap(tester, find.byType(Checkbox));
    await _tap(tester, find.text('Next'));
    await _waitFor(tester, _field(Icons.calculate_outlined));
    final problem = tester
        .widgetList<Text>(find.byType(Text))
        .map((t) => t.textSpan?.toPlainText() ?? t.data ?? '')
        .firstWhere((s) => s.contains('= ?'));
    await tester.enterText(_field(Icons.calculate_outlined), '${_solve(problem)}');
    await tester.enterText(_field(Icons.person_outline), username);
    await tester.enterText(_field(Icons.lock_outline).first, _password);
    await tester.enterText(_field(Icons.lock_outline).last, _password);
    await _shot(tester, dir, '02_register');
    await _tap(tester, find.widgetWithText(ElevatedButton, 'Register'));
    await _waitFor(tester, find.byType(HomeScreen));

    // 首页各标签
    for (final tab in ['Friends', 'Groups', 'Me', 'Messages']) {
      await _tap(
          tester,
          find.descendant(
              of: find.byType(SonarBottomNav), matching: find.text(tab)));
      await _pumpFor(tester, const Duration(seconds: 1));
      await _shot(tester, dir, '03_tab_${tab.toLowerCase()}');
    }

    // 对方账号：直接调接口注册，自己持有私钥
    final myId = SignalProtocolService().currentUserId!;
    final peer = await _Peer.register('3$phoneTail', 'peer$phoneTail');
    await peer.post('/friends/request', {'friend_username': username});
    await FriendService().acceptFriendRequest(peer.userId);

    unawaited(navigatorKey.currentState!.push(MaterialPageRoute(
        builder: (_) => ChatScreen(
            contactId: peer.userId, contactName: 'peer$phoneTail'))));
    await _waitFor(tester, find.byType(ChatScreen));
    await _pumpFor(tester, const Duration(seconds: 1));

    // 发文字，对方用自己的私钥解开
    final outgoing = 'hello from mac $stamp';
    await tester.enterText(
        find.descendant(
            of: find.byType(ChatScreen), matching: find.byType(TextField)),
        outgoing);
    await tester.pump(const Duration(milliseconds: 300));
    await _tap(tester, find.byIcon(Icons.arrow_upward_rounded));
    final sent = await _waitForMessage(tester, peer, AppConfig.messageTypeText);
    expect(await peer.decrypt(sent, myId), outgoing);

    // 收文字，走 WebSocket
    final incoming = 'reply from peer $stamp';
    await peer.sendText(incoming, myId);
    await _waitFor(tester, find.textContaining(incoming, findRichText: true));
    // 新会话的第一条发出后聊天页会重新打开一次，等转场结束
    await _pumpFor(tester, const Duration(seconds: 2));
    await _shot(tester, dir, '04_chat_text');

    // 图片
    final icon = await rootBundle.load('assets/icon/bat-talk.png');
    final image = File('${dir.path}/photo.png')
      ..writeAsBytesSync(icon.buffer.asUint8List());
    ImagePickerPlatform.instance = _FakeImagePicker(image.path);
    await _attach(tester, 'Choose from Gallery');
    await _waitForMessage(tester, peer, AppConfig.messageTypeImage);

    // 文件
    final file = File('${dir.path}/note.txt')..writeAsStringSync(outgoing);
    FilePicker.platform = _FakeFilePicker(file.path);
    await _attach(tester, 'File');
    await _waitForMessage(tester, peer, AppConfig.messageTypeFile);
    await _waitFor(tester, find.textContaining('note.txt'));
    await _pumpFor(tester, const Duration(seconds: 2));
    await _shot(tester, dir, '05_chat_attachments');

    // 语音播放：上传一段 1 秒的 WAV，走下载、解密、播放
    final wav = File('${dir.path}/voice.wav')..writeAsBytesSync(_toneWav());
    final uploaded = await MessageService()
        .uploadEncryptedFile(XFile(wav.path, name: 'voice.wav'), isVoice: true);
    final stopped = AudioService()
        .playStateStream
        .firstWhere((s) => s.url == 'smoke-voice' && !s.isPlaying);
    final watch = Stopwatch()..start();
    await AudioService().playVoice(uploaded['url'] as String,
        playKey: 'smoke-voice',
        fileKey: uploaded['file_key'] as String,
        fileIv: uploaded['file_iv'] as String,
        name: 'voice.wav');
    await stopped.timeout(const Duration(seconds: 15));
    // 出错时会立刻报停止，放完才会超过音频时长
    expect(watch.elapsedMilliseconds, greaterThan(900));
  }, timeout: const Timeout(Duration(minutes: 3)));
}

// ============= 界面 =============

/// 登录页的输入框只有图标可以区分，提示语会随登录、注册变。
Finder _field(IconData icon) =>
    find.ancestor(of: find.byIcon(icon), matching: find.byType(TextField));

/// 页面上有一直在动的动画，不能用 pumpAndSettle。
Future<void> _pumpFor(WidgetTester tester, Duration duration) async {
  final end = DateTime.now().add(duration);
  while (DateTime.now().isBefore(end)) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _waitFor(WidgetTester tester, Finder finder) async {
  final end = DateTime.now().add(const Duration(seconds: 20));
  while (finder.evaluate().isEmpty) {
    if (DateTime.now().isAfter(end)) {
      final texts = tester.widgetList<Text>(find.byType(Text));
      fail('等不到 $finder，页面文字: ${texts.map((t) => t.data).toList()}');
    }
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await _waitFor(tester, finder);
  await tester.ensureVisible(finder.first);
  await tester.pump(const Duration(milliseconds: 100));
  await tester.tap(finder.first);
  await _pumpFor(tester, const Duration(milliseconds: 400));
}

Future<void> _attach(WidgetTester tester, String option) async {
  await _tap(tester, find.byIcon(Icons.attach_file_rounded));
  await _tap(tester, find.text(option));
}

Future<void> _shot(WidgetTester tester, Directory dir, String name) async {
  final view = tester.binding.renderViews.first;
  // ignore: invalid_use_of_protected_member
  final layer = view.layer! as OffsetLayer;
  final image = await layer.toImage(view.paintBounds);
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  await File('${dir.path}/$name.png').writeAsBytes(png!.buffer.asUint8List());
}

Future<Map<String, dynamic>> _waitForMessage(
    WidgetTester tester, _Peer peer, int type) async {
  final end = DateTime.now().add(const Duration(seconds: 20));
  while (DateTime.now().isBefore(end)) {
    for (final message in await peer.history()) {
      if (message['message_type'] == type) return message;
    }
    await _pumpFor(tester, const Duration(milliseconds: 500));
  }
  fail('对方没有收到类型 $type 的消息');
}

// ============= 对方账号 =============

int _solve(String problem) {
  final match = RegExp(r'(\d+)\s*([^\d\s])\s*(\d+)\s*=').firstMatch(problem)!;
  final a = int.parse(match[1]!), b = int.parse(match[3]!);
  return switch (match[2]) {
    '+' => a + b,
    '-' || '−' => a - b,
    '×' || '*' => a * b,
    '÷' || '/' => a ~/ b,
    _ => fail('不认识的题目: $problem'),
  };
}

class _Peer {
  _Peer._(this._dio, this.userId, this._keyPair, this._publicKey);

  final Dio _dio;
  final int userId;
  final SimpleKeyPair _keyPair;
  final List<int> _publicKey;

  static Future<_Peer> register(String localPhone, String username) async {
    final dio = Dio(BaseOptions(baseUrl: AppConfig.apiUrl));
    final phone = '+1$localPhone';
    final challenge = await _data(dio.post('/auth/math-challenge',
        data: {'phone_number': phone, 'scene': 'register'}));
    final login = await _data(dio.post('/auth/verify-sms', data: {
      'phone_number': phone,
      'username': username,
      'answer': _solve(challenge['problem'] as String),
      'math_token': challenge['math_token'],
      'password': _password,
    }));
    dio.options.headers['Authorization'] = 'Bearer ${login['token']}';
    final keyPair = await X25519().newKeyPair();
    final publicKey = (await keyPair.extractPublicKey()).bytes;
    final peer = _Peer._(dio, login['user_id'] as int, keyPair, publicKey);
    await peer.post('/keys/identity', {
      'device_id': AppConfig.defaultDeviceId,
      'registration_id': 1,
      'identity_key': base64Encode(publicKey),
      'expected_fingerprint': '',
    });
    return peer;
  }

  static Future<Map<String, dynamic>> _data(
      Future<Response<dynamic>> request) async {
    final body = (await request).data as Map;
    if (body['code'] != 200) fail('接口失败: ${body['msg']}');
    final data = body['data'];
    return data is Map ? Map<String, dynamic>.from(data) : {};
  }

  Future<Map<String, dynamic>> post(String path, Map<String, dynamic> data) =>
      _data(_dio.post(path, data: data));

  Future<List<Map<String, dynamic>>> history() async {
    final conversations = await MessageService().getConversations();
    if (conversations.isEmpty) return [];
    final data = await _data(_dio.get('/messages/history', queryParameters: {
      'conversation_id': conversations.first.id,
      'limit': 20,
    }));
    return [
      for (final m in data['messages'] as List? ?? [])
        Map<String, dynamic>.from(m as Map),
    ];
  }

  /// 独立按协议推导会话密钥，不用 App 里的缓存。
  Future<({Uint8List key, String fingerprint})> _session(int userId) async {
    final data = await post('/keys/identity/lookup', {
      'user_ids': [userId],
    });
    final item = (data['keys'] as List).single as Map;
    final shared = await X25519().sharedSecretKey(
      keyPair: _keyPair,
      remotePublicKey: SimplePublicKey(
          base64Decode(item['identity_key'] as String),
          type: KeyPairType.x25519),
    );
    final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: shared,
      nonce: const [],
      info: utf8.encode('SecureChat-SessionKey-v1'),
    );
    return (
      key: Uint8List.fromList(await key.extractBytes()),
      fingerprint: item['fingerprint'] as String,
    );
  }

  String get _fingerprint =>
      SignalProtocolService().computeKeyFingerprint(_publicKey);

  Future<String> decrypt(Map<String, dynamic> message, int senderId) async {
    final session = await _session(senderId);
    final content = message['encrypted_content'] as String;
    final json = jsonDecode(utf8.decode(base64Decode(content))) as Map;
    if (json['v'] == 2) {
      // 现在发送的还是 v2（见 e2ee_flags.dart）
      final sealed = base64Decode(json['ciphertext'] as String);
      final clear = await AesGcm.with256bits(nonceLength: 16).decrypt(
        SecretBox(
          sealed.sublist(0, sealed.length - 16),
          nonce: base64Decode(json['iv'] as String),
          mac: Mac(sealed.sublist(sealed.length - 16)),
        ),
        secretKey: SecretKey(session.key),
      );
      return utf8.decode(clear);
    }
    final clear = await decryptPrivateV3(
      envelope: parsePrivateV3(content),
      sessionKey: session.key,
      expectedSenderId: senderId,
      myUserId: userId,
      peerUserId: senderId,
      expectedMessageType: message['message_type'] as int,
      expectedSenderFingerprint: session.fingerprint,
      expectedRecipientFingerprint: _fingerprint,
    );
    return clear.plaintext;
  }

  Future<void> sendText(String text, int recipientId) async {
    final session = await _session(recipientId);
    await post('/messages/send', {
      'recipient_user_id': recipientId,
      'recipient_device_id': AppConfig.defaultDeviceId,
      'encrypted_content': await encryptPrivateV3(
        plaintext: text,
        sessionKey: session.key,
        senderId: userId,
        recipientId: recipientId,
        messageType: AppConfig.messageTypeText,
        mid: newMessageId(),
        senderFingerprint: _fingerprint,
        recipientFingerprint: session.fingerprint,
      ),
      'message_type': AppConfig.messageTypeText,
      'is_prekey_message': false,
    });
  }
}

// ============= 系统选择框和音频 =============

class _FakeImagePicker extends ImagePickerPlatform {
  _FakeImagePicker(this.path);
  final String path;

  @override
  Future<XFile?> getImageFromSource({
    required ImageSource source,
    ImagePickerOptions options = const ImagePickerOptions(),
  }) async =>
      XFile(path);
}

class _FakeFilePicker extends FilePicker {
  _FakeFilePicker(this.path);
  final String path;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async =>
      FilePickerResult([
        PlatformFile(
            path: path,
            name: path.split('/').last,
            size: File(path).lengthSync()),
      ]);
}

/// 1 秒、很轻的 440Hz 单声道 WAV。
Uint8List _toneWav() {
  const rate = 16000;
  final wav = ByteData(44 + rate * 2);
  void ascii(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      wav.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  wav.setUint32(4, 36 + rate * 2, Endian.little);
  ascii(8, 'WAVEfmt ');
  wav.setUint32(16, 16, Endian.little);
  wav.setUint16(20, 1, Endian.little);
  wav.setUint16(22, 1, Endian.little);
  wav.setUint32(24, rate, Endian.little);
  wav.setUint32(28, rate * 2, Endian.little);
  wav.setUint16(32, 2, Endian.little);
  wav.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  wav.setUint32(40, rate * 2, Endian.little);
  for (var i = 0; i < rate; i++) {
    wav.setInt16(
        44 + i * 2, (sin(2 * pi * 440 * i / rate) * 600).toInt(), Endian.little);
  }
  return wav.buffer.asUint8List();
}
