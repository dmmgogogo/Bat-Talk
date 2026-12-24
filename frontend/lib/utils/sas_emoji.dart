// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 安全校验短码（SAS, Short Authentication String）的 emoji 表与映射。
///
/// 用途：通话双方各自算出同一份摘要，再映射成同一串 emoji（见
/// services/e2ee/call_session.dart，绑定当次通话）。两端显示一致 → 密钥协商未被
/// 中间人替换（Signal/Telegram 同款做法）。
///
/// 本文件只含**公开、固定**的映射表——不涉及任何密钥。两端用同一张表，
/// 从相同 digest 得到相同 emoji。表长 N=96、展示 6 个 → 熵 ≈ 6·log2(96) ≈ 39 bit。
/// 取 6 个而非 4 个：4 个仅 ~26 bit，能同时替换两端公钥的攻击者可离线枚举自己的
/// 密钥对凑出一致短码（~2^26 次 ECDH，服务器级算力可行）；39 bit 已高于
/// Telegram 通话短码（4×log2(333)≈33 bit）。映射对任意 N/count 成立。
library;

const List<String> kSasEmoji = [
  '🐶', '🐱', '🐭', '🐹', '🐰', '🦊', '🐻', '🐼', '🐨', '🐯', '🦁', '🐮',
  '🐷', '🐸', '🐵', '🐔', '🐧', '🦉', '🦆', '🦄', '🐝', '🐢', '🐙', '🦋',
  '🦇', '🐺', '🐬', '🐳', '🦀', '🐴', '🐗', '🦓', '🦒', '🐘', '🦔', '🐌',
  '🍎', '🍊', '🍋', '🍌', '🍉', '🍇', '🍓', '🍒', '🥝', '🍍', '🥥', '🥕',
  '🌽', '🍄', '🍅', '🌶', '🍔', '🍟', '🍕', '🥨', '🍦', '🍩', '🍪', '🎂',
  '🍫', '☕', '🍺', '🌸', '🌹', '🌻', '🌵', '🌲', '🍀', '🌙', '⭐', '🔥',
  '🌈', '⚡', '❄', '⛄', '💧', '🌍', '💎', '👑', '🔑', '🔒', '🎈', '🎁',
  '⌚', '📱', '💻', '📷', '📺', '⏰', '💡', '🔋', '🎸', '🎧', '⚽', '🚗',
];

/// 从摘要字节派生 [count] 个 SAS emoji。每个 emoji 取摘要中 2 个字节拼成索引再 mod 表长。
/// 纯确定性：相同 digest → 相同结果。digest 至少需 count*2 字节（SHA-256 的 32 字节足够）。
List<String> sasEmojiFromDigest(List<int> digest, {int count = 6}) {
  final out = <String>[];
  for (var i = 0; i < count; i++) {
    final hi = digest[(i * 2) % digest.length] & 0xff;
    final lo = digest[(i * 2 + 1) % digest.length] & 0xff;
    final idx = ((hi << 8) | lo) % kSasEmoji.length;
    out.add(kSasEmoji[idx]);
  }
  return out;
}
