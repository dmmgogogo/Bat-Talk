// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart'
    show ChangeNotifier, visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';

import '../../utils/debug_log_buffer.dart';
import 'release_manifest.dart';

enum ApkInstallResult {
  /// 已交给系统安装器，之后由系统处理。
  installerOpened,

  /// 用户取消了下载。
  cancelled,

  /// 下载失败，可重试或用浏览器下载。
  downloadFailed,

  /// 大小、SHA-256 与清单不符，或包名、签名证书与本机应用不同。
  /// 文件已删除，没有安装。
  verifyFailed,

  /// 校验通过但打不开系统安装器。
  openFailed,
}

/// 正在进行的安卓下载，同时最多一份。放在弹窗外面：强制升级的弹窗被盖住后重弹，下载不停，
/// 新的弹窗接着显示进度。
class ApkDownload extends ChangeNotifier {
  ApkDownload._();

  static final ApkDownload instance = ApkDownload._();

  CancelToken? _cancel;
  int _percent = 0;
  ApkInstallResult? _result;

  bool get active => _cancel != null;
  int get percent => _percent;

  /// 最近一次的结果，没有结束时为 null。
  ApkInstallResult? get result => _result;

  /// 已经在下载时什么都不做。
  Future<void> start(AndroidApkInstaller installer, ReleaseInfo release) async {
    if (active) return;
    final cancel = _cancel = CancelToken();
    _percent = 0;
    _result = null;
    notifyListeners();
    final result = await installer.downloadAndInstall(
      release,
      cancelToken: cancel,
      onProgress: (progress) {
        final percent = (progress * 100).floor();
        if (_cancel != cancel || percent == _percent) return;
        _percent = percent;
        notifyListeners();
      },
    );
    if (_cancel != cancel) return;
    _cancel = null;
    _result = result;
    notifyListeners();
  }

  void cancel() => _cancel?.cancel();

  /// 只给 UpdateCoordinator.debugReset 用。
  void debugReset() {
    _cancel = null;
    _percent = 0;
    _result = null;
  }
}

/// 安卓应用内升级（方案 4.4）：下载 APK，核对大小、SHA-256、包名和签名证书，
/// 再打开系统安装器。
class AndroidApkInstaller {
  const AndroidApkInstaller();

  static const MethodChannel _channel = MethodChannel('secure_chat/update');
  static final _logger = createLogger();

  @visibleForTesting
  static Future<Directory> Function() cacheDirectory = getTemporaryDirectory;

  /// 安装包的包名和签名证书是否与本机应用相同，由 ApkVerifier.kt 判断。
  @visibleForTesting
  static Future<bool> Function(String path) matchesInstalledApp =
      (path) async =>
          await _channel.invokeMethod<bool>('matchesInstalledApp', path) ??
          false;

  @visibleForTesting
  static Future<bool> Function(String path) openInstaller = (path) async =>
      (await OpenFilex.open(path,
              type: 'application/vnd.android.package-archive'))
          .type ==
      ResultType.done;

  /// 上一次还没清理完时先等它，两次下载共用一个目录。
  static Future<void> _previous = Future.value();

  /// 删掉下载过的安装包，只留 [keep] 这个文件名（正要装的那一版，可以接着用）。
  /// 不抛异常。
  static Future<void> cleanUp({String? keep}) =>
      _previous = _previous.then((_) async {
        try {
          final dir = await _directory();
          if (!await dir.exists()) return;
          await for (final entity in dir.list(followLinks: false)) {
            if (keep == null || entity.path != '${dir.path}/$keep') {
              await entity.delete(recursive: true);
            }
          }
        } catch (e) {
          _logger.w('[Upgrade] 清理旧安装包失败: $e');
        }
      });

  static Future<Directory> _directory() async =>
      Directory('${(await cacheDirectory()).path}/update');

