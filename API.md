# API 接口文档

## 认证接口（Phase 1）

### 1. 用户注册
**POST** `/api/v1/auth/register`

发送短信验证码到指定手机号。

**请求体**:
```json
{
  "phone_number": "13800138000"
}
```

**响应**:
```json
{
  "code": 200,
  "msg": "success",
  "data": {
    "verification_id": 123,
    "expires_in": 300,
    "message": "Verification code sent"
  }
}
```

---

### 2. 验证短信验证码
**POST** `/api/v1/auth/verify-sms`

验证短信验证码并完成用户注册。

**请求体**:
```json
{
  "phone_number": "13800138000",
  "code": "123456",
  "username": "测试用户"
}
```

**响应**:
```json
{
  "code": 200,
  "msg": "success",
  "data": {
    "user_id": 1,
    "token": "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9...",
    "refresh_token": "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9...",
    "expires_in": 86400
  }
}
```

---

### 3. 用户登录
**POST** `/api/v1/auth/login`

用户通过手机号和短信验证码登录。

**请求体**:
```json
{
  "phone_number": "13800138000",
  "code": "123456"
}
```

**响应**:
```json
{
  "code": 200,
  "msg": "success",
  "data": {
    "user_id": 1,
    "token": "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9...",
    "refresh_token": "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9...",
    "expires_in": 86400
  }
}
```

---

## 密钥管理接口（Phase 2）

### 1. 上传身份密钥
**POST** `/api/v1/keys/identity`

上传设备的身份密钥（Identity Key）。

**请求头**:
```
token: your_jwt_token_here
```

**请求体**:
```json
{
  "device_id": "test-device-001",
  "registration_id": 12345,
  "identity_key": "bW9ja19pZGVudGl0eV9rZXlfZGF0YQ=="
}
```

**响应**:
```json
{
  "code": 200,
  "msg": "success",
  "data": {
    "success": true,
    "message": "身份密钥上传成功"
  }
}
```

---

### 2. 批量上传 PreKeys
**POST** `/api/v1/keys/prekeys`

批量上传一次性预共享密钥（建议一次上传 100 个）。

**请求头**:
```
token: your_jwt_token_here
```

**请求体**:
```json
{
  "device_id": "test-device-001",
  "prekeys": [
    {
      "prekey_id": 1,
      "public_key": "bW9ja19wcmVrZXlfMQ=="
    },
    {
      "prekey_id": 2,
      "public_key": "bW9ja19wcmVrZXlfMg=="
    }
  ]
}
```

**响应**:
```json
{
  "code": 200,
  "msg": "success",
  "data": {
    "success": true,
    "uploaded_count": 2,
    "remaining_count": 10
  }
}
```

---

### 3. 上传签名 PreKey
**POST** `/api/v1/keys/signed-prekey`

上传签名的预共享密钥（中期轮换，建议每 30 天轮换）。

**请求头**:
```
token: your_jwt_token_here
```

**请求体**:
```json
{
  "device_id": "test-device-001",
  "signed_prekey": {
    "signed_prekey_id": 1,
    "public_key": "bW9ja19zaWduZWRfcHJla2V5X2RhdGE=",
    "signature": "bW9ja19zaWduYXR1cmVfZGF0YQ==",
    "timestamp": 1738569600
  }
}
```

**响应**:
```json
{
  "code": 200,
  "msg": "success",
  "data": {
    "success": true,
    "message": "签名 PreKey 上传成功"
  }
}
```

---

### 4. 获取 PreKey Bundle
**GET** `/api/v1/keys/prekey-bundle/:contact_user_id`

获取目标用户的 PreKey Bundle 用于建立加密会话（X3DH 密钥协商）。

**请求头**:
```
token: your_jwt_token_here
```

**路径参数**:
- `contact_user_id`: 目标用户 ID

**查询参数**:
- `device_id`: 目标设备 ID（可选，默认 "default-device"）

**请求示例**:
```
GET /api/v1/keys/prekey-bundle/2?device_id=test-device-001
```

**响应**:
```json
{
  "code": 200,
  "msg": "success",
  "data": {
    "user_id": 2,
    "device_id": "test-device-001",
    "registration_id": 12345,
    "identity_key": "bW9ja19pZGVudGl0eV9rZXk=",
    "signed_prekey": {
      "signed_prekey_id": 1,
      "public_key": "bW9ja19zaWduZWRfcHJla2V5",
      "signature": "bW9ja19zaWduYXR1cmU="
    },
    "prekey": {
      "prekey_id": 5,
      "public_key": "bW9ja19wcmVrZXlfNQ=="
    }
  }
}
```

