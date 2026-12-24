// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../services/contact_key_service.dart';
import '../services/signal_protocol_service.dart';

/// 联系人公钥状态（只读本机记录，记录变化时自动更新）
final contactKeyStateProvider =
    Provider.autoDispose.family<ContactKeyState, int>((ref, contactUserId) {
  final keys = SignalProtocolService().contactKeys;
  final sub = keys.changes
      .where((id) => id == contactUserId)
      .listen((_) => ref.invalidateSelf());
  ref.onDispose(sub.cancel);
  return keys.stateOf(contactUserId);
});
