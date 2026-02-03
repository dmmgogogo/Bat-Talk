#!/bin/bash

# ==========================================
# 设备注册和推送服务测试脚本
# ==========================================

BASE_URL="http://localhost:8080/api/v1"
PHONE_NUMBER="138$(date +%s | tail -c 9)"  # 动态生成唯一手机号
USERNAME="testuser_$(date +%s)"  # 使用完整时间戳作为用户名，确保唯一性
SMS_CODE="111111"  # 开发环境固定验证码

echo "=========================================="
echo "设备注册和推送服务测试"
echo "=========================================="
echo "手机号: $PHONE_NUMBER"
echo "用户名: $USERNAME"
echo ""

# 颜色输出
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# ==========================================
# 1. 发送短信验证码
# ==========================================
echo -e "${YELLOW}[1/6] 发送短信验证码...${NC}"
SMS_RESPONSE=$(curl -s -X POST "$BASE_URL/auth/send-sms" \
  -H "Content-Type: application/json" \
  -d "{
    \"phone_number\": \"$PHONE_NUMBER\",
    \"code_type\": \"register\"
  }")

echo "响应: $SMS_RESPONSE"

# ==========================================
# 2. 注册用户（发送注册验证码）
# ==========================================
echo -e "${YELLOW}[2/7] 发送注册验证码...${NC}"
REGISTER_SMS_RESPONSE=$(curl -s -X POST "$BASE_URL/auth/register" \
  -H "Content-Type: application/json" \
  -d "{
    \"phone_number\": \"$PHONE_NUMBER\",
    \"username\": \"$USERNAME\"
  }")

echo "响应: $REGISTER_SMS_RESPONSE"
echo ""

# ==========================================
# 3. 验证短信验证码并完成注册
# ==========================================
echo -e "${YELLOW}[3/7] 验证短信验证码并完成注册...${NC}"
VERIFY_RESPONSE=$(curl -s -X POST "$BASE_URL/auth/verify-sms" \
  -H "Content-Type: application/json" \
  -d "{
    \"phone_number\": \"$PHONE_NUMBER\",
    \"username\": \"$USERNAME\",
    \"code\": \"$SMS_CODE\"
  }")

echo "响应: $VERIFY_RESPONSE"

# 提取 token
TOKEN=$(echo "$VERIFY_RESPONSE" | tr '\n' ' ' | grep -o '"token": *"[^"]*' | sed 's/"token": *"//')

if [ -z "$TOKEN" ]; then
  echo -e "${RED}❌ 注册失败，无法获取 token${NC}"
  exit 1
fi

echo -e "${GREEN}✅ Token: $TOKEN${NC}"
echo ""

# ==========================================
# 4. 注册 iOS 设备
# ==========================================
echo -e "${YELLOW}[4/7] 注册 iOS 设备...${NC}"
IOS_DEVICE_ID="ios-device-$(date +%s)"
IOS_PUSH_TOKEN="mock-ios-push-token-$(date +%s)"

IOS_DEVICE_RESPONSE=$(curl -s -X POST "$BASE_URL/devices/register" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $TOKEN" \
  -d "{
    \"device_id\": \"$IOS_DEVICE_ID\",
    \"device_name\": \"iPhone 15 Pro\",
    \"device_type\": \"ios\",
    \"push_token\": \"$IOS_PUSH_TOKEN\"
  }")

echo "响应: $IOS_DEVICE_RESPONSE"
echo ""

# ==========================================
# 5. 注册 Android 设备
# ==========================================
echo -e "${YELLOW}[5/7] 注册 Android 设备...${NC}"
ANDROID_DEVICE_ID="android-device-$(date +%s)"
ANDROID_PUSH_TOKEN="mock-android-push-token-$(date +%s)"

ANDROID_DEVICE_RESPONSE=$(curl -s -X POST "$BASE_URL/devices/register" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $TOKEN" \
  -d "{
    \"device_id\": \"$ANDROID_DEVICE_ID\",
    \"device_name\": \"Xiaomi 14 Pro\",
    \"device_type\": \"android\",
    \"push_token\": \"$ANDROID_PUSH_TOKEN\"
  }")

echo "响应: $ANDROID_DEVICE_RESPONSE"
echo ""

# ==========================================
# 6. 获取设备列表
# ==========================================
echo -e "${YELLOW}[6/7] 获取设备列表...${NC}"
DEVICES_RESPONSE=$(curl -s -X GET "$BASE_URL/devices/list" \
  -H "Authorization: Bearer $TOKEN")

echo "响应: $DEVICES_RESPONSE"
echo ""

# ==========================================
# 7. 更新推送 token
# ==========================================
echo -e "${YELLOW}[7/7] 更新 iOS 设备推送 token...${NC}"
NEW_IOS_PUSH_TOKEN="new-mock-ios-token-$(date +%s)"

UPDATE_TOKEN_RESPONSE=$(curl -s -X PUT "$BASE_URL/devices/push-token" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $TOKEN" \
  -d "{
    \"device_id\": \"$IOS_DEVICE_ID\",
    \"push_token\": \"$NEW_IOS_PUSH_TOKEN\"
  }")

echo "响应: $UPDATE_TOKEN_RESPONSE"
echo ""

# ==========================================
# 测试完成
# ==========================================
echo "=========================================="
echo -e "${GREEN}✅ 测试完成！${NC}"
echo "=========================================="
echo "测试账号信息："
echo "  手机号: $PHONE_NUMBER"
echo "  用户名: $USERNAME"
echo "  Token: $TOKEN"
echo ""
echo "设备信息："
echo "  iOS 设备 ID: $IOS_DEVICE_ID"
echo "  iOS Push Token: $NEW_IOS_PUSH_TOKEN"
echo "  Android 设备 ID: $ANDROID_DEVICE_ID"
echo "  Android Push Token: $ANDROID_PUSH_TOKEN"
echo ""
echo "查看后台日志："
echo "  tail -f logs/app.log"
echo ""
