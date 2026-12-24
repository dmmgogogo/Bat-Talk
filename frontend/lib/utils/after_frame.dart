// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/widgets.dart';

/// 下一帧画完后执行 [action]。
///
/// `addPostFrameCallback` 自己不会请求新的一帧：界面静止时没有下一帧，
/// [action] 会一直不执行。不在构建过程中登记的都要用这个。
void afterNextFrame(VoidCallback action) {
  WidgetsBinding.instance
    ..addPostFrameCallback((_) => action())
    ..ensureVisualUpdate();
}
