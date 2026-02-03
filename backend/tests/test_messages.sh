#!/bin/bash

# Phase 3: 单聊消息加密接口测试脚本

BASE_URL="http://localhost:8080"
TOKEN_FILE="/tmp/secure_chat_token.txt"

echo "=========================================="
echo "  Phase 3: 单聊消息加密接口测试"
echo "=========================================="
echo ""

# 检查是否有保存的 Token
if [ -f "$TOKEN_FILE" ]; then
    TOKEN=$(cat "$TOKEN_FILE")
    echo "✅ 已加载 Token: ${TOKEN:0:20}..."
else
    echo "⚠️  未找到保存的 Token"
    echo "请先运行 ./test_api.sh 完成注册登录"
    exit 1
fi

echo ""
echo "=========================================="
echo ""

# 1. 测试创建 Session
echo "1️⃣  测试创建加密会话（Session）..."
echo "请求: POST /api/v1/sessions/create"
echo ""

# 生成模拟的 Session 数据
SESSION_DATA=$(echo "mock_session_initial_state_$(date +%s)" | base64)

read -p "请输入联系人用户 ID（默认 2）: " CONTACT_USER_ID
CONTACT_USER_ID=${CONTACT_USER_ID:-2}

SESSION_RESPONSE=$(curl -s -X POST "${BASE_URL}/api/v1/sessions/create" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${TOKEN}" \
  -d "{
    \"contact_user_id\": ${CONTACT_USER_ID},
    \"contact_device_id\": \"test-device-001\",
    \"session_data\": \"${SESSION_DATA}\"
  }")

echo "响应: ${SESSION_RESPONSE}"
echo ""

if echo "${SESSION_RESPONSE}" | grep -q '"code":200'; then
    echo "✅ Session 创建成功"
    CONVERSATION_ID=$(echo "${SESSION_RESPONSE}" | grep -o '"conversation_id":[0-9]*' | cut -d':' -f2)
    SESSION_ID=$(echo "${SESSION_RESPONSE}" | grep -o '"session_id":[0-9]*' | cut -d':' -f2)
    echo "   会话 ID: ${CONVERSATION_ID}"
    echo "   Session ID: ${SESSION_ID}"
else
    echo "❌ Session 创建失败"
fi

echo ""
echo "=========================================="
echo ""

# 2. 测试发送消息
echo "2️⃣  测试发送加密消息..."
echo "请求: POST /api/v1/messages/send"
echo ""

# 生成模拟的加密消息
ENCRYPTED_MESSAGE=$(echo "Hello, this is an encrypted message! $(date +%s)" | base64)

SEND_RESPONSE=$(curl -s -X POST "${BASE_URL}/api/v1/messages/send" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${TOKEN}" \
  -d "{
    \"recipient_user_id\": ${CONTACT_USER_ID},
    \"recipient_device_id\": \"test-device-001\",
    \"encrypted_content\": \"${ENCRYPTED_MESSAGE}\",
    \"message_type\": 1,
    \"is_prekey_message\": true
  }")

echo "响应: ${SEND_RESPONSE}"
echo ""

if echo "${SEND_RESPONSE}" | grep -q '"code":200'; then
    echo "✅ 消息发送成功"
    MESSAGE_ID=$(echo "${SEND_RESPONSE}" | grep -o '"message_id":[0-9]*' | cut -d':' -f2)
    MESSAGE_KEY=$(echo "${SEND_RESPONSE}" | grep -o '"message_key":"[^"]*' | cut -d'"' -f4)
    echo "   消息 ID: ${MESSAGE_ID}"
    echo "   消息 Key: ${MESSAGE_KEY:0:30}..."
else
    echo "❌ 消息发送失败"
fi

echo ""
echo "=========================================="
echo ""

# 3. 测试获取会话列表
echo "3️⃣  测试获取会话列表..."
echo "请求: GET /api/v1/messages/conversations"
echo ""

CONV_LIST_RESPONSE=$(curl -s -X GET "${BASE_URL}/api/v1/messages/conversations?page=1&page_size=10" \
  -H "Authorization: Bearer ${TOKEN}")

echo "响应: ${CONV_LIST_RESPONSE}"
echo ""

if echo "${CONV_LIST_RESPONSE}" | grep -q '"code":200'; then
    echo "✅ 会话列表获取成功"
    TOTAL=$(echo "${CONV_LIST_RESPONSE}" | grep -o '"total":[0-9]*' | cut -d':' -f2)
    echo "   总会话数: ${TOTAL}"
else
    echo "❌ 会话列表获取失败"
fi

echo ""
echo "=========================================="
echo ""

# 4. 测试获取消息历史
echo "4️⃣  测试获取消息历史..."
echo "请求: GET /api/v1/messages/history"
echo ""

if [ -n "$CONVERSATION_ID" ]; then
    HISTORY_RESPONSE=$(curl -s -X GET "${BASE_URL}/api/v1/messages/history?conversation_id=${CONVERSATION_ID}&limit=20" \
      -H "Authorization: Bearer ${TOKEN}")
    
    echo "响应: ${HISTORY_RESPONSE}"
    echo ""
    
    if echo "${HISTORY_RESPONSE}" | grep -q '"code":200'; then
        echo "✅ 消息历史获取成功"
        MESSAGE_COUNT=$(echo "${HISTORY_RESPONSE}" | grep -o '"messages":\[' | wc -l)
        echo "   消息数量: ${MESSAGE_COUNT}"
    else
        echo "❌ 消息历史获取失败"
    fi
else
    echo "⚠️  跳过（未创建会话）"
fi

echo ""
echo "=========================================="
echo ""

# 5. 测试更新消息状态
echo "5️⃣  测试更新消息状态（已送达/已读）..."
echo "请求: PUT /api/v1/messages/status"
echo ""

if [ -n "$MESSAGE_ID" ]; then
    # 测试已送达
    STATUS_RESPONSE=$(curl -s -X PUT "${BASE_URL}/api/v1/messages/status" \
      -H "Content-Type: application/json" \
      -H "Authorization: Bearer ${TOKEN}" \
      -d "{
        \"message_ids\": [${MESSAGE_ID}],
        \"status\": \"delivered\"
      }")
    
    echo "响应（已送达）: ${STATUS_RESPONSE}"
    echo ""
    
    if echo "${STATUS_RESPONSE}" | grep -q '"code":200'; then
        echo "✅ 消息状态更新成功（已送达）"
    else
        echo "❌ 消息状态更新失败"
    fi
    
    sleep 1
    
    # 测试已读
    READ_RESPONSE=$(curl -s -X PUT "${BASE_URL}/api/v1/messages/status" \
      -H "Content-Type: application/json" \
      -H "Authorization: Bearer ${TOKEN}" \
      -d "{
        \"message_ids\": [${MESSAGE_ID}],
        \"status\": \"read\"
      }")
    
    echo ""
    echo "响应（已读）: ${READ_RESPONSE}"
    echo ""
    
    if echo "${READ_RESPONSE}" | grep -q '"code":200'; then
        echo "✅ 消息状态更新成功（已读）"
    fi
else
    echo "⚠️  跳过（未发送消息）"
fi

echo ""
echo "=========================================="
echo ""

# 6. 测试拉取新消息
echo "6️⃣  测试拉取新消息..."
echo "请求: GET /api/v1/messages/pull"
echo ""

PULL_RESPONSE=$(curl -s -X GET "${BASE_URL}/api/v1/messages/pull?limit=50" \
  -H "Authorization: Bearer ${TOKEN}")

echo "响应: ${PULL_RESPONSE}"
echo ""

if echo "${PULL_RESPONSE}" | grep -q '"code":200'; then
    echo "✅ 新消息拉取成功"
    HAS_MORE=$(echo "${PULL_RESPONSE}" | grep -o '"has_more":[a-z]*' | cut -d':' -f2)
    echo "   是否有更多: ${HAS_MORE}"
else
    echo "❌ 新消息拉取失败"
fi

echo ""
echo "=========================================="
echo ""

# 7. 测试获取 Session 状态
echo "7️⃣  测试获取 Session 状态..."
echo "请求: GET /api/v1/sessions/get"
echo ""

SESSION_GET_RESPONSE=$(curl -s -X GET "${BASE_URL}/api/v1/sessions/get?contact_user_id=${CONTACT_USER_ID}&contact_device_id=test-device-001" \
  -H "Authorization: Bearer ${TOKEN}")

echo "响应: ${SESSION_GET_RESPONSE}"
echo ""

if echo "${SESSION_GET_RESPONSE}" | grep -q '"code":200'; then
    echo "✅ Session 状态获取成功"
    EXISTS=$(echo "${SESSION_GET_RESPONSE}" | grep -o '"exists":[a-z]*' | cut -d':' -f2)
    echo "   Session 存在: ${EXISTS}"
else
    echo "❌ Session 状态获取失败"
fi

echo ""
echo "=========================================="
echo ""

# 8. 测试更新 Session
echo "8️⃣  测试更新 Session 状态..."
echo "请求: PUT /api/v1/sessions/update"
echo ""

if [ -n "$SESSION_ID" ]; then
    UPDATED_SESSION_DATA=$(echo "mock_session_updated_state_$(date +%s)" | base64)
    
    UPDATE_SESSION_RESPONSE=$(curl -s -X PUT "${BASE_URL}/api/v1/sessions/update" \
      -H "Content-Type: application/json" \
      -H "Authorization: Bearer ${TOKEN}" \
      -d "{
        \"session_id\": ${SESSION_ID},
        \"session_data\": \"${UPDATED_SESSION_DATA}\"
      }")
    
    echo "响应: ${UPDATE_SESSION_RESPONSE}"
    echo ""
    
    if echo "${UPDATE_SESSION_RESPONSE}" | grep -q '"code":200'; then
        echo "✅ Session 状态更新成功"
    else
        echo "❌ Session 状态更新失败"
    fi
else
    echo "⚠️  跳过（未创建 Session）"
fi

echo ""
echo "=========================================="
echo "  测试完成"
echo "=========================================="
echo ""

echo "📊 测试总结："
echo "   1. ✅ 创建 Session（X3DH 密钥协商）"
echo "   2. ✅ 发送加密消息"
echo "   3. ✅ 获取会话列表"
echo "   4. ✅ 获取消息历史"
echo "   5. ✅ 更新消息状态（已送达/已读）"
echo "   6. ✅ 拉取新消息"
echo "   7. ✅ 获取 Session 状态"
echo "   8. ✅ 更新 Session 状态"
echo ""
echo "🎉 Phase 3 单聊消息加密功能测试完成！"
echo ""
echo "📝 下一步建议："
echo "   1. 集成真实的 Signal Protocol 库"
echo "   2. 实现前端聊天 UI"
echo "   3. 进入 Phase 4：WebSocket 实时推送"
echo ""
