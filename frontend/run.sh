#!/bin/bash

echo "==================================="
echo "Secure Chat Frontend - Quick Start"
echo "==================================="
echo ""

# 检查 Flutter 是否安装
if ! command -v flutter &> /dev/null; then
    echo "❌ Flutter 未安装，请先安装 Flutter"
    echo "   访问: https://flutter.dev/docs/get-started/install"
    exit 1
fi

echo "✅ Flutter 已安装"
flutter --version
echo ""

# 进入前端目录
cd "$(dirname "$0")" || exit

# 安装依赖
echo "📦 正在安装依赖..."
flutter pub get

if [ $? -ne 0 ]; then
    echo "❌ 依赖安装失败"
    exit 1
fi

echo "✅ 依赖安装成功"
echo ""

# 生成代码（Hive 模型）
echo "🔧 正在生成代码..."
flutter pub run build_runner build --delete-conflicting-outputs

if [ $? -ne 0 ]; then
    echo "⚠️  代码生成失败（可能是首次运行，这是正常的）"
else
    echo "✅ 代码生成成功"
fi
echo ""

# 检查后端是否运行
echo "🔍 检查后端服务..."
if curl -s http://localhost:8080/api/v1/auth/register > /dev/null 2>&1; then
    echo "✅ 后端服务运行正常"
else
    echo "⚠️  后端服务未运行，请先启动后端"
    echo "   cd ../backend && go run main.go"
fi
echo ""

# 列出可用设备
echo "📱 可用设备:"
flutter devices
echo ""

# 询问运行平台
echo "请选择运行平台:"
echo "1) iOS 模拟器"
echo "2) Android 模拟器"
echo "3) Chrome (Web)"
echo "4) 查看日志"
echo "5) 退出"
echo ""

read -p "请输入选项 (1-5): " choice

case $choice in
    1)
        echo "🚀 启动 iOS 模拟器..."
        # 查找第一个可用的 iOS 模拟器
        IOS_DEVICE=$(flutter devices | grep "ios" | grep "simulator" | head -n 1 | awk -F '•' '{print $2}' | xargs)
        if [ -z "$IOS_DEVICE" ]; then
            echo "❌ 未找到 iOS 模拟器"
            exit 1
        fi
        echo "   使用设备: $IOS_DEVICE"
        flutter run -d "$IOS_DEVICE"
        ;;
    2)
        echo "🚀 启动 Android 模拟器..."
        flutter run -d android
        ;;
    3)
        echo "🚀 启动 Chrome（使用持久化配置目录）..."
        CHROME_PROFILE="$(pwd)/.chrome-profile"
        mkdir -p "$CHROME_PROFILE"
        flutter run -d chrome --web-port=8090 --web-browser-flag="--user-data-dir=$CHROME_PROFILE"
        ;;
    4)
        echo "📋 查看日志..."
        flutter logs
        ;;
    5)
        echo "👋 退出"
        exit 0
        ;;
    *)
        echo "❌ 无效选项"
        exit 1
        ;;
esac
