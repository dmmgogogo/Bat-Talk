// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/widgets.dart' show StringCharacters;

/// 超过 [max] 个字符时截断并加省略号。按完整字符截，不会把 emoji 切成两半：
/// 半个 emoji 会让 Text 渲染报错。
String truncatePreview(String text, int max) {
  final chars = text.characters;
  return chars.length > max ? '${chars.take(max)}...' : text;
}

final RegExp _loneSurrogates = RegExp(r'[\ud800-\udfff]', unicode: true);

/// 去掉不成对的代理项（半个 emoji）。对方在 JSON 里能写出来，Text 渲染时会报错。
String removeLoneSurrogates(String text) =>
    text.replaceAll(_loneSurrogates, '');
