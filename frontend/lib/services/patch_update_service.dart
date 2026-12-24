// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/foundation.dart';
import 'package:shorebird_code_push/shorebird_code_push.dart';

import 'local_store.dart';

/// 读补丁状态的最小入口。抽成接口是为了让测试注入假实现——
/// 真的 ShorebirdUpdater 只在 `shorebird release` 出的包里有引擎，
/// 单元测试里既构造不出补丁状态，也不该去碰平台通道。
abstract class PatchReader {
  /// 非 Shorebird 构建（debug / 模拟器 / 普通 flutter build）为 false。
  bool get isAvailable;

  /// 当前正在运行的补丁；没打过补丁为 null。
  Future<Patch?> readCurrentPatch();

  /// 下次启动会加载的补丁；引擎已经下完但还没生效时它才会领先当前补丁。
  Future<Patch?> readNextPatch();
}

/// 生产实现：直接转发给 shorebird_code_push。
///
/// 只读状态，不调 `checkForUpdate()` / `update()`——下载由 shorebird.yaml 的
/// `auto_update`（默认 true）在启动时自动做掉了，这里再发一次网络请求纯属浪费，
/// 官方也警告过会拖慢启动。
class ShorebirdPatchReader implements PatchReader {
  ShorebirdPatchReader({ShorebirdUpdater? updater})
      : _updater = updater ?? ShorebirdUpdater();

  final ShorebirdUpdater _updater;

  @override
  bool get isAvailable => _updater.isAvailable;

  @override
  Future<Patch?> readCurrentPatch() => _updater.readCurrentPatch();

  @override
  Future<Patch?> readNextPatch() => _updater.readNextPatch();
}

/// 「这个补丁号已经提示过了」的持久化入口，同样抽成接口方便测试。
abstract class PromptedPatchStore {
  Future<int?> load();
  Future<void> save(int patchNumber);
}

/// 生产实现：与置顶/归档/隐藏会话同放在 `chat_local_state` box 里。
class HivePromptedPatchStore implements PromptedPatchStore {
  static const String _boxName = 'chat_local_state';
  static const String _key = 'prompted_patch_number';

  @override
  Future<int?> load() async {
    try {
      final box = await LocalStore.openBox(_boxName);
      final raw = box.get(_key);
      if (raw is num) return raw.toInt();
      return int.tryParse('$raw');
    } catch (e) {
      // 读不到就当没提示过：宁可多弹一次，也不要因为存储异常永远不提示。
      debugPrint('读取已提示补丁号失败: $e');
      return null;
    }
  }

  @override
  Future<void> save(int patchNumber) async {
    try {
      final box = await LocalStore.openBox(_boxName);
      await box.put(_key, patchNumber);
    } catch (e) {
      // 存不下最多下次重复弹一次，不值得打断用户。
      debugPrint('保存已提示补丁号失败: $e');
    }
  }
}

/// 判断「补丁已下载完、但要重启 App 才生效」，用于提示用户手动重开。
///
/// Shorebird 永远不会热替换正在运行的代码，也没有任何 API 能让 App 自我重启，
/// 所以这里能做的只有查状态 + 提示，不要在别处找自动生效的办法。
class PatchUpdateService {
  PatchUpdateService({PatchReader? reader, PromptedPatchStore? store})
      : _injectedReader = reader,
        _store = store ?? HivePromptedPatchStore();

  final PatchReader? _injectedReader;

  /// 故意用 late 延迟构造：ShorebirdUpdater 的构造函数会同步做一次 FFI 探测
  /// （包内注释自己标了 FIXME，说和引擎后台线程抢配置锁时可能卡住）。
  /// 放在字段初始化里就会跑在 build 期间，必须推迟到首帧之后第一次真正查询时。
  late final PatchReader _reader = _injectedReader ?? ShorebirdPatchReader();

  final PromptedPatchStore _store;

  /// 正在运行的补丁号，没打过补丁或读不到时为 null。
  Future<int?> currentPatchNumber() async {
    try {
      if (!_reader.isAvailable) return null;
      return (await _reader.readCurrentPatch())?.number;
    } catch (e) {
      debugPrint('读取当前补丁号失败: $e');
      return null;
    }
  }

  /// 已下载、重启后才会生效的补丁号；没有待生效补丁则返回 null。
  ///
  /// 任何异常都吞掉返回 null：这只是个锦上添花的提示，
  /// 绝不能因为它让 App 崩溃或卡在启动。
  Future<int?> stagedPatchNumber() async {
    try {
      if (!_reader.isAvailable) return null;
      final next = await _reader.readNextPatch();
      if (next == null) return null;
      final current = await _reader.readCurrentPatch();
      if (next.number == current?.number) return null;
      return next.number;
    } catch (e) {
      // 含 ReadPatchException：读不到状态就当没有补丁待生效。
      debugPrint('读取 Shorebird 补丁状态失败: $e');
      return null;
    }
  }

  /// 本次需要提示的补丁号；没有待生效补丁、或这个补丁号已经提示过则返回 null。
  Future<int?> patchNumberToPrompt() async {
    final staged = await stagedPatchNumber();
    if (staged == null) return null;
    final prompted = await _store.load();
    if (prompted == staged) return null;
    return staged;
  }

  /// 记下「这个补丁号已经提示过」，避免每次切回前台反复弹。
  Future<void> markPrompted(int patchNumber) => _store.save(patchNumber);
}