  /// 已有同一个文件且哈希正确就直接用，不重新下载。
  /// [release] 必须来自 verifyReleaseManifest。[onProgress] 是 0 到 1 的下载进度。
  /// 除 [ApkInstallResult.installerOpened]、[ApkInstallResult.openFailed] 外，
  /// 返回前都要删掉已下载的内容。不抛异常。
  Future<ApkInstallResult> downloadAndInstall(
    ReleaseInfo release, {
    void Function(double progress)? onProgress,
    CancelToken? cancelToken,
  }) {
    final result = _previous.then(
        (_) => _run(release, onProgress, cancelToken ?? CancelToken()));
    _previous = result;
    return result;
  }

  Future<ApkInstallResult> _run(ReleaseInfo release,
      void Function(double progress)? onProgress, CancelToken cancel) async {
    final uri = release.downloadUri;
    final size = release.size;
    final sha256 = release.sha256;
    if (uri == null ||
        size == null ||
        sha256 == null ||
        !ReleaseSource.isAllowed(uri)) {
      return ApkInstallResult.downloadFailed;
    }

    Directory? dir;
    var result = ApkInstallResult.downloadFailed;
    try {
      dir = await _directory();
      final file = File('${dir.path}/${release.file}');
      var intact = await file.exists() && await _isIntact(file, size, sha256);
      if (!intact) {
        await _clear(dir);
        await dir.create(recursive: true);
        intact = await _download(uri, file, size, onProgress, cancel) &&
            await _isIntact(file, size, sha256);
      }
      if (!intact ||
          !await matchesInstalledApp(file.path)) {
        _logger.w('[Upgrade] 安装包校验失败: ${release.file}');
        result = ApkInstallResult.verifyFailed;
      } else if (!cancel.isCancelled) {
        // 从这里起保留文件，系统安装器还要读
        result = ApkInstallResult.openFailed;
        if (await openInstaller(file.path)) {
          result = ApkInstallResult.installerOpened;
        }
      }
    } catch (e) {
      _logger.w('[Upgrade] 下载或安装失败: $e');
    }
    if (result == ApkInstallResult.installerOpened ||
        result == ApkInstallResult.openFailed) {
      return result;
    }
    if (cancel.isCancelled) result = ApkInstallResult.cancelled;
    try {
      if (dir != null) await _clear(dir);
    } catch (e) {
      _logger.w('[Upgrade] 清理安装包失败: $e');
    }
    return result;
  }

  static Future<void> _clear(Directory dir) async {
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  /// 下载到 [file]，不跟随任何重定向。收到的比 [size] 多时马上断开并返回 false，
  /// 其他失败抛异常。
  static Future<bool> _download(
    Uri uri,
    File file,
    int size,
    void Function(double progress)? onProgress,
    CancelToken cancel,
  ) async {
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 30), // 两段数据之间最多等这么久
    ));
    IOSink? sink;
    try {
      final response = await dio.getUri<ResponseBody>(
        uri,
        cancelToken: cancel,
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: false,
          validateStatus: (status) => status == 200,
        ),
      );
      final out = sink = file.openWrite();
      out.done.ignore(); // 写入的错误从 addStream 抛出
      var received = 0;
      await out.addStream(response.data!.stream.map((chunk) {
        final cancelled = cancel.cancelError;
        if (cancelled != null) throw cancelled;
        received += chunk.length;
        if (received > size) throw const _TooLarge();
        onProgress?.call(received / size);
        return chunk;
      }));
      await out.flush();
      return true;
    } on _TooLarge {
      return false;
    } finally {
      dio.close(force: true);
      try {
        await sink?.close();
      } catch (_) {
        // 写入出错时上面已经抛过
      }
    }
  }

  /// 对落盘后的文件核对大小和 SHA-256。算哈希放到后台，不卡界面。
  static Future<bool> _isIntact(File file, int size, String expected) async {
    if (await file.length() != size) return false;
    final path = file.path;
    final digest = await Isolate.run(
        () async => '${await sha256.bind(File(path).openRead()).first}');
    return digest == expected;
  }
}

class _TooLarge implements Exception {
  const _TooLarge();
}