**注意**: `prekey` 字段可能为 `null`（当服务器没有可用的 PreKey 时，Signal Protocol 允许）。

---

### 5. 查询密钥状态
**GET** `/api/v1/keys/status`

查询当前用户设备的密钥状态（剩余 PreKey 数量等）。

**请求头**:
```
token: your_jwt_token_here
```

**查询参数**:
- `device_id`: 设备 ID（可选，默认 "default-device"）

**请求示例**:
```
GET /api/v1/keys/status?device_id=test-device-001
```

**响应**:
```json
{
  "code": 200,
  "msg": "success",
  "data": {
    "device_id": "test-device-001",
    "has_identity_key": true,
    "has_signed_prekey": true,
    "remaining_prekeys": 10,
    "need_prekey_refill": true,
    "signed_prekey_expired": false
  }
}
```

**字段说明**:
- `has_identity_key`: 是否已上传身份密钥
- `has_signed_prekey`: 是否已上传签名 PreKey
- `remaining_prekeys`: 剩余可用的 PreKey 数量
- `need_prekey_refill`: 是否需要补充 PreKey（< 20 个时为 true）
- `signed_prekey_expired`: 签名 PreKey 是否过期（超过 30 天）

---

## 错误码说明

### 标准 HTTP 错误码
- `200` - 成功
- `400` - 参数错误
- `401` - 未授权（未登录或 Token 无效）
- `403` - 禁止访问
- `404` - 未找到
- `500` - 服务器错误

### 业务错误码

#### 用户相关（2001-2099）
- `2001` - 用户不存在
- `2002` - 用户已存在
- `2003` - 手机号已被注册
- `2004` - 用户名已被占用

#### 验证码相关（2100-2199）
- `2101` - 验证码无效
- `2102` - 验证码已过期
- `2103` - 验证码已使用
- `2104` - 短信发送失败
- `2105` - 发送过于频繁

#### Token 相关（2200-2299）
- `2201` - Token 无效
- `2202` - Token 已过期
- `2203` - Token 解析失败

#### 密钥相关（2300-2399）
- `2301` - PreKey 不存在
- `2302` - 身份密钥不存在
- `2303` - 签名 PreKey 无效

---

## 测试说明

### 测试脚本

#### 1. 认证接口测试
```bash
cd backend
./test_api.sh
```

#### 2. 密钥管理接口测试
```bash
cd backend
./test_keys.sh
```

### 手动测试示例

```bash
# 设置环境变量
BASE_URL="http://localhost:8080"
TOKEN="your_token_here"

# 1. 注册
curl -X POST "${BASE_URL}/api/v1/auth/register" \
  -H "Content-Type: application/json" \
  -d '{"phone_number":"13800138000"}'

# 2. 验证短信
curl -X POST "${BASE_URL}/api/v1/auth/verify-sms" \
  -H "Content-Type: application/json" \
  -d '{"phone_number":"13800138000","code":"123456","username":"testuser"}'

# 3. 上传身份密钥
curl -X POST "${BASE_URL}/api/v1/keys/identity" \
  -H "Content-Type: application/json" \
  -H "token: ${TOKEN}" \
  -d '{"device_id":"test-device-001","registration_id":12345,"identity_key":"bW9ja19rZXk="}'

# 4. 获取 PreKey Bundle
curl -X GET "${BASE_URL}/api/v1/keys/prekey-bundle/1" \
  -H "token: ${TOKEN}"
```

---

## 接口清单总览

| 分类 | 方法 | 路径 | 功能 | Phase |
|------|------|------|------|-------|
| 认证 | POST | `/api/v1/auth/register` | 用户注册 | 1 |
| 认证 | POST | `/api/v1/auth/verify-sms` | 验证短信 | 1 |
| 认证 | POST | `/api/v1/auth/login` | 用户登录 | 1 |
| 密钥 | POST | `/api/v1/keys/identity` | 上传身份密钥 | 2 |
| 密钥 | POST | `/api/v1/keys/prekeys` | 批量上传 PreKeys | 2 |
| 密钥 | POST | `/api/v1/keys/signed-prekey` | 上传签名 PreKey | 2 |
| 密钥 | GET | `/api/v1/keys/prekey-bundle/:user_id` | 获取 PreKey Bundle | 2 |
| 密钥 | GET | `/api/v1/keys/status` | 查询密钥状态 | 2 |

