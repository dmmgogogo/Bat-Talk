#!/bin/bash

# Flutter iOS 构建修复脚本
set -e

echo "🧹 清理项目..."

# 1. 清理 Flutter
flutter clean

# 2. 删除 iOS 相关缓存
rm -rf ios/Pods
rm -rf ios/.symlinks
rm -rf ios/Flutter/Flutter.framework
rm -rf ios/Flutter/Flutter.podspec
rm -rf ios/Podfile.lock
rm -rf ~/Library/Developer/Xcode/DerivedData/*

# 3. 重新安装依赖
echo "📦 重新安装 Flutter 依赖..."
flutter pub get

# 4. 重新安装 CocoaPods
echo "🍎 重新安装 CocoaPods..."
cd ios
pod deintegrate
pod install
cd ..

echo "✅ 修复完成！现在可以重新运行应用了。"

flutter build ios --release
open ios/Runner.xcworkspace