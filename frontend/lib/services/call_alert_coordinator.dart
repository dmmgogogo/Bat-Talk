// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:logger/logger.dart';

import '../config/app_config.dart';
import '../platform/desktop_caps.dart';
import '../utils/debug_log_buffer.dart';
import 'call_service.dart';
import 'system_call_alert.dart';

/// 来电由谁响铃、谁显示。
enum CallPresentation { inApp, system }

/// 响铃途中换了呈现的一方。
class CallPresentationChange {
  final String callId;
  final int remoteUserId;
  final CallPresentation presentation;
  const CallPresentationChange(
      this.callId, this.remoteUserId, this.presentation);
}

/// 决定来电由系统界面还是应用内呈现，并把系统界面上的接听、挂断转给 [CallService]。
/// 规则和状态机见 docs/background-call-ringing-plan.md 5.2。
///
/// 推送里的内容没有验证过，任何人（包括被入侵的服务器）都可能伪造。这里只认
/// [CallService] 已经解密并校验通过、通话号和主叫都与推送相符的来电；在那之前点了接听
/// 只是记下来，不开麦克风、不建连接。
class CallAlertCoordinator {
  CallAlertCoordinator({
    required CallService callService,
    required SystemCallAlert alert,
    required this.systemCalls,
    required this.ensureAlive,
    required this.isConnected,
    required Stream<void> onConnected,
    required this.presentAnsweredCall,
    required this.onAnswerFailed,
    this.onPendingAnswerChanged,
    AppLifecycleState? lifecycle,
    this.now = DateTime.now,
  })  : _calls = callService,
        _alert = alert {
    if (lifecycle != null) didChangeLifecycle(lifecycle);
    _subs = [
      _calls.stateStream.listen(_onCallState),
      _calls.noticeStream.listen(_onRefused),
      onConnected.listen((_) => _entries.values.toList().forEach(_awaitOffer)),
    ];
    // 启动之前就在响的，不会再有状态事件
    _onRinging();
  }

  final CallService _calls;
  final SystemCallAlert _alert;

  /// iOS 的 CallKit 是否启用。
  final bool systemCalls;
  final Future<void> Function() ensureAlive;
  final bool Function() isConnected;

  /// 接听并推出通话页。调用时这通来电已经校验通过。
  final Future<void> Function(String callId, int remoteUserId)
      presentAnsweredCall;

  /// 点了接听但没能接通。
  final void Function(String callId, int fromUserId) onAnswerFailed;

  /// [hasPendingAnswer] 可能变了。
  final void Function()? onPendingAnswerChanged;
  final DateTime Function() now;

  static const Duration _offerWait = Duration(seconds: 8);
  static const Duration _answerWait = Duration(seconds: 10);

  /// 推送里的响铃时长最多 120 秒（4.3）。
  static const Duration _maxRing = Duration(seconds: 120);
  static const int _maxEntries = 4;

  final Logger _logger = createLogger();
  late final List<StreamSubscription<void>> _subs;
  final Map<String, _Entry> _entries = {};
  bool _foreground = false;
  bool _disposed = false;

  final _changes = StreamController<CallPresentationChange>.broadcast();

  /// 响铃途中换了呈现的一方（安卓切到后台、切回前台）：应用内的来电框和铃声随之停下或继续。
  Stream<CallPresentationChange> get presentationChanges => _changes.stream;

  /// 用户在系统界面上点了接听，这一通还没结束。
  bool get hasPendingAnswer =>
      _entries.values.any((e) => !e.closed && e.wish == _Wish.answer);

  /// 这通来电由谁呈现。为 [CallPresentation.system] 时应用内不弹框、不响铃、不震动。
  CallPresentation presentationFor(String? callId) {
    final entry = _entries[callId];
    // 主叫和推送里的不同，不能沿用系统界面上的那一通
    if (entry != null &&
        _calls.callId == callId &&
        _calls.remoteUserId != entry.fromUserId) {
      return CallPresentation.inApp;
    }
    if (entry != null && !entry.closed && entry.wish != null) {
      return CallPresentation.system;
    }
    if (DesktopCaps.isDesktop ||
        !isSystemCallId(callId) ||
        ((entry?.showFailed ?? false) && _mayRingInApp)) {
      return CallPresentation.inApp;
    }
    final system = switch (defaultTargetPlatform) {
      TargetPlatform.iOS => systemCalls,
      TargetPlatform.android => !_foreground,
      _ => false,
    };
    return system ? CallPresentation.system : CallPresentation.inApp;
  }

  /// 系统没能响铃时，应用内可不可以响。iOS 上多半是勿扰、专注模式：
  /// 应用在后台就保持安静，在前台才响。安卓的静音和勿扰由铃声服务自己判断。
  bool get _mayRingInApp =>
      _foreground || defaultTargetPlatform != TargetPlatform.iOS;

