import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../services/device_identity.dart';
import '../../../../services/e2ee/message_codec_v3.dart' show newMessageId;
import '../../../../services/signal_protocol_service.dart';
import '../../../i18n/app_text.dart';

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

/// 一条要发送的消息的随机 id：v3 用它做 mid，同时作为 client_msg_id 让服务端去重。
class OutgoingId {
  OutgoingId() : mid = newMessageId();

  final Uint8List mid;

  String get hex =>
      [for (final b in mid) b.toRadixString(16).padLeft(2, '0')].join();
}

/// 发送失败的消息的 id。失败可能只是没收到响应、服务端已经存了，
/// 再发同样的内容时沿用，服务端就不会存成两条。只在内存里。
class UnsentIds {
  UnsentIds._();

  static final _failed = <String, List<(OutgoingId, DateTime)>>{};

  /// 过了这么久再发同样的内容，当成新消息。
  static const _keep = Duration(hours: 1);

  static String _key(String conversation, int type, String plaintext) =>
      '$conversation|$type|$plaintext';

  /// 同样的内容失败过就取出那个 id，否则生成新的。
  static OutgoingId take(String conversation, int type, String plaintext) {
    final key = _key(conversation, type, plaintext);
    final ids = _failed[key];
    ids?.removeWhere((e) => DateTime.now().difference(e.$2) > _keep);
    if (ids == null || ids.isEmpty) {
      _failed.remove(key);
      return OutgoingId();
    }
    final id = ids.removeAt(0).$1;
    if (ids.isEmpty) _failed.remove(key);
    return id;
  }

  static void keep(
      String conversation, int type, String plaintext, OutgoingId id) {
    (_failed[_key(conversation, type, plaintext)] ??= [])
        .add((id, DateTime.now()));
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
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      _missed = true;
      return;
    }
    _timer ??= Timer(const Duration(seconds: 2), () {
      _timer = null;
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
class ComposerDraft {
  ComposerDraft(this._controller);

  final TextEditingController _controller;

  /// 上次放回去的内容。输入框里还是它，说明用户没有再输入。
  String? _putBack;

  String take() {
    final text = _controller.text.trim();
    _controller.clear();
    _putBack = null;
    return text;
  }

  /// 输入框是空的才放回，返回是否放回了。接连几条失败时依次接在后面；
  /// 用户新输入的不动。
  bool putBack(String text) {
    final current = _controller.text;
    if (current.isNotEmpty && current != _putBack) return false;
    final restored = current.isEmpty ? text : '$current\n$text';
    _controller.value = TextEditingValue(
      text: restored,
      selection: TextSelection.collapsed(offset: restored.length),
    );
    _putBack = restored;
    return true;
  }
}

/// 提示发送失败。[unsent] 是没能放回输入框的原文：别处已经没有了，
/// 一直显示到用户复制或关闭，有几条就依次显示。
void showSendFailure(
    ScaffoldMessengerState messenger, AppText text, String reason,
    {String? unsent}) {
  if (!messenger.mounted) return;
  final failed = '${text.t('send_failed')}: $reason';
  if (unsent == null) {
    messenger.showSnackBar(SnackBar(
        content: Text(failed, maxLines: 4, overflow: TextOverflow.ellipsis)));
    return;
  }
  messenger.showMaterialBanner(MaterialBanner(
    content: Text('$failed\n$unsent',
        maxLines: 4, overflow: TextOverflow.ellipsis),
    actions: [
      TextButton(
        onPressed: () {
          Clipboard.setData(ClipboardData(text: unsent));
          messenger.hideCurrentMaterialBanner();
        },
        child: Text(text.t('copy')),
      ),
      TextButton(
        onPressed: messenger.hideCurrentMaterialBanner,
        child: Text(text.t('close')),
      ),
    ],
  ));
}
