#!/bin/bash

# ==========================================
# WebSocket 功能测试脚本
#
# 用法：bash backend/tests/test_websocket.sh
#       BASE_URL=http://127.0.0.1:18080/api/v1 bash backend/tests/test_websocket.sh
# 任一步失败都以非 0 退出，不会再打印「功能测试完成」。
# ==========================================

set -euo pipefail

BASE_URL="${BASE_URL:-http://localhost:8080/api/v1}"
# http → ws、https → wss
WS_URL="${BASE_URL/http/ws}/ws/connect"

echo "=========================================="
echo "WebSocket 功能测试"
echo "=========================================="
echo ""

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

fail() {
  echo -e "${RED}❌ $*${NC}" >&2
  exit 1
}

# json_get <JSON> <点分路径>：取不到（或不是 JSON）时输出空串
json_get() {
  python3 -c '
import json, sys
try:
    d = json.loads(sys.argv[1])
except ValueError:
    sys.exit(0)
for k in sys.argv[2].split("."):
    d = d.get(k) if isinstance(d, dict) else None
print("" if d is None else d)
' "$1" "$2"
}

# solve_math <题目>：算出口算题答案，如 "15 ÷ 3 = ?" → 5
solve_math() {
  python3 -c '
import re, sys
m = re.match(r"\s*(\d+)\s*([+\-×÷])\s*(\d+)", sys.argv[1])
if not m:
    sys.exit(1)
a, op, b = int(m.group(1)), m.group(2), int(m.group(3))
print({"+": a + b, "-": a - b, "×": a * b, "÷": a // b}[op])
' "$1"
}

# create_user <标签>：口算题 → verify-sms 注册，结果写入 CREATED_ID / CREATED_TOKEN / CREATED_USERNAME。
# 注册要先拿口算题（math_token 绑定手机号）；verify-sms 只能调一次，再调就是「手机号已注册」。
create_user() {
  local label="$1" phone username password resp problem math_token answer
  phone="139$(printf '%08d' $(( (RANDOM * 32768 + RANDOM) % 100000000 )))"
  username="ws_${label}_$(date +%s)${RANDOM}"
  # 密码每次随机生成：强度规则要求够长、不能全是数字、不能含手机号
  password="WsTest-$(openssl rand -hex 6)"

  resp=$(curl -s -X POST "$BASE_URL/auth/math-challenge" \
    -H "Content-Type: application/json" \
    -d "{\"phone_number\": \"$phone\", \"scene\": \"register\"}") \
    || fail "请求 $BASE_URL/auth/math-challenge 失败，后端是否在运行？"
  problem=$(json_get "$resp" data.problem)
  math_token=$(json_get "$resp" data.math_token)
  [ -n "$problem" ] && [ -n "$math_token" ] || fail "用户 $label 获取口算题失败: $(json_get "$resp" msg)"
  answer=$(solve_math "$problem") || fail "用户 $label 无法解析口算题: $problem"

  resp=$(curl -s -X POST "$BASE_URL/auth/verify-sms" \
    -H "Content-Type: application/json" \
    -d "{\"phone_number\": \"$phone\", \"username\": \"$username\", \"answer\": $answer, \"math_token\": \"$math_token\", \"password\": \"$password\"}") \
    || fail "请求 $BASE_URL/auth/verify-sms 失败"
  [ "$(json_get "$resp" code)" = "200" ] || fail "用户 $label 注册失败: code=$(json_get "$resp" code) msg=$(json_get "$resp" msg)"

  CREATED_ID=$(json_get "$resp" data.user_id)
  CREATED_TOKEN=$(json_get "$resp" data.token)
  CREATED_USERNAME="$username"
  [ -n "$CREATED_ID" ] && [ -n "$CREATED_TOKEN" ] || fail "用户 $label 注册响应缺少 user_id 或 token"
}

# ws_status <token> <device_id>：发起 WebSocket 握手，输出 HTTP 状态码（101 = 升级成功）。
# 升级成功后连接会一直保持，靠 --max-time 断开，curl 因此以超时退出，状态码照常输出。
ws_status() {
  curl -s --http1.1 -o /dev/null -w '%{http_code}' --max-time 2 \
    -H "Connection: Upgrade" -H "Upgrade: websocket" \
    -H "Sec-WebSocket-Version: 13" -H "Sec-WebSocket-Key: $(openssl rand -base64 16)" \
    "$BASE_URL/ws/connect?token=$1&device_id=$2" || true
}

# ==========================================
# 1. 创建两个测试用户
# ==========================================
echo -e "${YELLOW}[1/2] 创建测试用户...${NC}"

create_user a
USER_ID_A="$CREATED_ID"
TOKEN_A="$CREATED_TOKEN"
USERNAME_A="$CREATED_USERNAME"
echo -e "${GREEN}✅ 用户 A: $USERNAME_A (ID: $USER_ID_A)${NC}"

create_user b
USER_ID_B="$CREATED_ID"
TOKEN_B="$CREATED_TOKEN"
USERNAME_B="$CREATED_USERNAME"
echo -e "${GREEN}✅ 用户 B: $USERNAME_B (ID: $USER_ID_B)${NC}"
echo ""

# ==========================================
# 2. 测试 WebSocket 连接
# ==========================================
echo -e "${YELLOW}[2/2] 测试 WebSocket 连接...${NC}"

STATUS=$(ws_status "$TOKEN_A" ws-test-a)
[ "$STATUS" = "101" ] || fail "用户 A 握手应返回 101，实际 $STATUS"
echo -e "${GREEN}✅ 用户 A 握手成功 (101)${NC}"

STATUS=$(ws_status "$TOKEN_B" ws-test-b)
[ "$STATUS" = "101" ] || fail "用户 B 握手应返回 101，实际 $STATUS"
echo -e "${GREEN}✅ 用户 B 握手成功 (101)${NC}"

# 反例：无效 token 必须被拒绝，否则上面的 101 说明不了鉴权生效
STATUS=$(ws_status "invalid-token" ws-test-x)
[ "$STATUS" = "401" ] || fail "无效 token 握手应返回 401，实际 $STATUS"
echo -e "${GREEN}✅ 无效 token 被拒绝 (401)${NC}"
echo ""

echo "用户 A 连接: $WS_URL?token=$TOKEN_A"
echo "用户 B 连接: $WS_URL?token=$TOKEN_B"
echo ""
echo "说明："
echo "  - 服务器转发加密消息（不解密）"
echo "  - 支持实时消息推送"
echo "  - 支持离线消息队列"
echo "  - 消息完全端到端加密"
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
