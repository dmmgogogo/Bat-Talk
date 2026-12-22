import 'dart:io';

import 'package:dio/dio.dart';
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

  bool get available => belowMinimum || latest != null;

  /// 更新说明，每项一条，没有时为空。
  List<String> notesFor(String languageCode) =>
      latest?.notesFor(languageCode) ?? const [];
}

class UpdateService {
  final _logger = createLogger();

  /// 查一次更新。不抛异常，查不到按没有新版处理。
  /// 现在只有最低版本一个来源，U1 加上版本清单和 macOS 的最低版本。
  Future<UpdateStatus> check() async {
    final result = await checkForceUpgrade();
    return UpdateStatus(
      force: result.forceUpgrade,
      belowMinimum: result.updateAvailable,
      message: result.message,
      storeUrl: result.storeUrl,
    );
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
    if (!Platform.isAndroid && !Platform.isIOS) return '';
    if (Platform.isIOS) {
      return (upgrade['min_ios_version'] as String? ?? '').trim();
    }
    return (upgrade['min_android_version'] as String? ?? '').trim();
  }

  /// 升级地址只用内置常量，不采用服务器下发的地址，避免被引到假的下载页
  String? _storeUrl() {
    if (!Platform.isAndroid && !Platform.isIOS) return null;
    return Platform.isIOS
        ? AppConfig.testFlightUrl
        : '${AppConfig.releaseBaseUrl}/';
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
