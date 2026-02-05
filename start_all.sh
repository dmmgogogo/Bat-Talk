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
flutter run -d chrome --web-port=8090 &
FLUTTER1_PID=$!
cd ..

sleep 5

# 启动前端实例2
# echo "🌐 启动前端实例2 (端口 8091)..."
# cd frontend
# flutter run -d chrome --web-port=8091 &
# FLUTTER2_PID=$!
# cd ..

# echo "🌐 启动前端实例2 (端口 8091)..."
cd frontend
flutter run -d  &
FLUTTER2_PID=$!
cd ..

echo ""
echo "✅ 所有服务已启动！"
echo "📍 访问地址:"
echo "   - 用户1: http://localhost:8090"
# echo "   - 用户2: http://localhost:8091"
echo "   - 后端: http://localhost:8080"
echo ""
echo "按 Ctrl+C 停止所有服务"

# 等待用户中断
trap "echo '🛑 停止所有服务...'; kill $BACKEND_PID $FLUTTER1_PID $FLUTTER2_PID; exit" INT
wait
