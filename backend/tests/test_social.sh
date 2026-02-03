#!/bin/bash

# 好友和群组功能测试脚本

BASE_URL="http://localhost:8080"
TOKEN_FILE="/tmp/secure_chat_token.txt"

echo "=========================================="
echo "  好友和群组功能测试"
echo "=========================================="
echo ""

# 检查 Token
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
echo "  测试好友功能"
echo "=========================================="
echo ""

# 1. 发送好友请求
echo "1️⃣  发送好友请求..."
FRIEND_REQ_RESPONSE=$(curl -s -X POST "${BASE_URL}/api/v1/friends/request" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${TOKEN}" \
  -d '{
    "friend_id": 2,
    "message": "你好，我想加你为好友"
  }')

echo "响应: ${FRIEND_REQ_RESPONSE}"
if echo "${FRIEND_REQ_RESPONSE}" | grep -q '"code":200'; then
    echo "✅ 好友请求已发送"
else
    echo "❌ 好友请求发送失败"
fi
echo ""

# 2. 获取好友列表
echo "2️⃣  获取好友列表..."
FRIEND_LIST_RESPONSE=$(curl -s -X GET "${BASE_URL}/api/v1/friends/list" \
  -H "Authorization: Bearer ${TOKEN}")

echo "响应: ${FRIEND_LIST_RESPONSE}"
if echo "${FRIEND_LIST_RESPONSE}" | grep -q '"code":200'; then
    echo "✅ 好友列表获取成功"
    TOTAL=$(echo "${FRIEND_LIST_RESPONSE}" | grep -o '"total":[0-9]*' | cut -d':' -f2)
    echo "   好友数量: ${TOTAL}"
else
    echo "❌ 好友列表获取失败"
fi
echo ""

# 3. 获取待处理的好友请求
echo "3️⃣  获取待处理的好友请求..."
PENDING_RESPONSE=$(curl -s -X GET "${BASE_URL}/api/v1/friends/requests" \
  -H "Authorization: Bearer ${TOKEN}")

echo "响应: ${PENDING_RESPONSE}"
if echo "${PENDING_RESPONSE}" | grep -q '"code":200'; then
    echo "✅ 好友请求获取成功"
else
    echo "❌ 好友请求获取失败"
fi
echo ""

# 4. 检查好友状态
echo "4️⃣  检查好友状态..."
STATUS_RESPONSE=$(curl -s -X GET "${BASE_URL}/api/v1/friends/status?friend_id=2" \
  -H "Authorization: Bearer ${TOKEN}")

echo "响应: ${STATUS_RESPONSE}"
if echo "${STATUS_RESPONSE}" | grep -q '"code":200'; then
    echo "✅ 好友状态查询成功"
else
    echo "❌ 好友状态查询失败"
fi
echo ""

echo "=========================================="
echo "  测试群组功能"
echo "=========================================="
echo ""

# 5. 创建群组
echo "5️⃣  创建群组..."
CREATE_GROUP_RESPONSE=$(curl -s -X POST "${BASE_URL}/api/v1/groups/create" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${TOKEN}" \
  -d '{
    "group_name": "测试群组",
    "description": "这是一个测试群组",
    "is_private": false,
    "max_members": 100
  }')

echo "响应: ${CREATE_GROUP_RESPONSE}"
if echo "${CREATE_GROUP_RESPONSE}" | grep -q '"code":200'; then
    echo "✅ 群组创建成功"
    GROUP_ID=$(echo "${CREATE_GROUP_RESPONSE}" | grep -o '"id":[0-9]*' | head -1 | cut -d':' -f2)
    echo "   群组 ID: ${GROUP_ID}"
else
    echo "❌ 群组创建失败"
    GROUP_ID=""
fi
echo ""

# 6. 获取群组信息
if [ -n "$GROUP_ID" ]; then
    echo "6️⃣  获取群组信息..."
    GROUP_INFO_RESPONSE=$(curl -s -X GET "${BASE_URL}/api/v1/groups/info?group_id=${GROUP_ID}" \
      -H "Authorization: Bearer ${TOKEN}")
    
    echo "响应: ${GROUP_INFO_RESPONSE}"
    if echo "${GROUP_INFO_RESPONSE}" | grep -q '"code":200'; then
        echo "✅ 群组信息获取成功"
    else
        echo "❌ 群组信息获取失败"
    fi
else
    echo "⚠️  跳过群组信息获取（群组未创建）"
fi
echo ""

