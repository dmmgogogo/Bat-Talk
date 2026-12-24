// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../platform/desktop_caps.dart';
import '../../../../services/chat_drafts.dart';
import '../../../../services/chat_visibility.dart';
import '../../../../services/device_identity.dart';
import '../../../../services/signal_protocol_service.dart';
import '../../../../services/unsent_messages.dart';
import '../../../i18n/app_text.dart';
import '../../../route_stack.dart';
import '../../../../utils/after_frame.dart';
import '../../../../utils/message_clipboard.dart';
import '../../../theme/tg_mac_metrics.dart';
import '../../../../utils/dialogs.dart';

/// 记下现在的账号，返回的函数在账号变了之后抛 [IdentityAccountChangedException]。
///
/// 排队、上传期间可能退出或换了账号。加密用的账号和发请求用的 token 分开保存，
/// 登录中途会不一致，两边都要核对，否则会用新账号发出去。
void Function() sendingAccountGuard() {
  final signal = SignalProtocolService();
  final myId = signal.currentUserId;
  return () {
    if (myId == null ||
        signal.currentUserId != myId ||
        AuthSession.userId != myId) {
      throw const IdentityAccountChangedException();
    }
  };
}

/// 按点击顺序逐条发送。同一个会话共用一条队列，退出再进来也不会乱序；
/// 一条失败不影响后面的。
class SendQueue {
  SendQueue._();

  static final _tails = <String, Future<void>>{};

  static Future<T> run<T>(String conversation, Future<T> Function() send) {
    final previous = _tails[conversation] ?? Future<void>.value();
    final result = previous.then((_) => send());
    late final Future<void> tail;
    tail = result.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
      if (identical(_tails[conversation], tail)) _tails.remove(conversation);
    });
    _tails[conversation] = tail;
    return result;
  }
}

/// 会话开着时，新到的对方消息（推送来的、断线后补拉的）要上报已读：
/// 2 秒内的合并成一次；App 在后台或被整页、通话画面盖住时先记着，看得见了再报。
/// 随聊天页一起创建，关闭时 [dispose]。
class ReadReporter {
  /// [context] 是聊天页的。
  ReadReporter(this._report, BuildContext context)
      : _page = ChatVisibility(pageCovered: pageCoverOf(context)) {
    ChatVisibility.changes.addListener(_onCoverChanged);
  }

  final void Function() _report;
  final ChatVisibility _page;
  Timer? _timer;
  int? _seen;
  bool _missed = false;

  /// 有消息是被盖住时来的，还没露出来过。
  bool _unseen = false;
  bool _disposed = false;

  /// 被整页或通话画面盖住，现在不能报。
  bool get covered => _page.covered;

  /// 被通话画面盖住。
  bool get coveredByCall => _page.coveredByCall;

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    ChatVisibility.changes.removeListener(_onCoverChanged);
    _page.dispose();
  }

  void _onCoverChanged() {
    if (!_missed || covered) return;
    // 电脑上点别的会话也会收起通话，那时本页马上要关，等一帧再看
    afterNextFrame(() {
      if (_disposed || !_missed || covered || !ChatVisibility.inForeground) {
        return;
      }
      _report();
    });
  }

  /// 列表变化时调用，[ids] 是对方消息的服务端 id，加载失败传 null。
  /// 第一次加载出来的不报：进入页面时已经报过。
  void onList(Iterable<int>? ids) {
    if (ids == null) {
      _seen ??= 0;
      return;
    }
    final newest = ids.fold(0, (a, b) => a > b ? a : b);
    final seen = _seen;
    if (seen != null && newest <= seen) return;
    _seen = newest;
    if (seen != null) schedule();
  }

  void schedule() {
    if (covered) {
      _missed = _unseen = true;
      return;
    }
    if (!ChatVisibility.inForeground) {
      _missed = true;
      return;
    }
    _timer ??= Timer(const Duration(seconds: 2), () {
      _timer = null;
      // 这 2 秒里窗口切走了或被盖住了，之后来的还没看到
      if (covered || (DesktopLayout.enabled && !ChatVisibility.inForeground)) {
        _missed = true;
        return;
      }
      _report();
    });
  }

  void onResumed() {
    if (!_missed || covered) return;
    _missed = _unseen = false;
    schedule();
  }

  /// 已经报过或要离开时调用，返回是不是有还没报的。有没露出来过的就不能报。
  bool cancel() {
    final pending = !_unseen && (_timer != null || _missed);
    _timer?.cancel();
    _timer = null;
    _missed = _unseen = false;
    return pending;
  }
}

/// 收起键盘。选完文件回来时，系统可能弹出键盘而输入框没有焦点，
/// 这时取消焦点不起作用，要直接让键盘收起。
void hideKeyboard(FocusNode focusNode) {
  focusNode.unfocus();
  SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
}

/// 聊天页的输入框和它的草稿：发送时取走文字，失败时放回去。文字在 [ChatDraft] 里，
/// 页面关掉后还在；同一个会话先后打开的两页（换页、退场动画）看到的是同一份。
class ComposerDraft {
  ComposerDraft(this._controller, this._draft) {
    _onDraftChanged();
    _draft.addListener(_onDraftChanged);
    _controller.addListener(_onChanged);
  }