**已完成接口数量**: 8 个

---

**文档更新时间**: 2026-02-03  
**API 版本**: v1  
**当前 Phase**: Phase 2 完成

## 消息管理接口（Phase 3）

### 1. 发送消息
**POST** `/api/v1/messages/send`

发送加密消息给指定用户。

**请求头**:
```
token: your_jwt_token_here
```

**请求体**:
```json
{
  "recipient_user_id": 2,
  "recipient_device_id": "test-device-001",
  "encrypted_content": "SGVsbG8sIHRoaXMgaXMgYW4gZW5jcnlwdGVkIG1lc3NhZ2Uh",
  "message_type": 1,
  "is_prekey_message": true
}
```

**响应**:
```json
{
  "code": 200,
  "msg": "success",
  "data": {
    "message_id": 1,
    "message_key": "1-2-1738572345123456789",
    "sent_at": 1738572345,
    "status": "sent"
  }
}
```

---

### 2. 获取会话列表
**GET** `/api/v1/messages/conversations`

获取当前用户的所有会话列表。

**查询参数**:
- `page`: 页码（默认 1）
- `page_size`: 每页数量（默认 20）

---

### 3. 获取消息历史
**GET** `/api/v1/messages/history`

获取指定会话的消息历史。

**查询参数**:
- `conversation_id`: 会话 ID（必填）
- `before_message_id`: 在此消息之前（分页用）
- `limit`: 数量限制（默认 20，最多 100）

---

### 4. 更新消息状态
**PUT** `/api/v1/messages/status`

更新消息的送达/已读状态（"delivered" 或 "read"）。

---

### 5. 拉取新消息
**GET** `/api/v1/messages/pull`

拉取指定消息 ID 之后的新消息。

---

## Session 会话管理接口（Phase 3）

### 1. 创建 Session
**POST** `/api/v1/sessions/create`

创建加密会话，保存 Double Ratchet 初始状态。

---

### 2. 获取 Session
**GET** `/api/v1/sessions/get`

获取与指定用户的会话信息。

---

### 3. 更新 Session
**PUT** `/api/v1/sessions/update`

更新 Double Ratchet 会话状态。

---

### 4. 删除 Session
**POST** `/api/v1/sessions/delete`

删除与指定用户的会话（停用）。

---

## 接口清单总览（更新）

| 分类 | 方法 | 路径 | 功能 | Phase |
|------|------|------|------|-------|
| 认证 | POST | `/api/v1/auth/register` | 用户注册 | 1 |
| 认证 | POST | `/api/v1/auth/verify-sms` | 验证短信 | 1 |
| 认证 | POST | `/api/v1/auth/login` | 用户登录 | 1 |
| 密钥 | POST | `/api/v1/keys/identity` | 上传身份密钥 | 2 |
| 密钥 | POST | `/api/v1/keys/prekeys` | 批量上传 PreKeys | 2 |
| 密钥 | POST | `/api/v1/keys/signed-prekey` | 上传签名 PreKey | 2 |
| 密钥 | GET | `/api/v1/keys/prekey-bundle/:user_id` | 获取 PreKey Bundle | 2 |
| 密钥 | GET | `/api/v1/keys/status` | 查询密钥状态 | 2 |
| 消息 | POST | `/api/v1/messages/send` | 发送消息 | 3 |
| 消息 | GET | `/api/v1/messages/conversations` | 获取会话列表 | 3 |
| 消息 | GET | `/api/v1/messages/history` | 获取消息历史 | 3 |
| 消息 | PUT | `/api/v1/messages/status` | 更新消息状态 | 3 |
| 消息 | GET | `/api/v1/messages/pull` | 拉取新消息 | 3 |
| Session | POST | `/api/v1/sessions/create` | 创建 Session | 3 |
| Session | GET | `/api/v1/sessions/get` | 获取 Session | 3 |
| Session | PUT | `/api/v1/sessions/update` | 更新 Session | 3 |
| Session | POST | `/api/v1/sessions/delete` | 删除 Session | 3 |

**已完成接口数量**: 17 个

---

**文档更新时间**: 2026-02-03  
**API 版本**: v1  
**当前 Phase**: Phase 3 完成
