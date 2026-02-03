#!/bin/bash

# ==========================================
# WebSocket 并发压力测试脚本
# ==========================================

BASE_URL="http://localhost:8080/api/v1"
WS_URL="ws://localhost:8080/api/v1/ws/connect"

echo "=========================================="
echo "WebSocket 并发压力测试"
echo "=========================================="
echo ""

# 颜色输出
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# ==========================================
# 1. 创建测试用户
# ==========================================
echo -e "${YELLOW}[1/4] 创建测试用户...${NC}"
PHONE="138$(date +%s | tail -c 9)"
USERNAME="benchmark_$(date +%s)"

curl -s -X POST "$BASE_URL/auth/register" \
  -H "Content-Type: application/json" \
  -d "{\"phone_number\": \"$PHONE\", \"username\": \"$USERNAME\"}" > /dev/null

TOKEN=$(curl -s -X POST "$BASE_URL/auth/verify-sms" \
  -H "Content-Type: application/json" \
  -d "{\"phone_number\": \"$PHONE\", \"username\": \"$USERNAME\", \"code\": \"111111\"}" | \
  tr '\n' ' ' | grep -o '"token": *"[^"]*' | sed 's/"token": *"//')

if [ -z "$TOKEN" ]; then
  echo -e "${RED}❌ 创建测试用户失败${NC}"
  exit 1
fi

echo -e "${GREEN}✅ 测试用户创建成功${NC}"
echo "  用户名: $USERNAME"
echo "  Token: ${TOKEN:0:50}..."
echo ""

# ==========================================
# 2. 预热测试（100 连接）
# ==========================================
echo -e "${YELLOW}[2/4] 预热测试 (100 连接)...${NC}"
cd /Users/you/Documents/work/Github/private-chat-app/backend/tests
go run ws_bench.go -c 100 -d 10s -r 10 -token "$TOKEN" 2>&1 | tail -15
echo ""

# ==========================================
# 3. 中等负载测试（1000 连接）
# ==========================================
echo -e "${YELLOW}[3/4] 中等负载测试 (1000 连接)...${NC}"
go run ws_bench.go -c 1000 -d 30s -r 10 -token "$TOKEN" 2>&1 | tail -15
echo ""

# ==========================================
# 4. 高负载测试（10000+ 消息/秒）
# ==========================================
echo -e "${YELLOW}[4/4] 高负载测试 (10000+ 消息/秒)...${NC}"
go run ws_bench.go -c 2000 -d 60s -r 6 -token "$TOKEN" 2>&1 | tail -20

echo ""
echo "=========================================="
echo -e "${GREEN}✅ 所有测试完成！${NC}"
echo "=========================================="
echo ""
echo "查看服务器日志："
echo "  tail -f /tmp/websocket_test.log"
echo ""
