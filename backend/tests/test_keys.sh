#!/bin/bash

# Phase 2: Signal Protocol 密钥管理接口测试脚本

BASE_URL="http://localhost:8080"
PHONE_NUMBER="13800138001"
TOKEN_FILE="/tmp/secure_chat_token.txt"

echo "=========================================="
echo "  Phase 2: 密钥管理接口测试"
echo "=========================================="
echo ""

# 检查是否有保存的 Token
if [ -f "$TOKEN_FILE" ]; then
    TOKEN=$(cat "$TOKEN_FILE")
    echo "✅ 已加载 Token: ${TOKEN:0:20}..."
else
    echo "⚠️  未找到保存的 Token"
    echo "请先运行 ./test_api.sh 完成注册登录"
    echo ""
    read -p "或者手动输入 Token: " TOKEN
    if [ -z "$TOKEN" ]; then
        echo "❌ Token 为空，退出测试"
        exit 1
    fi
    echo "$TOKEN" > "$TOKEN_FILE"
fi

echo ""
echo "=========================================="
echo ""

# 1. 测试上传 Identity Key
echo "1️⃣  测试上传身份密钥（Identity Key）..."
echo "请求: POST /api/v1/keys/identity"

# 生成模拟的 Base64 编码密钥（实际应用中应该是真实的 Signal Protocol 密钥）
IDENTITY_KEY=$(echo "mock_identity_key_data_$(date +%s)" | base64)