  /// 原生发来的，或从 [SystemCallAlert.takePending] 取到的。同一件事可以重复交过来。
  void handle(SystemCallSignal signal) {
    if (_disposed) return;
    switch (signal) {
      case SystemCallIncoming(:final callId, :final fromUserId, :final expMs):
        _open(callId, fromUserId,
            DateTime.fromMillisecondsSinceEpoch(expMs));
      case SystemCallAnswer(:final callId, :final fromUserId):
        final entry = _open(callId, fromUserId, null);
        if (entry != null) {
          _wishAnswer(entry);
          return;
        }
        // 点的时候已经过期或结束了。同一次点击只提示一遍
        unawaited(_alert.ackPending(callId));
        final closed = _entries[callId];
        if (closed != null && closed.wish == null) {
          closed.wish = _Wish.answer;
          onAnswerFailed(callId, fromUserId);
        }
      case SystemCallDecline(:final callId, :final answered):
        _decline(callId, answered);
    }
  }

  void didChangeLifecycle(AppLifecycleState state) {
    final foreground = switch (state) {
      AppLifecycleState.resumed => true,
      // 下拉通知栏、弹出权限框时也会这样，界面还看得见
      AppLifecycleState.inactive => _foreground,
      _ => false,
    };
    if (foreground == _foreground) return;
    _foreground = foreground;
    if (DesktopCaps.isDesktop) return;
    final entry = _entries[_calls.callId];
    if (entry == null ||
        entry.closed ||
        entry.wish != null ||
        !_isRinging(entry)) {
      return;
    }
    if (defaultTargetPlatform != TargetPlatform.android) {
      if (entry.showFailed) _announce(entry);
      return;
    }
    // 上次通知没弹出来的，这次重新试
    entry.showFailed = false;
    if (foreground) {
      // 只是撤掉通知，不是结束：原因用不会留下「未接来电」的
      _end(entry, SystemCallEndReason.answeredElsewhere);
      _announce(entry);
    } else {
      // 系统真的响起来之后应用内才停，不留空档
      _show(entry);
    }
  }

  void _announce(_Entry entry) => _changes.add(CallPresentationChange(
      entry.callId, entry.fromUserId, presentationFor(entry.callId)));

  /// 登出、身份钥要先处理时调用：正在响的系统来电全部以失败结束。
  void failAll() {
    for (final entry in _entries.values.toList()) {
      // 已经接通的由 CallService 结束时收掉，现在收掉会没有声音
      if (entry.closed ||
          (systemCalls &&
              defaultTargetPlatform == TargetPlatform.iOS &&
              _calls.callId == entry.callId &&
              _calls.state == CallState.connected)) {
        continue;
      }
      entry.wish == _Wish.answer && !entry.ready
          ? _failAnswer(entry)
          : _close(entry, SystemCallEndReason.failed);
    }
  }

  void dispose() {
    _disposed = true;
    for (final sub in _subs) {
      sub.cancel();
    }
    for (final entry in _entries.values) {
      entry.cancelTimers();
    }
    _changes.close();
  }

  // ============= 系统来电 =============

  /// 取得这一通的记录，没有就新建。已经结束的再收到时让系统界面也结束，返回 null。
  _Entry? _open(String callId, int fromUserId, DateTime? exp) {
    unawaited(_confirmAlive(callId));
    final existing = _entries[callId];
    if (existing != null) {
      if (existing.closed) {
        _end(existing, existing.closedAs!);
        return null;
      }
      if (existing.fromUserId != fromUserId) {
        _logger.w('[CallAlert] 同一通来电的主叫前后不同，按失败结束');
        _close(existing, SystemCallEndReason.failed);
        return null;
      }
      return existing;
    }
    final latest = now().add(_maxRing);
    final entry = _add(_Entry(callId, fromUserId,
        exp == null || exp.isAfter(latest) ? _defaultExp() : exp));
    if (!entry.exp.isAfter(now())) {
      _close(entry, SystemCallEndReason.unanswered);
      return null;
    }
    _startExpiry(entry);
    // 应用已经在为这一通响铃时，不会再有状态变化
    if (_calls.callId == callId && _calls.state != CallState.idle) {
      _match(entry);
      if (entry.closed) return null;
    }
    return entry;
  }

  /// 接听的事件里没有到期时间。
  DateTime _defaultExp() =>
      now().add(const Duration(seconds: AppConfig.callRingTimeout));

  _Entry _add(_Entry entry) {
    if (_entries.length >= _maxEntries) {
      final oldest = _entries.values
          .firstWhere((e) => e.closed, orElse: () => _entries.values.first);
      if (!oldest.closed) _close(oldest, SystemCallEndReason.remoteEnded);
      _entries.remove(oldest.callId);
    }
    return _entries[entry.callId] = entry;
  }

