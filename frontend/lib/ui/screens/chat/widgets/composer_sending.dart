import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../platform/desktop_caps.dart';
import '../../../../services/device_identity.dart';
import '../../../../services/signal_protocol_service.dart';
import '../../../../services/unsent_messages.dart';
import '../../../i18n/app_text.dart';
import '../../../../utils/message_clipboard.dart';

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
/// 2 秒内的合并成一次；App 在后台时先记着，回到前台再报。
class ReadReporter {
  ReadReporter(this._report);

  final void Function() _report;
  Timer? _timer;
  int? _seen;
  bool _missed = false;

  /// 应用在前台。桌面上窗口隐藏、最小化或失去焦点都不算；还没收到过状态时按在前台处理。
  static bool get inForeground {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return lifecycle == null || lifecycle == AppLifecycleState.resumed;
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
    if (!inForeground) {
      _missed = true;
      return;
    }
    _timer ??= Timer(const Duration(seconds: 2), () {
      _timer = null;
      // 这 2 秒里窗口切走了，之后来的还没看到
      if (DesktopLayout.enabled && !inForeground) {
        _missed = true;
        return;
      }
      _report();
    });
  }

  void onResumed() {
    if (!_missed) return;
    _missed = false;
    schedule();
  }

  /// 已经报过或要离开时调用，返回是不是有还没报的。
  bool cancel() {
    final pending = _timer != null || _missed;
    _timer?.cancel();
    _timer = null;
    _missed = false;
    return pending;
  }
}

/// 收起键盘。选完文件回来时，系统可能弹出键盘而输入框没有焦点，
/// 这时取消焦点不起作用，要直接让键盘收起。
void hideKeyboard(FocusNode focusNode) {
  focusNode.unfocus();
  SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
}

/// 发送时从输入框取走文字，失败时放回去。
///
/// 放回去的内容和原来的消息绑在一起，原封不动再发才算重发；改过或清空就解除。
class ComposerDraft {
  ComposerDraft(this._controller) {
    _controller.addListener(_onChanged);
  }

  final TextEditingController _controller;

  /// 放回去的消息和拼成的内容
  List<OutgoingMessage> _unsent = [];
  String? _putBack;

  OutgoingMessage? _failedSticker;
  Timer? _stickerTimer;

  void _onChanged() {
    if (_putBack != null && _controller.text != _putBack) _unbind();
  }

  void _unbind() {
    for (final m in _unsent) {
      m.removeFromInput = null;
      UnsentMessages.forget(m);
    }
    _unsent = [];
    _putBack = null;
  }

  void _setText(List<OutgoingMessage> unsent) {
    _unsent = unsent;
    final text = unsent.map((m) => m.plaintext).join('\n');
    _putBack = unsent.isEmpty ? null : text;
    _controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  /// 取走文字。原封不动的一条返回原来的消息；几条拼在一起的算新消息。
  OutgoingMessage take({required int userId, required int type}) {
    final text = _controller.text.trim();
    final resend = _unsent.length == 1 ? _unsent.single : null;
    if (resend != null) {
      resend.removeFromInput = null;
      _unsent = [];
      _putBack = null;
    } else {
      _unbind();
    }
    _controller.clear();
    return resend ??
        OutgoingMessage(userId: userId, plaintext: text, type: type);
  }

  /// 输入框是空的才放回，返回是否放回了。接连几条失败时依次接在后面；
  /// 用户新输入的不动。
  bool putBack(OutgoingMessage message) {
    if (_controller.text.isNotEmpty && _controller.text != _putBack) {
      return false;
    }
    _setText([..._unsent, message]);
    _bind(message);
    return true;
  }

  void _bind(OutgoingMessage message) {
    message.removeFromInput =
        () => _setText([..._unsent]..remove(message));
  }

  /// 换成带会话 id 的聊天页时，把放回去的消息交给新页面。
  List<OutgoingMessage> handOver() {
    final unsent = _unsent;
    _unsent = [];
    _putBack = null;
    return unsent;
  }

  void adopt(List<OutgoingMessage> unsent) {
    final pending = [
      for (final m in unsent)
        if (!m.delivered) m
    ];
    if (unsent.isEmpty) return;
    _setText(pending);
    pending.forEach(_bind);
  }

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
    _unbind();
    _dropSticker();
  }
}

/// 提示发送失败。没能放回输入框的原文别处已经没有了（[onResend] 不为空），
/// 一直显示到用户重发、复制或关闭，有几条就依次显示。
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
    final bar = messenger.showSnackBar(SnackBar(
        onVisible: onVisible,
        content: Text(failed, maxLines: 4, overflow: TextOverflow.ellipsis)));
    close = bar.close;
    bar.closed.then((_) => onClosed());
    return;
  }
  void dismiss() {
    messenger.hideCurrentMaterialBanner();
    UnsentMessages.forget(message);
  }

  final banner = messenger.showMaterialBanner(MaterialBanner(
    onVisible: onVisible,
    content: Text('$failed\n${message.plaintext}',
        maxLines: 4, overflow: TextOverflow.ellipsis),
    actions: [
      TextButton(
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
        onPressed: () {
          MessageClipboard.copy(message.plaintext);
          dismiss();
        },
        child: Text(text.t('copy')),
      ),
      TextButton(onPressed: dismiss, child: Text(text.t('close'))),
    ],
  ));
  close = banner.close;
  banner.closed.then((_) => onClosed());
}
