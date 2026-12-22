import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

import '../config/app_config.dart';
import '../utils/debug_log_buffer.dart';
import 'update/release_manifest.dart';

class UpgradeCheckResult {
  final bool updateAvailable;
  final bool forceUpgrade;
  final String? message;
  final String? storeUrl;
  final String? minRequiredVersion;

  const UpgradeCheckResult({
    required this.updateAvailable,
    required this.forceUpgrade,
    this.message,
    this.storeUrl,
    this.minRequiredVersion,
  });
}

/// 合并最低版本（/api/health）和版本清单两个来源的检查结果。
class UpdateStatus {
  const UpdateStatus({
    this.force = false,
    this.belowMinimum = false,
    this.latest,
    this.message,
    this.storeUrl,
    this.minVersion,
    this.manifestFailed = false,
  });

  /// 必须升级才能继续用：低于最低版本，且服务器要求强制。
  final bool force;

  /// 低于服务器给的最低版本。
  final bool belowMinimum;

  /// 清单里比本机新的版本，没有为 null。
  final ReleaseInfo? latest;

  /// 服务器给的提示文字，可能为空。
  final String? message;

  /// 用浏览器打开的升级地址（TestFlight 或下载站），macOS 为 null。
  final String? storeUrl;

  /// 服务器给的最低版本，没有为 null。
  final String? minVersion;

  /// 没有取到清单（断网、超时、服务器出错），不能断定已是最新。
  /// 取到了但校验不过不算在内，那按没有新版处理。
  final bool manifestFailed;

  bool get available => belowMinimum || latest != null;

  /// 更新说明，每项一条，没有时为空。
  List<String> notesFor(String languageCode) =>
      latest?.notesFor(languageCode) ?? const [];
}

class UpdateService {
  UpdateService({
    @visibleForTesting Future<Uint8List> Function(Uri uri)? fetchManifestFile,
    @visibleForTesting Future<UpgradeCheckResult> Function()? minimumCheck,
  })  : _fetchFile = fetchManifestFile ?? fetchSmallFile,
        _minimumCheck = minimumCheck;

  final _logger = createLogger();
  final Future<Uint8List> Function(Uri uri) _fetchFile;
  final Future<UpgradeCheckResult> Function()? _minimumCheck;

  /// 本机对应的清单条目，没有对应的平台为 null。
  /// 用 defaultTargetPlatform 的原因见 DesktopLayout.enabled。
  static ReleasePlatform? get platform => kIsWeb
      ? null
      : switch (defaultTargetPlatform) {
          TargetPlatform.android => ReleasePlatform.android,
          TargetPlatform.iOS => ReleasePlatform.ios,
          TargetPlatform.macOS => ReleasePlatform.macos,
          _ => null,
        };

  /// 查一次更新，合并最低版本和版本清单。不抛异常，查不到按没有新版处理。
  /// 清单最多等 [manifestTimeout]。
  Future<UpdateStatus> check(
      {Duration manifestTimeout = const Duration(seconds: 20)}) async {
    final minimum = (_minimumCheck ?? checkForceUpgrade)();
    var manifestFailed = false;
    ReleaseInfo? latest;
    try {
      latest = await _checkManifest().timeout(manifestTimeout);
    } on ReleaseManifestException catch (e) {
      _logger.w('[Upgrade] 清单没有通过校验，按没有新版处理: ${e.reason}');
    } catch (e) {
      manifestFailed = true;
      _logger.w('[Upgrade] 没有取到版本清单: $e');
    }
    final result = await minimum;
    return UpdateStatus(
      force: result.forceUpgrade,
      belowMinimum: result.updateAvailable,
      latest: latest,
      message: result.message,
      storeUrl: _storeUrl(),
      minVersion: result.minRequiredVersion,
      manifestFailed: manifestFailed,
    );
  }

  /// 清单里比本机新的版本，没有为 null。
  Future<ReleaseInfo?> _checkManifest() async {
    final target = platform;
    if (target == null) return null;
    final files = await Future.wait([
      _fetchFile(ReleaseSource.manifestUri),
      _fetchFile(ReleaseSource.signatureUri),
    ]);
    final release = await verifyReleaseManifest(
      manifestBytes: files[0],
      signatureBytes: files[1],
      platform: target,
      publicKeyBase64: ReleaseSource.publicKeyBase64,
    );
    final newer = isNewerRelease(release);
    _logger.i('[Upgrade] 清单版本 ${release.version}, newer=$newer');
    return newer ? release : null;
  }

