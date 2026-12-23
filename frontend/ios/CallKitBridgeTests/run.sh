#!/bin/bash
# CallKitBridge、CallKitAudio 的逻辑测试，在 Mac 上直接跑：frontend/ios/CallKitBridgeTests/run.sh
# 编译的是真实源码，Flutter 和 WebRTC 用 stubs 里的桩，不启动应用、不联网。
# 可以传一个目录，测那里面的两个源文件（做反例用）。
set -e
here=$(cd "$(dirname "$0")" && pwd)
source_dir=$(cd "${1:-$here/../Runner}" && pwd)
out=$(mktemp -d)
trap 'rm -r "$out"' EXIT
sdk=$(xcrun --sdk macosx --show-sdk-path)
flags=(-target "$(uname -m)-apple-ios16.6-macabi" -sdk "$sdk" -swift-version 5
  -Fsystem "$sdk/System/iOSSupport/System/Library/Frameworks")
cd "$out"
for module in Flutter WebRTC; do
  xcrun swiftc "${flags[@]}" -parse-as-library -emit-module -emit-library -static \
    -module-name "$module" "$here/stubs/$module.swift" -o "lib$module.a"
done
xcrun swiftc "${flags[@]}" -I . -L . -lFlutter -lWebRTC \
  "$source_dir/CallKitBridge.swift" "$source_dir/CallKitAudio.swift" "$here/main.swift" -o tests
./tests "$out" &
pid=$!
code=0
wait "$pid" || code=$?
# 系统偏好存储清空后仍会留一个空文件
rm -f "$HOME/Library/Preferences/callkit.bridge.test.$pid.plist"
exit "$code"
