import '../../config/app_config.dart';

// 发版工具 tool/release_sign.dart 用 `dart run` 引用本文件，这里不能引入 Flutter 的包。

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

  /// 更新说明，键是语言代码（zh、en），每项一条。
  final Map<String, List<String>> notes;

  /// 下载地址由客户端拼，清单里没有地址字段。
  Uri? get downloadUri =>
      file == null ? null : Uri.parse('${AppConfig.releaseBaseUrl}/dl/$file');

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
///
/// 现在一律抛错（等于没有新版），U1 填写。
Future<ReleaseInfo> verifyReleaseManifest({
  required List<int> manifestBytes,
  required List<int> signatureBytes,
  required ReleasePlatform platform,
  String publicKeyBase64 = AppConfig.releaseManifestPublicKey,
}) async {
  throw const ReleaseManifestException('清单校验还没有实现');
}

/// 第 5 步：[release] 的构建号大于 [currentVersion]（如 1.9.0+15）的构建号。
/// [currentVersion] 解析不了时返回 false。现在一律返回 false，U1 填写。
bool isNewerRelease(
  ReleaseInfo release, {
  String currentVersion = AppConfig.appVersion,
}) =>
    false;
