#!/bin/bash

# 启动测试环境脚本

echo "🚀 启动测试环境..."

# 1. 确保后端在运行
echo "📡 检查后端服务..."
if ! curl -s http://localhost:8080/api/v1/auth/info > /dev/null 2>&1; then
    echo "⚠️  后端服务未运行，请先启动后端: cd backend && go run main.go"
    exit 1
fi
echo "✅ 后端服务正常"

# 2. 在后台启动两个 Flutter Web 实例
echo "🌐 启动 Flutter Web 实例..."

cd frontend

# 启动实例1 (端口 8090)
echo "  → 启动实例1 (端口 8090)..."
flutter run -d chrome --web-port=8090 > /tmp/flutter_8090.log 2>&1 &
PID1=$!
echo "    PID: $PID1"

sleep 5

# 启动实例2 (端口 8091)
echo "  → 启动实例2 (端口 8091)..."
flutter run -d chrome --web-port=8091 > /tmp/flutter_8091.log 2>&1 &
PID2=$!
echo "    PID: $PID2"

cd ..

# 3. 等待应用加载
echo "⏳ 等待应用加载..."
sleep 20

# 4. 检查应用是否可访问
echo "🔍 检查应用..."
for i in {1..10}; do
    if curl -s http://localhost:8090 > /dev/null 2>&1; then
        echo "✅ 实例1 (8090) 已就绪"
        break
    fi
    echo "  等待实例1... ($i/10)"
    sleep 2
done

for i in {1..10}; do
    if curl -s http://localhost:8091 > /dev/null 2>&1; then
        echo "✅ 实例2 (8091) 已就绪"
        break
    fi
    echo "  等待实例2... ($i/10)"
    sleep 2
done

# 5. 运行测试
echo ""
echo "🧪 运行端到端测试..."
node test_e2e.js

# 6. 清理
echo ""
echo "🧹 清理进程..."
kill $PID1 $PID2 2>/dev/null
echo "✅ 完成"
