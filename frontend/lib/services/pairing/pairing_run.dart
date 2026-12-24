// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'pairing_api.dart';

/// 这次配对已经结束（离开页面、换了会话或换了账号），后面的步骤不再执行。
class PairingStopped implements Exception {
  const PairingStopped();
}

/// 一次配对的生命周期。[stop] 之后所有等待立即结束，等待后的检查抛 [PairingStopped]。
class PairingRun {
  PairingRun({
    required this.userId,
    required int? Function() currentUserId,
    required this.now,
    required this.pollInterval,
  }) : _currentUserId = currentUserId;

  final int userId;
  final int? Function() _currentUserId;
  final DateTime Function() now;
  final Duration pollInterval;

  bool _stopped = false;
  final Map<Completer<void>, Timer> _waiting = {};

  bool get active => !_stopped && _currentUserId() == userId;

  void check() {
    if (!active) throw const PairingStopped();
  }

  /// 每次 await 之后都要检查，所以把两步合在一起。
  Future<T> guard<T>(Future<T> action) async {
    try {
      return await action;
    } finally {
      check();
    }
  }

  Future<void> wait(Duration duration) async {
    final done = Completer<void>();
    _waiting[done] = Timer(duration, done.complete);
    await done.future;
    _waiting.remove(done);
    check();
  }

  /// 没有得到答复就隔一会儿重试，直到 [deadline]。服务器明确拒绝时直接抛出。
  Future<T> retry<T>(DateTime deadline, Future<T> Function() action) async {
    while (true) {
      try {
        return await guard(action());
      } on PairingNetworkException {
        if (!now().isBefore(deadline)) rethrow;
      }
      await wait(pollInterval);
    }
  }

  void stop() {
    _stopped = true;
    for (final MapEntry(key: done, value: timer) in _waiting.entries) {
      timer.cancel();
      if (!done.isCompleted) done.complete();
    }
  }
}
