import 'package:dio/dio.dart' show CancelToken;

import 'release_manifest.dart';

enum ApkInstallResult {
  /// 已交给系统安装器，之后由系统处理。
  installerOpened,

  /// 用户取消了下载。
  cancelled,

  /// 下载失败，可重试或用浏览器下载。
  downloadFailed,

  /// 大小或 SHA-256 与清单不符，文件已删除，没有安装。
  verifyFailed,

  /// 校验通过但打不开系统安装器。
  openFailed,
}

/// 安卓应用内升级（方案 4.4）：下载 APK，核对大小和 SHA-256，再打开系统安装器。
class AndroidApkInstaller {
  const AndroidApkInstaller();

  /// [release] 必须来自 verifyReleaseManifest。[onProgress] 是 0 到 1 的下载进度。
  /// 除 [ApkInstallResult.installerOpened]、[ApkInstallResult.openFailed] 外，
  /// 返回前都要删掉已下载的内容。不抛异常。
  ///
  /// 现在不下载，返回 downloadFailed，U2 填写。
  Future<ApkInstallResult> downloadAndInstall(
    ReleaseInfo release, {
    void Function(double progress)? onProgress,
    CancelToken? cancelToken,
  }) async =>
      ApkInstallResult.downloadFailed;
}