  /// 后台时长连接多半已被系统掐断，被推送唤醒又没有「回到前台」来触发重连。
  Future<void> _confirmAlive(String callId) async {
    try {
      await ensureAlive();
    } catch (e) {
      _logger.w('[CallAlert] 确认长连接失败: $e');
    }
    final entry = _entries[callId];
    if (!_disposed && entry != null && isConnected()) _awaitOffer(entry);
  }

  /// 长连接已经连上，服务器会补投 offer。等不到说明这通已经不在了。
  void _awaitOffer(_Entry entry) {
    if (entry.closed || entry.ready || entry.wish == _Wish.answer) return;
    entry.offerTimer?.cancel();
    entry.offerTimer = Timer(
        _offerWait, () => _close(entry, SystemCallEndReason.remoteEnded));
  }

  void _startExpiry(_Entry entry) {
    entry.expTimer = Timer(entry.exp.difference(now()), () {
      // 应用内在响的由 CallService 自己计时
      if (entry.ready &&
          presentationFor(entry.callId) == CallPresentation.inApp) {
        return;
      }
      _close(entry, SystemCallEndReason.unanswered);
    });
  }

  void _wishAnswer(_Entry entry) {
    // 记下就回执，不等接通：iOS 10 秒内没收到会当作应用没起来，以失败结束
    unawaited(_alert.ackPending(entry.callId));
    if (entry.wish == _Wish.answer) return;
    entry.wish = _Wish.answer;
    onPendingAnswerChanged?.call();
    entry.cancelTimers();
    if (entry.ready) {
      _answer(entry);
      return;
    }
    entry.answerTimer = Timer(_answerWait, () => _failAnswer(entry));
  }

  void _failAnswer(_Entry entry) {
    _close(entry, SystemCallEndReason.failed);
    onAnswerFailed(entry.callId, entry.fromUserId);
  }

  void _answer(_Entry entry) {
    entry.cancelTimers();
    // 从系统界面接听的，音频由系统激活
    if (systemCalls && defaultTargetPlatform == TargetPlatform.iOS) {
      _calls.useSystemAudio(entry.callId);
    }
    unawaited(Future.sync(
            () => presentAnsweredCall(entry.callId, entry.fromUserId))
        .catchError((Object e) {
      _logger.w('[CallAlert] 接听失败: $e');
      if (!entry.closed) _failAnswer(entry);
    }));
  }

  void _decline(String callId, bool answered) {
    final entry = _entries[callId];
    final current = (entry == null ||
            (!entry.closed && _calls.remoteUserId == entry.fromUserId)) &&
        _calls.callId == callId;
    // 还在等 offer 的，处理完（[_close]）才算
    if (entry == null || entry.closed || current) {
      unawaited(_alert.ackPending(callId));
    }
    if (entry != null && entry.closed) return;
    // 点过接听：是接听超时，或没接通就结束，不能当成用户拒接
    // 同一次结束会交来两遍（事件和 takePending），第二遍时已经是 abandon
    final abandoned = answered ||
        entry?.wish == _Wish.answer ||
        entry?.wish == _Wish.abandon;
    if (current && _calls.state == CallState.incoming) {
      abandoned ? _calls.failIncoming(callId) : _calls.rejectIncoming(callId);
    } else if (current && _calls.state != CallState.idle) {
      // 通话中在系统界面上挂断
      _calls.hangup();
    } else if (entry != null) {
      entry.wish = abandoned ? _Wish.abandon : _Wish.decline;
      onPendingAnswerChanged?.call();
      entry.cancelTimers();
      _startExpiry(entry);
      if (isConnected()) _awaitOffer(entry);
    }
  }

  // ============= CallService =============

  bool _isRinging(_Entry entry) =>
      _calls.state == CallState.incoming &&
      _calls.callId == entry.callId &&
      _calls.remoteUserId == entry.fromUserId;

  void _onCallState(CallStateEvent event) {
    switch (event.state) {
      case CallState.incoming:
        _onRinging();
      case CallState.connected:
        _entries[event.callId]?.cancelTimers();
      case CallState.ended:
        _onEnded(event);
      default:
        break;
    }
  }

