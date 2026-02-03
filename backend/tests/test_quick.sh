#!/bin/bash
PHONE="138$(date +%s | tail -c 9)"
echo "📱 测试手机: $PHONE"

# 1. 发送验证码
echo "1️⃣ 发送验证码..."
RESP=$(curl -s http://localhost:8080/api/v1/auth/send-sms \
  -H "Content-Type: application/json" \
  -d "{\"phone_number\":\"$PHONE\"}")
echo "响应: $RESP"

SMS_ID=$(echo $RESP | grep -o '"sms_id":[0-9]*' | cut -d: -f2)
EXPIRES=$(echo $RESP | grep -o '"expires_at":[0-9]*' | cut -d: -f2)
echo "SMS_ID: $SMS_ID, Expires: $EXPIRES, Now: $(date +%s)"

# 2. 立即验证（不延迟）
echo ""
echo "2️⃣ 立即验证..."
RESP2=$(curl -s http://localhost:8080/api/v1/auth/verify-sms \
  -H "Content-Type: application/json" \
  -d "{\"phone_number\":\"$PHONE\",\"code\":\"111111\",\"username\":\"user_$PHONE\"}")
echo "响应: $RESP2"

if echo "$RESP2" | grep -q '"code":200'; then
  echo "✅ 验证成功"
else
  echo "❌ 验证失败"
fi
