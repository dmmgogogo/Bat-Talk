// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import '../../config/app_config.dart';

// 发版工具 tool/release_sign.dart 用 `dart run` 引用本文件，这里不能引入 Flutter 的包。

/// 清单和安装包的来源。发布版只有 [AppConfig] 里写死的值。
///
/// 仅调试版可以用 `--dart-define` 换成本机的假下载站和测试公钥，用来实测升级：
/// `DEBUG_RELEASE_BASE_URL`（https，或指向本机回环地址的 http）、
/// `DEBUG_RELEASE_PUBLIC_KEY`。两项都是编译期常量，发布版和 profile 版里不存在。
class ReleaseSource {
  ReleaseSource._();

  static const bool _debugBuild = !bool.fromEnvironment('dart.vm.product') &&
      !bool.fromEnvironment('dart.vm.profile');
  static const String _debugBaseUrl =
      _debugBuild ? String.fromEnvironment('DEBUG_RELEASE_BASE_URL') : '';
  static const String _debugPublicKey =
      _debugBuild ? String.fromEnvironment('DEBUG_RELEASE_PUBLIC_KEY') : '';

  /// 末尾不带斜杠。
  static const String baseUrl =
      _debugBaseUrl == '' ? AppConfig.releaseBaseUrl : _debugBaseUrl;

  static const List<String> publicKeys = _debugPublicKey == ''
      ? AppConfig.releaseManifestPublicKeys
      : [_debugPublicKey];

  static Uri get manifestUri => Uri.parse('$baseUrl/releases/latest.json');
  static Uri get signatureUri => Uri.parse('$baseUrl/releases/latest.json.sig');

  /// 测试里设为 true 可以连本机的 http 服务，用完还原。发布版里不起作用。
  static bool debugAllowLoopback = false;

  /// 只允许 https。唯一的例外是调试版连本机回环地址。
  static bool isAllowed(Uri uri) =>
      uri.host.isNotEmpty &&
      (uri.isScheme('https') ||
          (_debugBuild &&
              (_debugBaseUrl != '' || debugAllowLoopback) &&
              uri.isScheme('http') &&
              uri.host == '127.0.0.1'));
}

/// 清单里的平台条目名，与 JSON 的键相同（用 [name]）。
enum ReleasePlatform { android, macos, ios }

/// 清单或签名没有通过校验。[reason] 只进日志。
class ReleaseManifestException implements Exception {
  const ReleaseManifestException(this.reason);

  final String reason;

  @override
  String toString() => 'ReleaseManifestException: $reason';
}

/// 一个平台的可安装版本，字段都已通过校验。
class ReleaseInfo {
  const ReleaseInfo({
    required this.platform,
    required this.version,
    required this.buildNumber,
    this.file,
    this.size,
    this.sha256,
    this.minBuild,
    this.notes = const {},
  });

  final ReleasePlatform platform;

  /// 完整版本，如 1.10.0+20。
  final String version;

  /// `+` 后的整数，新旧只比它。
  final int buildNumber;

  /// 安装包的文件名、字节数、SHA-256（小写十六进制）。iOS 没有，均为 null；
  /// 安卓和 macOS 一定有。
  final String? file;
  final int? size;
  final String? sha256;

  /// 构建号低于它的必须升级，没有为 null。不大于 [buildNumber]。
  final int? minBuild;

  /// 更新说明，键是语言代码（zh、en），每项一条。
  final Map<String, List<String>> notes;

  /// 下载地址由客户端拼，清单里没有地址字段。
  Uri? get downloadUri =>
      file == null ? null : Uri.parse('${ReleaseSource.baseUrl}/dl/$file');

  /// [languageCode] 没有对应的说明（如日文）时用英文。
  List<String> notesFor(String languageCode) =>
      notes[languageCode] ?? notes['en'] ?? const [];
}

/// 清单和签名文件各自的大小上限，超过就不再往下读。
const int releaseManifestMaxBytes = 64 * 1024;

