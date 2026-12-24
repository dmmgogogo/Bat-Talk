// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 内置贴纸（参照 Telegram 的贴纸组）。
///
/// 贴纸图片打包在 App 资源里（assets/stickers/<组 id>/<贴纸 id>.webp），
/// 消息里只传「组 id + 贴纸 id」，接收方从本地资源渲染，服务端不存图片。
/// 图片由 tool/stickers/ 下的脚本生成，增删贴纸要和脚本保持一致。
class StickerPack {
  final String id;
  final List<String> stickerIds;

  const StickerPack(this.id, this.stickerIds);

  List<StickerRef> get stickers =>
      [for (final s in stickerIds) StickerRef(id, s)];
}

class StickerRef {
  final String packId;
  final String stickerId;

  const StickerRef(this.packId, this.stickerId);

  String get assetPath => 'assets/stickers/$packId/$stickerId.webp';

  /// 本机存储（最近使用）用的键，和消息明文里的写法一致：`组id/贴纸id`。
  String get key => '$packId/$stickerId';

  static StickerRef? fromKey(String key) {
    final parts = key.split('/');
    if (parts.length != 2) return null;
    return StickerCatalog.find(parts[0], parts[1]);
  }

  @override
  bool operator ==(Object other) =>
      other is StickerRef &&
      other.packId == packId &&
      other.stickerId == stickerId;

  @override
  int get hashCode => Object.hash(packId, stickerId);

  @override
  String toString() => key;
}

class StickerCatalog {
  /// 自己画的蝙蝠角色（tool/stickers/gen_bat_stickers.py）。
  static const bat = StickerPack('bat', [
    'hi', 'ok', 'like', 'love', 'laugh', 'cry', 'angry', 'shock', //
    'what', 'shy', 'night', 'hang', 'ping', 'thanks', 'cheer', 'speechless',
  ]);

  /// Microsoft Fluent Emoji 3D（MIT，tool/stickers/fetch_emoji_pack.sh）。
  static const emoji = StickerPack('emoji', [
    'joy', 'rofl', 'heart_eyes', 'kiss', 'cool', 'thinking', //
    'sob', 'holding_tears', 'pout', 'scream', 'partying', 'sleeping', //
    'eye_roll', 'hug', 'melting', 'salute', 'zany', 'pray', //
    'thumbs_up', 'clap', 'fire', 'red_heart', 'party_popper', 'hundred',
  ]);

  static const List<StickerPack> packs = [bat, emoji];

  /// 只认目录里有的组和贴纸；其余（比如新版本才有的组）返回 null，由界面显示占位。
  static StickerRef? find(String packId, String stickerId) {
    for (final pack in packs) {
      if (pack.id == packId && pack.stickerIds.contains(stickerId)) {
        return StickerRef(packId, stickerId);
      }
    }
    return null;
  }
}

/// 贴纸消息的明文格式：`[贴纸] 组id/贴纸id`，整段再走现有的端到端加密。
///
/// 不用 JSON：不认识贴纸类型的旧版本会把解密后的明文原样当文字显示，
/// 一句看得懂的话比一串花括号好。
class StickerCodec {
  static const String prefix = '[贴纸] ';

  static final RegExp _pattern =
      RegExp(r'^\[贴纸\] ([a-z0-9_]{1,32})/([a-z0-9_]{1,32})$');

  static String encode(StickerRef sticker) => '$prefix${sticker.key}';

  /// 解析失败、或组 / 贴纸不在本机目录里，都返回 null。
  static StickerRef? decode(String? plaintext) {
    if (plaintext == null) return null;
    final match = _pattern.firstMatch(plaintext);
    if (match == null) return null;
    return StickerCatalog.find(match.group(1)!, match.group(2)!);
  }
}

/// 最近使用：新的放最前、去重、最多 [max] 个。
List<String> pushRecentSticker(List<String> recent, String key,
    {int max = 20}) {
  return [key, ...recent.where((k) => k != key)].take(max).toList();
}
