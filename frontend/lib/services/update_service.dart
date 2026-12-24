// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

import '../config/app_config.dart';
import '../utils/debug_log_buffer.dart';
import 'update/release_manifest.dart';

/// 一次检查的结果。能信的只有签名清单；/api/health 的最低版本只用来提醒用户
/// 「可能有新版，但清单核对不了」。
class UpdateStatus {
  const UpdateStatus({
    this.latest,
    this.force = false,
    this.belowMinimum = false,
    this.checkFailed = false,
    this.storeUrl,
  });

  /// 清单里比本机新的版本，没有为 null。
  final ReleaseInfo? latest;

  /// 必须升级才能继续用，只由清单的 min_build 决定，这时 [latest] 一定不为 null。
  final bool force;

  /// 服务器说本机低于最低版本。没有签名，不能单独造成强制升级。
  final bool belowMinimum;

  /// 清单取不到、验签不过或比见过的旧，不能断定已是最新。
  final bool checkFailed;

  /// 用浏览器打开的升级地址（TestFlight 或下载站），macOS 为 null。
  final String? storeUrl;

  /// 要不要提示用户。清单核对过没有新版时，不理会服务器的说法。
  bool get available => latest != null || (belowMinimum && checkFailed);

  /// 更新说明，每项一条，没有时为空。
  List<String> notesFor(String languageCode) =>
      latest?.notesFor(languageCode) ?? const [];
}

class UpdateService {
  UpdateService({
    @visibleForTesting Future<Uint8List> Function(Uri uri)? fetchManifestFile,
    @visibleForTesting Future<bool> Function()? belowMinimum,
    @visibleForTesting List<String>? publicKeys,
    @visibleForTesting this.healthTimeout = const Duration(seconds: 5),
    @visibleForTesting String currentVersion = AppConfig.appVersion,
  })  : _fetchFile = fetchManifestFile ?? fetchSmallFile,
        _belowMinimum = belowMinimum ?? fetchBelowMinimum,
        _publicKeys = publicKeys ?? ReleaseSource.publicKeys,
        _currentVersion = currentVersion;

  /// settingsBox 里记着验签通过、见过的最高构建号。
  static const String highestSeenKey = 'update_highest_seen_build';

  static final _logger = createLogger();
  final Future<Uint8List> Function(Uri uri) _fetchFile;
  final Future<bool> Function() _belowMinimum;
  final List<String> _publicKeys;
  final String _currentVersion;

  /// 问服务器最低版本的总时长上限，启动页要等它。
  final Duration healthTimeout;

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

  /// 查一次更新。不抛异常。清单最多等 [manifestTimeout]。
  Future<UpdateStatus> check(
      {Duration manifestTimeout = const Duration(seconds: 20)}) async {
    final below = _askBelowMinimum();
    var checkFailed = false;
    ReleaseInfo? latest;
    try {
      latest = await _checkManifest().timeout(manifestTimeout);
    } catch (e) {
      checkFailed = true;
      _logger.w('[Upgrade] 清单取不到或没有通过校验: $e');
    }
    return UpdateStatus(
      latest: latest,
      force: latest != null && isForcedRelease(latest, currentVersion: _currentVersion),
      belowMinimum: await below,
      checkFailed: checkFailed,
      storeUrl: _storeUrl(),
    );
  }

  /// 查不到或超过 [healthTimeout] 按不低于处理。
  Future<bool> _askBelowMinimum() async {
    try {
      return await _belowMinimum().timeout(healthTimeout);
    } catch (e) {
      _logger.w('[Upgrade] 没有查到最低版本: $e');
      return false;
    }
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
      publicKeys: _publicKeys,
    );
    _rejectReplay(release);
    final newer = isNewerRelease(release, currentVersion: _currentVersion);
    _logger.i('[Upgrade] 清单版本 ${release.version}, newer=$newer');
    return newer ? release : null;
  }

  /// 签名有效但比见过的旧，说明有人拿以前的清单来压住更新。
  static void _rejectReplay(ReleaseInfo release) {
    final box = Hive.box(AppConfig.settingsBox);
    final seen = box.get(highestSeenKey);
    if (seen is int && release.buildNumber < seen) {
      throw ReleaseManifestException('比见过的构建号 $seen 旧');
    }
    if (seen != release.buildNumber) {
      unawaited(box.put(highestSeenKey, release.buildNumber));
    }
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

  /// 本机是否低于 /api/health 给的最低版本。查不到时抛异常。
  @visibleForTesting
  static Future<bool> fetchBelowMinimum() async {
    final token = Hive.box(AppConfig.userBox).get('token');
    final dio = Dio(BaseOptions(
      baseUrl: AppConfig.baseUrl,
      connectTimeout: AppConfig.connectTimeout,
      receiveTimeout: AppConfig.receiveTimeout,
      headers: {
        'Content-Type': 'application/json',
        if (token != null && '$token'.isNotEmpty)
          'Authorization': 'Bearer $token',
      },
    ));
    final response = await dio.get('/api/health');
    final minVersion = minVersionFrom(response.data);
    final below = minVersion.isNotEmpty &&
        _compareVersion(AppConfig.appVersion, minVersion) < 0;
    _logger.i('[Upgrade] 服务器最低版本 "$minVersion", below=$below');
    return below;
  }

  /// 从 /api/health 的响应里取本平台的最低版本，没有时为空。
  @visibleForTesting
  static String minVersionFrom(Object? body) {
    final data = body is Map ? body['data'] : null;
    final upgrade = data is Map ? data['upgrade'] : null;
    final version =
        upgrade is Map ? upgrade['min_${platform?.name}_version'] : null;
    return version is String ? version.trim() : '';
  }

  /// 升级地址只用内置常量，不采用服务器下发的地址，避免被引到假的下载页
  static String? _storeUrl() {
    return switch (platform) {
      ReleasePlatform.ios => AppConfig.testFlightUrl,
      ReleasePlatform.android => '${AppConfig.releaseBaseUrl}/',
      _ => null,
    };
  }

  static int _compareVersion(String current, String target) {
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

  static List<int> _parseVersion(String version) {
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