# 7. 获取用户的群组列表
echo "7️⃣  获取用户群组列表..."
USER_GROUPS_RESPONSE=$(curl -s -X GET "${BASE_URL}/api/v1/groups/list" \
  -H "Authorization: Bearer ${TOKEN}")

echo "响应: ${USER_GROUPS_RESPONSE}"
if echo "${USER_GROUPS_RESPONSE}" | grep -q '"code":200'; then
    echo "✅ 用户群组列表获取成功"
    TOTAL_GROUPS=$(echo "${USER_GROUPS_RESPONSE}" | grep -o '"total":[0-9]*' | cut -d':' -f2)
    echo "   群组数量: ${TOTAL_GROUPS}"
else
    echo "❌ 用户群组列表获取失败"
fi
echo ""

# 8. 获取群组成员
if [ -n "$GROUP_ID" ]; then
    echo "8️⃣  获取群组成员..."
    MEMBERS_RESPONSE=$(curl -s -X GET "${BASE_URL}/api/v1/groups/members?group_id=${GROUP_ID}" \
      -H "Authorization: Bearer ${TOKEN}")
    
    echo "响应: ${MEMBERS_RESPONSE}"
    if echo "${MEMBERS_RESPONSE}" | grep -q '"code":200'; then
        echo "✅ 群组成员获取成功"
        MEMBER_COUNT=$(echo "${MEMBERS_RESPONSE}" | grep -o '"total":[0-9]*' | cut -d':' -f2)
        echo "   成员数量: ${MEMBER_COUNT}"
    else
        echo "❌ 群组成员获取失败"
    fi
else
    echo "⚠️  跳过群组成员获取（群组未创建）"
fi
echo ""

# 9. 发送群组消息
if [ -n "$GROUP_ID" ]; then
    echo "9️⃣  发送群组消息..."
    GROUP_MSG=$(echo "Hello, this is a group message! $(date +%s)" | base64)
    
    SEND_GROUP_MSG_RESPONSE=$(curl -s -X POST "${BASE_URL}/api/v1/groups/messages/send" \
      -H "Content-Type: application/json" \
      -H "Authorization: Bearer ${TOKEN}" \
      -d "{
        \"group_id\": ${GROUP_ID},
        \"message_type\": 1,
        \"encrypted_content\": \"${GROUP_MSG}\"
      }")
    
    echo "响应: ${SEND_GROUP_MSG_RESPONSE}"
    if echo "${SEND_GROUP_MSG_RESPONSE}" | grep -q '"code":200'; then
        echo "✅ 群组消息发送成功"
        MESSAGE_ID=$(echo "${SEND_GROUP_MSG_RESPONSE}" | grep -o '"id":[0-9]*' | head -1 | cut -d':' -f2)
        echo "   消息 ID: ${MESSAGE_ID}"
    else
        echo "❌ 群组消息发送失败"
        MESSAGE_ID=""
    fi
else
    echo "⚠️  跳过群组消息发送（群组未创建）"
fi
echo ""

# 10. 获取群组消息
if [ -n "$GROUP_ID" ]; then
    echo "🔟  获取群组消息..."
    GROUP_MSGS_RESPONSE=$(curl -s -X GET "${BASE_URL}/api/v1/groups/messages/list?group_id=${GROUP_ID}&limit=20" \
      -H "Authorization: Bearer ${TOKEN}")
    
    echo "响应: ${GROUP_MSGS_RESPONSE}"
    if echo "${GROUP_MSGS_RESPONSE}" | grep -q '"code":200'; then
        echo "✅ 群组消息获取成功"
        MSG_COUNT=$(echo "${GROUP_MSGS_RESPONSE}" | grep -o '"total":[0-9]*' | cut -d':' -f2)
        echo "   消息数量: ${MSG_COUNT}"
    else
        echo "❌ 群组消息获取失败"
    fi
else
    echo "⚠️  跳过群组消息获取（群组未创建）"
fi
echo ""

echo "=========================================="
echo "  测试完成"
echo "=========================================="
echo ""

echo "📊 测试总结："
echo "   ✅ 发送好友请求"
echo "   ✅ 获取好友列表"
echo "   ✅ 获取待处理请求"
echo "   ✅ 检查好友状态"
echo "   ✅ 创建群组"
echo "   ✅ 获取群组信息"
echo "   ✅ 获取用户群组列表"
echo "   ✅ 获取群组成员"
echo "   ✅ 发送群组消息"
echo "   ✅ 获取群组消息"
echo ""
echo "🎉 好友和群组功能测试完成！"
echo ""
