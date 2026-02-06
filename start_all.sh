#!/bin/bash

echo "🚀 启动测试环境..."

# 启动后端
echo "📡 启动后端..."
cd backend
go run main.go &
BACKEND_PID=$!
cd ..

sleep 3

# 启动前端实例1
echo "🌐 启动前端实例1 (端口 8090)..."
cd frontend
flutter run -d chrome --web-port=8090 --web-browser-flag="--user-data-dir=$(pwd)/.chrome-profile"