  final TextEditingController _controller;
  final ChatDraft _draft;

  OutgoingMessage? _failedSticker;
  Timer? _stickerTimer;

  void _onChanged() => _draft.edit(_controller.text);

  void _onDraftChanged() {
    final text = _draft.text;
    if (_controller.text == text) return;
    _controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  /// 取走文字。原封不动的一条返回原来的消息；几条拼在一起的算新消息。
  OutgoingMessage take({required int userId, required int type}) {
    final text = _controller.text.trim();
    return _draft.take() ??
        OutgoingMessage(userId: userId, plaintext: text, type: type);
  }

  /// 输入框是空的才放回，返回是否放回了，见 [ChatDraft.putBack]。
  bool putBack(OutgoingMessage message) => _draft.putBack(message);

  /// 贴纸失败后没有放回的地方：30 秒内再点同一个算重发。
  OutgoingMessage takeSticker(String plaintext,
      {required int userId, required int type}) {
    final failed = _failedSticker;
    if (failed == null || failed.delivered || failed.plaintext != plaintext) {
      return OutgoingMessage(userId: userId, plaintext: plaintext, type: type);
    }
    _stickerTimer?.cancel();
    _failedSticker = null;
    return failed;
  }

  void stickerFailed(OutgoingMessage message) {
    _dropSticker();
    _failedSticker = message;
    _stickerTimer = Timer(const Duration(seconds: 30), _dropSticker);
  }

  void _dropSticker() {
    _stickerTimer?.cancel();
    if (_failedSticker case final m?) UnsentMessages.forget(m);
    _failedSticker = null;
  }

  void dispose() {
    _controller.removeListener(_onChanged);
    _draft.removeListener(_onDraftChanged);
    _dropSticker();
  }
}

/// 一次发的文件全部试完后，把没发出去的合成一条提示，[failed] 每项是一个的说明。
void showFilesFailed(
    ScaffoldMessengerState messenger, AppText text, List<String> failed) {
  if (failed.isEmpty || !messenger.mounted) return;
  showToastOn(
      messenger,
      failed.length == 1
          ? failed.single
          : text.t('send_files_failed').replaceAll('{count}', '${failed.length}'),
      kind: ToastKind.error);
}

/// 提示发送失败。没能放回输入框的原文别处已经没有了（[onResend] 不为空），
/// 一直显示到用户重发、复制或关闭，有几条就依次显示；放回了输入框的只弹一条轻提示。
void showSendFailure(ScaffoldMessengerState messenger, AppText text,
    String reason, OutgoingMessage message,
    {void Function()? onResend}) {
  if (!messenger.mounted) return;
  var visible = false, cancelled = false;
  void Function()? close;
  void onVisible() {
    visible = true;
    if (cancelled) close?.call();
  }

  // 还在排队的不能直接关，轮到它时再关
  void closeNotice() {
    cancelled = true;
    if (visible && messenger.mounted) close?.call();
  }

  message.closeNotice = closeNotice;
  void onClosed() {
    visible = false;
    // 重发又失败时已经换成新的提示了
    if (message.closeNotice == closeNotice) message.closeNotice = null;
  }

  final failed = '${text.t('send_failed')}: $reason';
  if (onResend == null) {
    final bar = showToastOn(messenger, failed,
        kind: ToastKind.error, onVisible: onVisible);
    if (bar == null) return onClosed();
    close = bar.close;
    bar.closed.then((_) => onClosed());
    return;
  }
  void dismiss() {
    messenger.hideCurrentMaterialBanner();
    UnsentMessages.forget(message);
  }

  // 和页面里的出错提示同色
  final theme = Theme.of(messenger.context);
  final cs = theme.colorScheme;
  final button = TextButton.styleFrom(foregroundColor: cs.onErrorContainer);
  final banner = messenger.showMaterialBanner(MaterialBanner(
    onVisible: onVisible,
    backgroundColor: cs.errorContainer,
    dividerColor: Colors.transparent,
    contentTextStyle: theme.textTheme.bodyMedium?.copyWith(
        fontSize: DesktopLayout.enabled ? TgMac.text : 14,
        height: 1.4,
        color: cs.onErrorContainer),
    content: Text('$failed\n${message.plaintext}',
        maxLines: 4, overflow: TextOverflow.ellipsis),
    actions: [
      TextButton(
        style: button,
        onPressed: () {
          // 收起动画期间再点一次不能发两遍
          if (cancelled) return;
          cancelled = true;
          messenger.hideCurrentMaterialBanner();
          onResend();
        },
        child: Text(text.t('retry')),
      ),
      TextButton(
        style: button,
        onPressed: () {
          MessageClipboard.copy(message.plaintext);
          dismiss();
        },
        child: Text(text.t('copy')),
      ),
      TextButton(
          style: button, onPressed: dismiss, child: Text(text.t('close'))),
    ],
  ));
  close = banner.close;
  banner.closed.then((_) => onClosed());
}
