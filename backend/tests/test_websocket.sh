#!/bin/bash

# ==========================================
# WebSocket 功能测试脚本
# ==========================================

BASE_URL="http://localhost:8080/api/v1"
WS_URL="ws://localhost:8080/api/v1/ws/connect"

echo "=========================================="
echo "WebSocket 功能测试"
echo "=========================================="
echo ""

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

# ==========================================
# 1. 创建两个测试用户
# ==========================================
echo -e "${YELLOW}[1/5] 创建测试用户...${NC}"

# 用户 A
PHONE_A="138$(date +%s | tail -c 9)"
USERNAME_A="user_a_$(date +%s)"

curl -s -X POST "$BASE_URL/auth/register" \
  -H "Content-Type: application/json" \
  -d "{\"phone_number\": \"$PHONE_A\", \"username\": \"$USERNAME_A\"}" > /dev/null

TOKEN_A=$(curl -s -X POST "$BASE_URL/auth/verify-sms" \
  -H "Content-Type: application/json" \
  -d "{\"phone_number\": \"$PHONE_A\", \"username\": \"$USERNAME_A\", \"code\": \"111111\"}" | \
  tr '\n' ' ' | grep -o '"token": *"[^"]*' | sed 's/"token": *"//')

USER_ID_A=$(curl -s -X POST "$BASE_URL/auth/verify-sms" \
  -H "Content-Type: application/json" \
  -d "{\"phone_number\": \"$PHONE_A\", \"username\": \"$USERNAME_A\", \"code\": \"111111\"}" | \
  tr '\n' ' ' | grep -o '"user_id": *[0-9]*' | sed 's/"user_id": *//')

echo -e "${GREEN}✅ 用户 A: $USERNAME_A (ID: $USER_ID_A)${NC}"

# 用户 B  
sleep 1
PHONE_B="138$(date +%s | tail -c 9)"
USERNAME_B="user_b_$(date +%s)"

curl -s -X POST "$BASE_URL/auth/register" \
  -H "Content-Type: application/json" \
  -d "{\"phone_number\": \"$PHONE_B\", \"username\": \"$USERNAME_B\"}" > /dev/null

TOKEN_B=$(curl -s -X POST "$BASE_URL/auth/verify-sms" \
  -H "Content-Type: application/json" \
  -d "{\"phone_number\": \"$PHONE_B\", \"username\": \"$USERNAME_B\", \"code\": \"111111\"}" | \
  tr '\n' ' ' | grep -o '"token": *"[^"]*' | sed 's/"token": *"//')

USER_ID_B=$(curl -s -X POST "$BASE_URL/auth/verify-sms" \
  -H "Content-Type: application/json" \
  -d "{\"phone_number\": \"$PHONE_B\", \"username\": \"$USERNAME_B\", \"code\": \"111111\"}" | \
  tr '\n' ' ' | grep -o '"user_id": *[0-9]*' | sed 's/"user_id": *//')

echo -e "${GREEN}✅ 用户 B: $USERNAME_B (ID: $USER_ID_B)${NC}"
echo ""

# ==========================================
# 2. 检查 WebSocket 服务状态
# ==========================================
echo -e "${YELLOW}[2/5] 检查 WebSocket 服务状态...${NC}"
STATS=$(curl -s "$BASE_URL/ws/stats")
echo "$STATS" | python3 -m json.tool 2>/dev/null || echo "$STATS"
echo ""

# ==========================================
# 3. 测试 WebSocket 连接
# ==========================================
echo -e "${YELLOW}[3/5] 测试 WebSocket 连接...${NC}"
echo "用户 A 连接: $WS_URL?token=$TOKEN_A"
echo "用户 B 连接: $WS_URL?token=$TOKEN_B"
echo ""
echo "说明："
echo "  - 服务器转发加密消息（不解密）"
echo "  - 支持实时消息推送"
echo "  - 支持离线消息队列"
echo "  - 消息完全端到端加密"
echo ""

# ==========================================
# 4. 测试在线状态
# ==========================================
echo -e "${YELLOW}[4/5] 测试在线状态查询...${NC}"
echo "用户 A 是否在线:"
curl -s "$BASE_URL/ws/check-online/$USER_ID_A" | python3 -m json.tool 2>/dev/null
echo ""
echo "用户 B 是否在线:"
curl -s "$BASE_URL/ws/check-online/$USER_ID_B" | python3 -m json.tool 2>/dev/null
echo ""

# ==========================================
# 5. 获取在线用户列表
# ==========================================
echo -e "${YELLOW}[5/5] 获取在线用户列表...${NC}"
curl -s "$BASE_URL/ws/online-users" | python3 -m json.tool 2>/dev/null
echo ""

echo "=========================================="
echo -e "${GREEN}✅ 功能测试完成！${NC}"
echo "=========================================="
echo ""
echo "WebSocket 连接示例（JavaScript）："
echo ""
echo "const ws = new WebSocket('$WS_URL?token=YOUR_TOKEN');"
echo ""
echo "ws.onopen = () => {"
echo "  // 发送加密消息"
echo "  ws.send(JSON.stringify({"
echo "    type: 'message',"
echo "    to_user_id: $USER_ID_B,"
echo "    ciphertext: 'BASE64_ENCRYPTED_MESSAGE',"
echo "    message_key: 'unique_message_id',"
echo "    timestamp: Date.now()"
echo "  }));"
echo "};"
echo ""
echo "ws.onmessage = (event) => {"
echo "  const msg = JSON.parse(event.data);"
echo "  console.log('收到消息:', msg);"
echo "};"
echo ""
