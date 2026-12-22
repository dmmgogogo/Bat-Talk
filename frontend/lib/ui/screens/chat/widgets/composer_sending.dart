import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../services/device_identity.dart';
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