/// 按方案 4.2 第 1 到 4 步校验清单并取出 [platform] 的条目。
///
/// [manifestBytes] 必须是下载到的原始字节，签名对它计算，不能重新序列化。
/// [signatureBytes] 是 latest.json.sig 的内容（Base64 一行，允许末尾换行）。
/// 任何一步不过都抛 [ReleaseManifestException]，包括没有本平台的条目。
/// 新旧由 [isNewerRelease] 判断，不在这里。
Future<ReleaseInfo> verifyReleaseManifest({
  required List<int> manifestBytes,
  required List<int> signatureBytes,
  required ReleasePlatform platform,
  List<String> publicKeys = AppConfig.releaseManifestPublicKeys,
}) async {
  if (manifestBytes.length > releaseManifestMaxBytes ||
      signatureBytes.length > releaseManifestMaxBytes) {
    throw const ReleaseManifestException('文件超过大小上限');
  }
  // 先验签，通过之前不解析清单的任何内容
  if (!await _signatureValid(manifestBytes, signatureBytes, publicKeys)) {
    throw const ReleaseManifestException('签名不正确');
  }
  final Object? root;
  try {
    root = jsonDecode(utf8.decode(manifestBytes));
  } on FormatException {
    throw const ReleaseManifestException('不是 UTF-8 的 JSON');
  }
  if (root is! Map<String, dynamic> || root['schema'] != 1) {
    throw const ReleaseManifestException('schema 不是 1');
  }
  final platforms = root['platforms'];
  _checkMinBuilds(platforms);
  final entry = platforms is Map ? platforms[platform.name] : null;
  if (entry is! Map) {
    throw ReleaseManifestException('没有 ${platform.name} 的条目');
  }
  final version = entry['version'];
  final build = version is String ? _buildNumberOf(version) : null;
  if (version is! String || build == null) {
    throw const ReleaseManifestException('version 格式不对');
  }
  final minBuild = entry['min_build'] as int?; // _checkMinBuilds 已核对
  final notes = _parseNotes(root['notes']);
  if (platform == ReleasePlatform.ios) {
    return ReleaseInfo(
        platform: platform,
        version: version,
        buildNumber: build,
        minBuild: minBuild,
        notes: notes);
  }

  final file = entry['file'];
  final suffix = platform == ReleasePlatform.android ? '.apk' : '.dmg';
  if (file is! String || !_filePattern.hasMatch(file) || !file.endsWith(suffix)) {
    throw const ReleaseManifestException('file 格式不对');
  }
  final size = entry['size'];
  if (size is! int || size < _minPackageBytes || size > _maxPackageBytes) {
    throw const ReleaseManifestException('size 超出范围');
  }
  final sha256 = entry['sha256'];
  if (sha256 is! String || !_sha256Pattern.hasMatch(sha256)) {
    throw const ReleaseManifestException('sha256 格式不对');
  }
  return ReleaseInfo(
    platform: platform,
    version: version,
    buildNumber: build,
    file: file,
    size: size,
    sha256: sha256.toLowerCase(),
    minBuild: minBuild,
    notes: notes,
  );
}

/// 第 5 步：[release] 的构建号大于 [currentVersion]（如 1.9.0+15）的构建号。
/// [currentVersion] 解析不了时返回 false。
bool isNewerRelease(
  ReleaseInfo release, {
  String currentVersion = AppConfig.appVersion,
}) {
  final current = _buildNumberOf(currentVersion);
  return current != null && release.buildNumber > current;
}

/// 是否必须升级才能继续用：本机构建号小于清单的 min_build。强制升级只认这一处，
/// 服务器的 /api/health 说了不算。
bool isForcedRelease(
  ReleaseInfo release, {
  String currentVersion = AppConfig.appVersion,
}) {
  final current = _buildNumberOf(currentVersion);
  final minBuild = release.minBuild;
  return current != null && minBuild != null && current < minBuild;
}

/// 任何一个平台的 min_build 不合格，整份清单都作废。
void _checkMinBuilds(Object? platforms) {
  if (platforms is! Map) return;
  for (final entry in platforms.values) {
    if (entry is! Map || !entry.containsKey('min_build')) continue;
    final minBuild = entry['min_build'];
    final version = entry['version'];
    final build = version is String ? _buildNumberOf(version) : null;
    if (minBuild is! int || minBuild < 1 || build == null || minBuild > build) {
      throw const ReleaseManifestException('min_build 不合格');
    }
  }
}

const int _minPackageBytes = 1024 * 1024;
const int _maxPackageBytes = 300 * 1024 * 1024;

final RegExp _versionPattern =
    RegExp(r'^[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}\+([0-9]{1,9})$');
final RegExp _filePattern =
    RegExp(r'^BatTalk-[0-9]+\.[0-9]+\.[0-9]+-[0-9]+\.(apk|dmg)$');
final RegExp _sha256Pattern = RegExp(r'^[0-9a-fA-F]{64}$');

int? _buildNumberOf(String version) {
  final match = _versionPattern.firstMatch(version);
  return match == null ? null : int.parse(match.group(1)!);
}

/// 任一把公钥验过即可。
Future<bool> _signatureValid(List<int> message, List<int> signatureBytes,
    List<String> publicKeys) async {
  for (final key in publicKeys) {
    try {
      final signature = base64Decode(ascii.decode(signatureBytes).trimRight());
      final publicKey = base64Decode(key);
      if (signature.length != 64 || publicKey.length != 32) continue;
      final valid = await Ed25519().verify(
        message,
        signature: Signature(
          signature,
          publicKey: SimplePublicKey(publicKey, type: KeyPairType.ed25519),
        ),
      );
      if (valid) return true;
    } catch (_) {
      // 签名或公钥的格式不对，与验签不过同样处理
    }
  }
  return false;
}

/// 更新说明只用于显示，格式不对的部分略过，不影响升级。
Map<String, List<String>> _parseNotes(Object? raw) => {
      if (raw is Map)
        for (final entry in raw.entries)
          if (entry.key is String && entry.value is List)
            entry.key as String: [...(entry.value as List).whereType<String>()],
    };