  /// 事件是异步送到的，一律以 [CallService] 此刻的状态为准。
  void _onRinging() {
    final callId = _calls.callId;
    final from = _calls.remoteUserId;
    if (_calls.state != CallState.incoming || callId == null || from == null) {
      return;
    }
    final existing = _entries[callId];
    if (existing != null && !existing.closed) {
      _match(existing);
      return;
    }
    if (existing != null) {
      // 等不到 offer 已经收掉了系统界面，它却晚到了：重新响。主叫不同的走应用内
      if (existing.fromUserId != from ||
          (existing.closedAs != SystemCallEndReason.remoteEnded &&
              existing.closedAs != SystemCallEndReason.failed)) {
        return;
      }
      _entries.remove(callId);
      if (existing.wish == _Wish.decline) {
        _calls.rejectIncoming(callId);
        return;
      }
      if (existing.wish == _Wish.abandon) {
        _calls.failIncoming(callId);
        return;
      }
    }
    if (DesktopCaps.isDesktop || !isSystemCallId(callId)) return;
    final entry = _add(_Entry(callId, from, _defaultExp()))..ready = true;
    _startExpiry(entry);
    if (presentationFor(callId) == CallPresentation.system) _show(entry);
  }

  /// [CallService] 里通话号相同的那一通，和推送说的是不是同一个主叫。
  void _match(_Entry entry) {
    if (_calls.remoteUserId != entry.fromUserId) {
      _logger.w('[CallAlert] 来电的主叫和推送里的不同，不沿用接听操作');
      final answered = entry.wish == _Wish.answer;
      _close(entry, SystemCallEndReason.failed);
      if (answered) onAnswerFailed(entry.callId, entry.fromUserId);
      return;
    }
    if (entry.ready) return;
    entry.ready = true;
    entry.offerTimer?.cancel();
    if (!_isRinging(entry)) {
      entry.cancelTimers();
      return;
    }
    switch (entry.wish) {
      case _Wish.answer:
        _answer(entry);
      case _Wish.decline:
        _calls.rejectIncoming(entry.callId);
      case _Wish.abandon:
        _calls.failIncoming(entry.callId);
      case null:
        // 推送到的时候界面在前台、原生没有响，或者反过来，这里都对齐
        if (presentationFor(entry.callId) == CallPresentation.system) {
          _show(entry);
        } else {
          _end(entry, SystemCallEndReason.answeredElsewhere);
        }
    }
  }

  /// 通知里没有通话号，只能按主叫对。
  void _onRefused(RefusedCall refused) {
    for (final entry in _entries.values.toList()) {
      if (entry.closed ||
          entry.ready ||
          entry.fromUserId != refused.fromUserId) {
        continue;
      }
      if (entry.wish == _Wish.answer) {
        _failAnswer(entry);
      } else {
        _close(entry, SystemCallEndReason.failed);
      }
    }
  }

  /// 拨出的由 [CallService] 自己收掉系统界面。
  void _onEnded(CallStateEvent event) {
    final entry = _entries[event.callId];
    if (entry == null ||
        entry.closed ||
        entry.fromUserId != event.remoteUserId) {
      return;
    }
    _close(
        entry,
        systemEndReason(event.endReason,
            notice: event.notice, failure: event.failure));
  }

  Future<void> _show(_Entry entry) async {
    final shown = await _alert.show(
        entry.callId, entry.fromUserId, entry.exp.millisecondsSinceEpoch);
    // 等的时候可能已经接了、结束了，或又切回了前台
    if (_disposed ||
        entry.closed ||
        entry.wish != null ||
        !_isRinging(entry) ||
        presentationFor(entry.callId) == CallPresentation.inApp) {
      return;
    }
    if (!shown) {
      _logger.w('[CallAlert] 系统没有响铃');
      entry.showFailed = true;
    }
    _announce(entry);
  }

  void _end(_Entry entry, SystemCallEndReason reason) =>
      unawaited(_alert.end(entry.callId, reason));

  void _close(_Entry entry, SystemCallEndReason reason) {
    entry.cancelTimers();
    entry.closedAs = reason;
    if (entry.wish != null) unawaited(_alert.ackPending(entry.callId));
    _end(entry, reason);
    onPendingAnswerChanged?.call();
  }
}

/// [abandon] 是点了接听、没等到接通又结束了。
enum _Wish { answer, decline, abandon }

/// 一通来电。结束后留着，用来认出迟到的重复推送。
class _Entry {
  _Entry(this.callId, this.fromUserId, this.exp);

  final String callId;
  final int fromUserId;
  final DateTime exp;

  /// [CallService] 已经校验通过、正在响铃。
  bool ready = false;

  /// 系统没能响铃（通知被关、勿扰等），由应用内响。
  bool showFailed = false;

  /// 用户在系统界面上点了什么。
  _Wish? wish;
  SystemCallEndReason? closedAs;
  bool get closed => closedAs != null;

  Timer? offerTimer, expTimer, answerTimer;

  void cancelTimers() {
    offerTimer?.cancel();
    expTimer?.cancel();
    answerTimer?.cancel();
  }
}
