// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// Shorebird 补丁重启提示的判定逻辑。
//
// 全程注入假的 PatchReader / PromptedPatchStore：真的 ShorebirdUpdater 只在
// `shorebird release` 出的包里有引擎，测试里既构造不出补丁状态也不该碰平台通道。
import 'package:flutter_test/flutter_test.dart';
import 'package:shorebird_code_push/shorebird_code_push.dart';

import 'package:bat_talk/services/patch_update_service.dart';

/// 可摆布的补丁状态：current 是正在跑的，next 是下次启动会加载的。
class _FakePatchReader implements PatchReader {
  _FakePatchReader({
    this.isAvailable = true,
    this.current,
    this.next,
    this.throwOnRead = false,
  });

  @override
  bool isAvailable;

  Patch? current;
  Patch? next;

  /// 模拟 ReadPatchException（引擎状态读不出来）。
  bool throwOnRead;

  int readCurrentCalls = 0;
  int readNextCalls = 0;

  @override
  Future<Patch?> readCurrentPatch() async {
    readCurrentCalls++;
    if (throwOnRead) {
      throw const ReadPatchException(message: 'boom');
    }
    return current;
  }

  @override
  Future<Patch?> readNextPatch() async {
    readNextCalls++;
    if (throwOnRead) {
      throw const ReadPatchException(message: 'boom');
    }
    return next;
  }
}

/// 内存版「已提示过的补丁号」，避免测试依赖 Hive 落盘。
class _MemoryPromptedPatchStore implements PromptedPatchStore {
  int? value;
  int saveCalls = 0;

  @override
  Future<int?> load() async => value;

  @override
  Future<void> save(int patchNumber) async {
    saveCalls++;
    value = patchNumber;
  }
}

PatchUpdateService _service(
  _FakePatchReader reader, [
  _MemoryPromptedPatchStore? store,
]) {
  return PatchUpdateService(
    reader: reader,
    store: store ?? _MemoryPromptedPatchStore(),
  );
}

void main() {
  group('stagedPatchNumber', () {
    test('有已下载待生效的补丁时返回补丁号', () async {
      final reader = _FakePatchReader(
        current: const Patch(number: 3),
        next: const Patch(number: 4),
      );

      expect(await _service(reader).stagedPatchNumber(), 4);
    });

    test('首个补丁（当前还没打过补丁）也算待生效', () async {
      final reader = _FakePatchReader(current: null, next: const Patch(number: 1));

      expect(await _service(reader).stagedPatchNumber(), 1);
    });

    test('next 与 current 相同（补丁已生效）返回 null', () async {
      final reader = _FakePatchReader(
        current: const Patch(number: 4),
        next: const Patch(number: 4),
      );

      expect(await _service(reader).stagedPatchNumber(), isNull);
    });

    test('没有任何补丁时返回 null', () async {
      expect(await _service(_FakePatchReader()).stagedPatchNumber(), isNull);
    });

    test('isAvailable 为 false（debug/模拟器/非 Shorebird 包）直接返回 null，不去读补丁',
        () async {
      final reader = _FakePatchReader(
        isAvailable: false,
        current: const Patch(number: 3),
        next: const Patch(number: 4),
      );

      expect(await _service(reader).stagedPatchNumber(), isNull);
      expect(reader.readNextCalls, 0);
      expect(reader.readCurrentCalls, 0);
    });

    test('ReadPatchException 被吞掉，返回 null 而不是抛出去', () async {
      final reader = _FakePatchReader(
        throwOnRead: true,
        current: const Patch(number: 3),
        next: const Patch(number: 4),
      );

      expect(await _service(reader).stagedPatchNumber(), isNull);
    });
  });

  group('patchNumberToPrompt', () {
    test('同一个补丁号只提示一次', () async {
      final reader = _FakePatchReader(
        current: const Patch(number: 3),
        next: const Patch(number: 4),
      );
      final store = _MemoryPromptedPatchStore();
      final service = _service(reader, store);

      expect(await service.patchNumberToPrompt(), 4);
      await service.markPrompted(4);

      // 切回前台再查（补丁还没生效，状态完全一样）不应再提示。
      expect(await service.patchNumberToPrompt(), isNull);
      expect(await service.patchNumberToPrompt(), isNull);
      expect(store.value, 4);
    });

    test('提示过 4 之后又下来一个 5，仍然要提示', () async {
      final reader = _FakePatchReader(
        current: const Patch(number: 3),
        next: const Patch(number: 4),
      );
      final store = _MemoryPromptedPatchStore();
      final service = _service(reader, store);

      expect(await service.patchNumberToPrompt(), 4);
      await service.markPrompted(4);

      reader.next = const Patch(number: 5);
      expect(await service.patchNumberToPrompt(), 5);
    });

    test('补丁生效后（current 追上 next）不会再拿旧记录去提示', () async {
      final reader = _FakePatchReader(
        current: const Patch(number: 4),
        next: const Patch(number: 4),
      );
      final service = _service(reader, _MemoryPromptedPatchStore());

      expect(await service.patchNumberToPrompt(), isNull);
    });
  });
}
