// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/foundation.dart';

import 'unsent_messages.dart';

/// 一个会话里没发出的文字。聊天页的输入框直接读写它，页面关掉后留着，回来时恢复。
class ChatDraft extends ChangeNotifier {
  String _text = '';
  String get text => _text;

  /// 发送失败放回来的消息和拼成的内容。原封不动再发才算重发；改过或清空就解除。
  List<OutgoingMessage> _unsent = [];
  String? _putBack;

  /// 输入框的内容变了。
  void edit(String text) {
    if (text == _text) return;
    _text = text;
    if (_putBack != null && text != _putBack) _unbind();
    notifyListeners();
  }

  /// 取走去发送。只放回过一条而且没改过时返回原来的消息，几条拼在一起的算新消息。
  OutgoingMessage? take() {
    final resend = _unsent.length == 1 ? _unsent.single : null;
    if (resend != null) {
      resend.removeFromInput = null;
      _unsent = [];
      _putBack = null;
    }
    edit('');
    return resend;
  }

  /// 空着才放回，返回是否放回了。接连几条失败时依次接在后面；用户新输入的不动。
  bool putBack(OutgoingMessage message) {
    if (_text.isNotEmpty && _text != _putBack) return false;
    message.removeFromInput =
        () => _setUnsent([..._unsent]..remove(message));
    _setUnsent([..._unsent, message]);
    return true;
  }

  void _setUnsent(List<OutgoingMessage> unsent) {
    _unsent = unsent;
    _text = unsent.map((m) => m.plaintext).join('\n');
    _putBack = unsent.isEmpty ? null : _text;
    notifyListeners();
  }

  void _unbind() {
    for (final m in _unsent) {
      m.removeFromInput = null;
      UnsentMessages.forget(m);
    }
    _unsent = [];
    _putBack = null;
  }
}

typedef _Key = ({int userId, bool isGroup, int id});

/// 各会话的草稿。是明文，只放内存、不落盘，按账号分开，退出登录时清空。
class ChatDrafts {
  ChatDrafts._();

  static final _all = <_Key, ChatDraft>{};
  static final _changes = _Changes();

  /// 任何一个草稿变了，会话列表用。
  static Listenable get changes => _changes;

  /// [id] 私聊是联系人 id，群聊是群 id。没有登录时返回的不保存。
  static ChatDraft of(int? userId, {required bool isGroup, required int id}) {
    if (userId == null) return ChatDraft();
    return _all.putIfAbsent((userId: userId, isGroup: isGroup, id: id),
        () => ChatDraft()..addListener(_changes.notify));
  }

  static String textOf(int? userId, {required bool isGroup, required int id}) =>
      userId == null
          ? ''
          : _all[(userId: userId, isGroup: isGroup, id: id)]?.text ?? '';

  /// 清空全部。还没关掉的聊天页拿着的那份从此不再保存。
  static void clear() {
    final drafts = _all.values.toList();
    _all.clear();
    for (final draft in drafts) {
      draft.edit('');
      draft.removeListener(_changes.notify);
    }
  }
}

class _Changes extends ChangeNotifier {
  void notify() => notifyListeners();
}