  /// 取清单或签名文件：不跟随重定向，超过 [releaseManifestMaxBytes] 就断开。
  @visibleForTesting
  static Future<Uint8List> fetchSmallFile(Uri uri) async {
    if (!ReleaseSource.isAllowed(uri)) {
      throw const ReleaseManifestException('地址不是 https');
    }
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 10),
    ));
    try {
      final response = await dio.getUri<ResponseBody>(
        uri,
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: false,
          validateStatus: (status) => status == 200,
        ),
      );
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.data!.stream) {
        bytes.add(chunk);
        if (bytes.length > releaseManifestMaxBytes) {
          throw const ReleaseManifestException('文件超过大小上限');
        }
      }
      return bytes.takeBytes();
    } finally {
      dio.close(force: true);
    }
  }

  Future<UpgradeCheckResult> checkForceUpgrade() async {
    try {
      _logger.i('[Upgrade] 检查更新: ${AppConfig.baseUrl}/api/health');
      final box = Hive.box(AppConfig.userBox);
      final token = box.get('token');
      final headers = <String, dynamic>{'Content-Type': 'application/json'};
      if (token != null && token.toString().isNotEmpty) {
        headers['Authorization'] = 'Bearer $token';
      }
      final dio = Dio(BaseOptions(
        baseUrl: AppConfig.baseUrl,
        connectTimeout: AppConfig.connectTimeout,
        receiveTimeout: AppConfig.receiveTimeout,
        headers: headers,
      ));
      final response = await dio.get('/api/health');
      _logger.i('[Upgrade] health 响应: ${response.statusCode}');
      if (response.data is! Map) {
        _logger.w('[Upgrade] health 响应格式异常: ${response.data}');
        return const UpgradeCheckResult(
          updateAvailable: false,
          forceUpgrade: false,
        );
      }
      final root = response.data as Map;
      final businessCode = root['code'];
      if (businessCode == 401) {
        _logger.w('[Upgrade] health 返回未授权，请后端放行 /api/health');
        return const UpgradeCheckResult(
          updateAvailable: false,
          forceUpgrade: false,
        );
      }
      final payload = root['data'];
      if (payload is! Map) {
        _logger.w('[Upgrade] health.data 缺失: ${response.data}');
        return const UpgradeCheckResult(
          updateAvailable: false,
          forceUpgrade: false,
        );
      }
      final upgrade = payload['upgrade'];
      if (upgrade is! Map) {
        _logger.w('[Upgrade] upgrade 配置缺失: ${response.data}');
        return const UpgradeCheckResult(
          updateAvailable: false,
          forceUpgrade: false,
        );
      }

      final bool forceFlag = upgrade['force'] == true;
      final String minVersion = _currentMinVersion(upgrade);
      final bool versionTooLow = minVersion.isNotEmpty &&
          _compareVersion(AppConfig.appVersion, minVersion) < 0;
      final bool updateAvailable = versionTooLow;
      final bool forceUpgrade = forceFlag && updateAvailable;
      _logger.i(
          '[Upgrade] force=$forceFlag, current=${AppConfig.appVersion}, min=$minVersion, tooLow=$versionTooLow, updateAvailable=$updateAvailable, forceResult=$forceUpgrade');
      return UpgradeCheckResult(
        updateAvailable: updateAvailable,
        forceUpgrade: forceUpgrade,
        message: (upgrade['message'] as String?)?.trim(),
        storeUrl: _storeUrl(),
        minRequiredVersion: minVersion.isEmpty ? null : minVersion,
      );
    } catch (e) {
      // 检查失败不阻塞业务
      _logger.w('[Upgrade] 检查异常，跳过强更: $e');
      return const UpgradeCheckResult(
        updateAvailable: false,
        forceUpgrade: false,
      );
    }
  }

  String _currentMinVersion(Map upgrade) {
    final target = platform;
    if (target == null) return '';
    return (upgrade['min_${target.name}_version'] as String? ?? '').trim();
  }

  /// 升级地址只用内置常量，不采用服务器下发的地址，避免被引到假的下载页
  String? _storeUrl() {
    return switch (platform) {
      ReleasePlatform.ios => AppConfig.testFlightUrl,
      ReleasePlatform.android => '${AppConfig.releaseBaseUrl}/',
      _ => null,
    };
  }

  int _compareVersion(String current, String target) {
    final curr = _parseVersion(current);
    final tar = _parseVersion(target);
    final n = curr.length > tar.length ? curr.length : tar.length;
    for (int i = 0; i < n; i++) {
      final a = i < curr.length ? curr[i] : 0;
      final b = i < tar.length ? tar[i] : 0;
      if (a != b) return a.compareTo(b);
    }
    return 0;
  }

  List<int> _parseVersion(String version) {
    final mainAndBuild = version.split('+');
    final main = mainAndBuild[0];
    final build =
        mainAndBuild.length > 1 ? int.tryParse(mainAndBuild[1]) ?? 0 : 0;
    final parts = main
        .split('.')
        .map((e) => int.tryParse(e.trim()) ?? 0)
        .toList(growable: true);
    parts.add(build);
    return parts;
  }
}
