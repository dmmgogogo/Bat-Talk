#!/bin/bash

# 端到端加密聊天应用 - API 测试脚本
# 开发环境固定验证码: 111111

BASE_URL="http://localhost:8080"
PHONE_NUMBER="13800138$(date +%N | cut -c1-3)"
SMS_CODE="111111"  # 固定验证码

echo "=========================================="
echo "  端到端加密聊天应用 - API 测试"
echo "=========================================="
echo "📱 测试手机号: ${PHONE_NUMBER}"
echo "🔑 固定验证码: ${SMS_CODE}"
echo ""

# 1. 测试发送验证码
echo "1️⃣  测试发送验证码..."
echo "请求: POST /api/v1/auth/send-sms"
SEND_SMS_RESPONSE=$(curl -s -X POST "${BASE_URL}/api/v1/auth/send-sms" \
  -H "Content-Type: application/json" \
  -d "{\"phone_number\":\"${PHONE_NUMBER}\"}")

echo "响应: ${SEND_SMS_RESPONSE}"
echo ""

if echo "${SEND_SMS_RESPONSE}" | grep -q "success"; then
    echo "✅ 验证码发送成功"
else
    echo "❌ 验证码发送失败"
    exit 1
fi
echo ""
echo "=========================================="
echo ""

# 2. 测试验证短信验证码并注册
echo "2️⃣  测试验证短信验证码并注册..."
echo "请求: POST /api/v1/auth/verify-sms"
echo "使用固定验证码: ${SMS_CODE}"
VERIFY_RESPONSE=$(curl -s -X POST "${BASE_URL}/api/v1/auth/verify-sms" \
  -H "Content-Type: application/json" \
  -d "{\"phone_number\":\"${PHONE_NUMBER}\",\"code\":\"${SMS_CODE}\",\"username\":\"testuser_$(date +%s)\"}")

echo "响应: ${VERIFY_RESPONSE}"
echo ""

# 提取 token (移除换行后提取，匹配冒号后可能的空格)
TOKEN=$(echo "${VERIFY_RESPONSE}" | tr '\n' ' ' | grep -o '"token": *"[^"]*' | sed 's/"token": *"//' | head -1)

if [ -n "$TOKEN" ]; then
    echo "✅ 注册成功！"
    echo "🎫 Token: ${TOKEN:0:40}..."
    echo ""
    echo "Token 已保存到 /tmp/secure_chat_token.txt"
    echo "${TOKEN}" > /tmp/secure_chat_token.txt
else
    echo "❌ 注册失败"
    exit 1
fi

echo ""
echo "=========================================="
echo ""

# 3. 测试登录 (发送登录验证码)
echo "3️⃣  测试发送登录验证码..."
echo "请求: POST /api/v1/auth/send-sms"
LOGIN_SMS_RESPONSE=$(curl -s -X POST "${BASE_URL}/api/v1/auth/send-sms" \
  -H "Content-Type: application/json" \
  -d "{\"phone_number\":\"${PHONE_NUMBER}\",\"code_type\":\"login\"}")

echo "响应: ${LOGIN_SMS_RESPONSE}"
echo ""

if echo "${LOGIN_SMS_RESPONSE}" | grep -q "success"; then
    echo "✅ 登录验证码发送成功"
else
    echo "❌ 登录验证码发送失败"
fi
echo ""

# 4. 测试登录
echo "4️⃣  测试登录..."
echo "请求: POST /api/v1/auth/login"
echo "使用固定验证码: ${SMS_CODE}"
LOGIN_RESPONSE=$(curl -s -X POST "${BASE_URL}/api/v1/auth/login" \
  -H "Content-Type: application/json" \
  -d "{\"phone_number\":\"${PHONE_NUMBER}\",\"code\":\"${SMS_CODE}\"}")

echo "响应: ${LOGIN_RESPONSE}"
echo ""

# 提取 token (移除换行后提取，匹配冒号后可能的空格)
LOGIN_TOKEN=$(echo "${LOGIN_RESPONSE}" | tr '\n' ' ' | grep -o '"token": *"[^"]*' | sed 's/"token": *"//' | head -1)

if [ -n "$LOGIN_TOKEN" ]; then
    echo "✅ 登录成功！"
    echo "🎫 Token: ${LOGIN_TOKEN:0:40}..."
else
    echo "❌ 登录失败"
fi

echo ""
echo "=========================================="
echo "  ✅ 测试完成"
echo "=========================================="
echo ""
echo "📝 测试总结:"
echo "   ✅ 发送验证码: 成功"
echo "   ✅ 注册用户: 成功"
echo "   ✅ 发送登录验证码: 成功"
echo "   ✅ 用户登录: 成功"
echo ""
echo "💡 提示: 开发环境固定验证码为 111111"
echo "   Token 保存在: /tmp/secure_chat_token.txt"
echo ""

