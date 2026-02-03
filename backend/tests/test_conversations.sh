#!/bin/bash

echo "==================================="
echo "测试会话列表 API"
echo "==================================="
echo ""

# 1. 注册用户
echo "1️⃣  注册测试用户..."
REGISTER_RESPONSE=$(curl -s -X POST http://localhost:8080/api/v1/auth/register \
  -H "Content-Type: application/json" \
  -d '{"phone_number":"13900000001"}')
echo "   响应: $REGISTER_RESPONSE"
echo ""

# 2. 验证并注册
echo "2️⃣  验证短信并完成注册..."
VERIFY_RESPONSE=$(curl -s -X POST http://localhost:8080/api/v1/auth/verify-sms \
  -H "Content-Type: application/json" \
  -d '{"phone_number":"13900000001","code":"111111","username":"测试用户1"}')
echo "   响应: $VERIFY_RESPONSE"

TOKEN=$(echo $VERIFY_RESPONSE | grep -o '"token":"[^"]*' | sed 's/"token":"//')
USER_ID=$(echo $VERIFY_RESPONSE | grep -o '"user_id":[0-9]*' | sed 's/"user_id"://')

echo "   Token: ${TOKEN:0:30}..."
echo "   UserID: $USER_ID"
echo ""

# 3. 测试获取会话列表
echo "3️⃣  获取会话列表..."
CONVERSATIONS_RESPONSE=$(curl -s -X GET http://localhost:8080/api/v1/messages/conversations \
  -H "Authorization: Bearer $TOKEN")
echo "   响应: $CONVERSATIONS_RESPONSE"
echo ""

# 4. 检查响应
if echo "$CONVERSATIONS_RESPONSE" | grep -q '"code":200'; then
    echo "✅ 会话列表获取成功！"
    CONV_COUNT=$(echo $CONVERSATIONS_RESPONSE | grep -o '"conversations":\[\]' || echo "有会话")
    if echo "$CONV_COUNT" | grep -q "conversations:\[\]"; then
        echo "   会话数量: 0（这是正常的，新用户没有会话）"
    fi
else
    echo "❌ 会话列表获取失败"
    echo "   错误信息: $CONVERSATIONS_RESPONSE"
fi

echo ""
echo "==================================="
echo "测试完成"
echo "==================================="