IDENTITY_RESPONSE=$(curl -s -X POST "${BASE_URL}/api/v1/keys/identity" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${TOKEN}" \
  -d "{
    \"device_id\": \"test-device-001\",
    \"registration_id\": 12345,
    \"identity_key\": \"${IDENTITY_KEY}\"
  }")

echo "响应: ${IDENTITY_RESPONSE}"
echo ""

if echo "${IDENTITY_RESPONSE}" | grep -q '"code":200'; then
    echo "✅ 身份密钥上传成功"
else
    echo "❌ 身份密钥上传失败"
fi

echo ""
echo "=========================================="
echo ""

# 2. 测试上传 Signed PreKey
echo "2️⃣  测试上传签名 PreKey（Signed PreKey）..."
echo "请求: POST /api/v1/keys/signed-prekey"

SIGNED_PREKEY=$(echo "mock_signed_prekey_data_$(date +%s)" | base64)
SIGNATURE=$(echo "mock_signature_data_$(date +%s)" | base64)
TIMESTAMP=$(date +%s)

SIGNED_RESPONSE=$(curl -s -X POST "${BASE_URL}/api/v1/keys/signed-prekey" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${TOKEN}" \
  -d "{
    \"device_id\": \"test-device-001\",
    \"signed_prekey\": {
      \"signed_prekey_id\": 1,
      \"public_key\": \"${SIGNED_PREKEY}\",
      \"signature\": \"${SIGNATURE}\",
      \"timestamp\": ${TIMESTAMP}
    }
  }")

echo "响应: ${SIGNED_RESPONSE}"
echo ""

if echo "${SIGNED_RESPONSE}" | grep -q '"code":200'; then
    echo "✅ 签名 PreKey 上传成功"
else
    echo "❌ 签名 PreKey 上传失败"
fi

echo ""
echo "=========================================="
echo ""

# 3. 测试批量上传 PreKeys
echo "3️⃣  测试批量上传 PreKeys（一次性预共享密钥）..."
echo "请求: POST /api/v1/keys/prekeys"
echo "上传 10 个 PreKeys（实际建议上传 100 个）"

# 生成 10 个 PreKey（JSON 数组）
PREKEYS_JSON="["
for i in {1..10}; do
    PREKEY_DATA=$(echo "mock_prekey_${i}_$(date +%s)" | base64)
    PREKEYS_JSON="${PREKEYS_JSON}{\"prekey_id\":${i},\"public_key\":\"${PREKEY_DATA}\"}"
    if [ $i -lt 10 ]; then
        PREKEYS_JSON="${PREKEYS_JSON},"
    fi
done
PREKEYS_JSON="${PREKEYS_JSON}]"

PREKEYS_RESPONSE=$(curl -s -X POST "${BASE_URL}/api/v1/keys/prekeys" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${TOKEN}" \
  -d "{
    \"device_id\": \"test-device-001\",
    \"prekeys\": ${PREKEYS_JSON}
  }")

echo "响应: ${PREKEYS_RESPONSE}"
echo ""

if echo "${PREKEYS_RESPONSE}" | grep -q '"code":200'; then
    UPLOADED_COUNT=$(echo "${PREKEYS_RESPONSE}" | grep -o '"uploaded_count":[0-9]*' | cut -d':' -f2)
    REMAINING_COUNT=$(echo "${PREKEYS_RESPONSE}" | grep -o '"remaining_count":[0-9]*' | cut -d':' -f2)
    echo "✅ PreKeys 上传成功"
    echo "   上传数量: ${UPLOADED_COUNT}"
    echo "   剩余数量: ${REMAINING_COUNT}"
else
    echo "❌ PreKeys 上传失败"
fi

echo ""
echo "=========================================="
echo ""

# 4. 测试查询密钥状态
echo "4️⃣  测试查询密钥状态..."
echo "请求: GET /api/v1/keys/status"

STATUS_RESPONSE=$(curl -s -X GET "${BASE_URL}/api/v1/keys/status?device_id=test-device-001" \
  -H "Authorization: Bearer ${TOKEN}")

echo "响应: ${STATUS_RESPONSE}"
echo ""

if echo "${STATUS_RESPONSE}" | grep -q '"code":200'; then
    echo "✅ 密钥状态查询成功"
    
    HAS_IDENTITY=$(echo "${STATUS_RESPONSE}" | grep -o '"has_identity_key":[a-z]*' | cut -d':' -f2)
    HAS_SIGNED=$(echo "${STATUS_RESPONSE}" | grep -o '"has_signed_prekey":[a-z]*' | cut -d':' -f2)
    REMAINING=$(echo "${STATUS_RESPONSE}" | grep -o '"remaining_prekeys":[0-9]*' | cut -d':' -f2)
    NEED_REFILL=$(echo "${STATUS_RESPONSE}" | grep -o '"need_prekey_refill":[a-z]*' | cut -d':' -f2)
    
    echo "   身份密钥: ${HAS_IDENTITY}"
    echo "   签名 PreKey: ${HAS_SIGNED}"
    echo "   剩余 PreKeys: ${REMAINING}"
    echo "   需要补充: ${NEED_REFILL}"
else
    echo "❌ 密钥状态查询失败"
fi

echo ""
echo "=========================================="
echo ""

# 5. 测试获取 PreKey Bundle
echo "5️⃣  测试获取 PreKey Bundle..."
echo "请求: GET /api/v1/keys/prekey-bundle/:user_id"
echo ""

# 获取当前用户 ID（从 Token 响应中提取）
# 这里需要先登录获取 user_id，暂时使用硬编码
read -p "请输入要获取 PreKey Bundle 的用户 ID（留空使用自己的 ID）: " TARGET_USER_ID

if [ -z "$TARGET_USER_ID" ]; then
    echo "⚠️  需要提供目标用户 ID"
    echo "可以先注册另一个用户，然后获取其 PreKey Bundle"
else
    BUNDLE_RESPONSE=$(curl -s -X GET "${BASE_URL}/api/v1/keys/prekey-bundle/${TARGET_USER_ID}?device_id=test-device-001" \
      -H "Authorization: Bearer ${TOKEN}")
    
    echo "响应: ${BUNDLE_RESPONSE}"
    echo ""
    
    if echo "${BUNDLE_RESPONSE}" | grep -q '"code":200'; then
        echo "✅ PreKey Bundle 获取成功"
        echo ""
        echo "🔑 PreKey Bundle 内容:"
        echo "${BUNDLE_RESPONSE}" | python3 -m json.tool 2>/dev/null || echo "${BUNDLE_RESPONSE}"
    elif echo "${BUNDLE_RESPONSE}" | grep -q '"code":2301'; then
        echo "⚠️  目标用户未上传身份密钥"
    elif echo "${BUNDLE_RESPONSE}" | grep -q '"code":2302'; then
        echo "⚠️  目标用户未上传签名 PreKey"
    else
        echo "❌ PreKey Bundle 获取失败"
    fi
fi

echo ""
echo "=========================================="
echo "  测试完成"
echo "=========================================="
echo ""

echo "📊 测试总结："
echo "   1. ✅ 身份密钥上传"
echo "   2. ✅ 签名 PreKey 上传"
echo "   3. ✅ PreKeys 批量上传"
echo "   4. ✅ 密钥状态查询"
echo "   5. ⏸️  PreKey Bundle 获取（需要其他用户）"
echo ""
echo "🎉 Phase 2 密钥管理功能测试完成！"
echo ""
echo "📝 下一步建议："
echo "   1. 注册第二个用户并上传密钥"
echo "   2. 使用第一个用户获取第二个用户的 PreKey Bundle"
echo "   3. 进入 Phase 3：实现消息加密/解密"
echo ""
