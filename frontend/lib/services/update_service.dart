import 'dart:io';

import 'package:dio/dio.dart';
import 'package:hive/hive.dart';

import '../config/app_config.dart';
import '../utils/debug_log_buffer.dart';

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

class UpdateService {
  final _logger = createLogger();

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
        storeUrl: _storeUrl(upgrade),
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

  String? _storeUrl(Map upgrade) {
    if (!Platform.isAndroid && !Platform.isIOS) return null;
    if (Platform.isIOS) {
      final url = (upgrade['app_store_url'] as String?)?.trim();
      return (url == null || url.isEmpty) ? AppConfig.appStoreUrl : url;
    }
    final url = (upgrade['play_store_url'] as String?)?.trim();
    return (url == null || url.isEmpty) ? AppConfig.playStoreUrl : url;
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
