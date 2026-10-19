#!/usr/bin/env bash
# 生成「表情」贴纸组：从 Microsoft Fluent Emoji（MIT）下载 3D 版 PNG（256x256），
# 转成 WebP 放到 frontend/assets/stickers/emoji/<id>.webp，并带上原许可证。
# 依赖：curl、cwebp（brew install webp）。
# 用法：bash tool/stickers/fetch_emoji_pack.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/../../assets/stickers/emoji"
# 固定上游提交，重跑结果不随上游变化；要更新素材时改这里
REV="1ffb34c752ecf5d402f04cfb4b392c77f57c54bc"
BASE="https://raw.githubusercontent.com/microsoft/fluentui-emoji/$REV"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# 贴纸 id | 仓库里的路径（顺序即面板里的顺序，改动要和 lib/models/sticker.dart 保持一致）
ITEMS=(
  "joy|Face with tears of joy/3D/face_with_tears_of_joy_3d.png"
  "rofl|Rolling on the floor laughing/3D/rolling_on_the_floor_laughing_3d.png"
  "heart_eyes|Smiling face with heart-eyes/3D/smiling_face_with_heart-eyes_3d.png"
  "kiss|Face blowing a kiss/3D/face_blowing_a_kiss_3d.png"
  "cool|Smiling face with sunglasses/3D/smiling_face_with_sunglasses_3d.png"
  "thinking|Thinking face/3D/thinking_face_3d.png"
  "sob|Loudly crying face/3D/loudly_crying_face_3d.png"
  "holding_tears|Face holding back tears/3D/face_holding_back_tears_3d.png"
  "pout|Pouting face/3D/pouting_face_3d.png"
  "scream|Face screaming in fear/3D/face_screaming_in_fear_3d.png"
  "partying|Partying face/3D/partying_face_3d.png"
  "sleeping|Sleeping face/3D/sleeping_face_3d.png"
  "eye_roll|Face with rolling eyes/3D/face_with_rolling_eyes_3d.png"
  "hug|Hugging face/3D/hugging_face_3d.png"
  "melting|Melting face/3D/melting_face_3d.png"
  "salute|Saluting face/3D/saluting_face_3d.png"
  "zany|Zany face/3D/zany_face_3d.png"
  "pray|Folded hands/Default/3D/folded_hands_3d_default.png"
  "thumbs_up|Thumbs up/Default/3D/thumbs_up_3d_default.png"
  "clap|Clapping hands/Default/3D/clapping_hands_3d_default.png"
  "fire|Fire/3D/fire_3d.png"
  "red_heart|Red heart/3D/red_heart_3d.png"
  "party_popper|Party popper/3D/party_popper_3d.png"
  "hundred|Hundred points/3D/hundred_points_3d.png"
)

mkdir -p "$OUT"
for item in "${ITEMS[@]}"; do
  id="${item%%|*}"
  src="${item#*|}"
  url="$BASE/assets/$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$src")"
  curl -sSfL -o "$TMP/$id.png" "$url"
  if ! file "$TMP/$id.png" | grep -q "PNG image data, 256 x 256"; then
    echo "✗ $id 不是 256x256 PNG：$url" >&2
    exit 1
  fi
  cwebp -quiet -q 92 -alpha_q 100 -m 6 "$TMP/$id.png" -o "$OUT/$id.webp"
done
curl -sSfL -o "$OUT/LICENSE-fluentui-emoji.txt" "$BASE/LICENSE"
echo "生成 ${#ITEMS[@]} 张贴纸 → $OUT"
