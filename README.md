# 端到端加密聊天应用

基于 Signal Protocol 的端到端加密聊天应用，支持单聊和群聊功能。

## 技术栈

**后端：**
- Golang 1.21
- Beego v2 Web 框架
- PostgreSQL 15（数据存储）
- Redis 7（缓存、会话）
- Signal Protocol（端到端加密）
- WebSocket（实时通信）

**前端：**
- Flutter 3.x
- Riverpod（状态管理）
- Signal Protocol Dart
- Hive（本地存储）

## 核心特性

✅ **端到端加密**
- 基于 Signal Protocol（X3DH + Double Ratchet）
- 服务器只存储和转发密文
- 私钥永不离开设备
- 完美前向保密（Perfect Forward Secrecy）

✅ **核心功能**
- 手机号注册/登录（短信验证）
- 单聊加密消息
- 群聊加密（Sender Key Protocol）
- 通讯录管理
- 实时消息推送（WebSocket）
- 多媒体消息（图片、文件）

## 快速开始

### 前置要求

- Docker & Docker Compose
- Go 1.21+（本地开发）
- Flutter 3.x+（前端开发）
- PostgreSQL 15+
- Redis 7+

### 使用 Docker 启动（推荐）

1. **克隆项目**
```bash
git clone <repository-url>
cd secure-chat-app
```

2. **启动所有服务**
```bash
docker-compose up -d
```

这将启动：
- PostgreSQL（端口 5432）
- Redis（端口 6379）
- Beego 后端（端口 8080）

3. **查看日志**
```bash
docker-compose logs -f backend
```

4. **停止服务**
```bash
docker-compose down
```

### 本地开发

#### 后端开发

1. **安装依赖**
```bash
cd backend
go mod download
```

2. **运行数据库迁移**
```bash
# 启动 PostgreSQL 和 Redis
docker-compose up -d postgres redis

# 执行迁移
psql -h localhost -U postgres -d secure_chat -f database/migrations/001_create_users.sql
psql -h localhost -U postgres -d secure_chat -f database/migrations/002_create_contacts.sql
# ... 执行所有迁移文件
```

3. **运行后端**
```bash
go run main.go
```

后端将在 `http://localhost:8080` 启动

#### 前端开发

1. **安装依赖**
```bash
cd frontend
flutter pub get
```

2. **配置 API 地址**
编辑 `lib/config/api_config.dart`，设置后端地址：
```dart
static const String baseUrl = 'http://localhost:8080';
```

3. **运行 Flutter**
```bash
# iOS
flutter run -d ios

# Android
flutter run -d android

# Desktop
flutter run -d macos
flutter run -d windows
flutter run -d linux
```

## API 文档

### 认证 API

#### 注册
```
POST /api/v1/auth/register
Content-Type: application/json

{
  "phone_number": "+1234567890",
  "username": "alice",
  "password_hash": "hashed_password"
}

Response:
{
  "verification_id": 123,
  "expires_in": 300,
  "message": "Verification code sent"
}
```

#### 验证短信
```
POST /api/v1/auth/verify-sms
Content-Type: application/json

{
  "phone_number": "+1234567890",
  "code": "123456",
  "username": "alice"
}

Response:
{
  "user_id": 1,
  "token": "jwt_token_here",
  "refresh_token": "refresh_token_here",
  "expires_in": 86400
}
```

#### 登录
```
POST /api/v1/auth/login
Content-Type: application/json

{
  "phone_number": "+1234567890",
  "code": "123456"
}

Response:
{
  "user_id": 1,
  "token": "jwt_token_here",
  "refresh_token": "refresh_token_here",
  "expires_in": 86400
}
```

### 密钥管理 API

#### 上传身份密钥
```
POST /api/v1/keys/identity
Authorization: Bearer <token>
Content-Type: application/json

{
  "device_id": "device-uuid",
  "identity_key_base64": "base64_encoded_public_key"
}
```

#### 上传 PreKeys
```
POST /api/v1/keys/prekeys
Authorization: Bearer <token>
Content-Type: application/json

{
  "device_id": "device-uuid",
  "prekeys": [
    {
      "prekey_id": 1,
      "prekey_data_base64": "base64_encoded_key"
    },
    ...
  ]
}
```

#### 获取 PreKey Bundle
```
GET /api/v1/keys/prekey-bundle/{contact_user_id}
Authorization: Bearer <token>

Response:
{
  "user_id": 2,
  "device_id": "device-uuid",
  "registration_id": 12345,
  "identity_key": "base64_encoded",
  "signed_prekey": {
    "signed_prekey_id": 1,
    "public_key": "base64_encoded",
    "signature": "base64_encoded"
  },
  "prekey": {
    "prekey_id": 5,
    "public_key": "base64_encoded"
  }
}
```

### 消息 API

#### 发送消息
```
POST /api/v1/messages/send
Authorization: Bearer <token>
Content-Type: application/json

{
  "to_user_id": 2,
  "ciphertext_base64": "encrypted_message_base64",
  "message_key": "unique_message_key",
  "message_type": "text"
}

Response:
{
  "message_id": 123,
  "created_at": "2024-01-01T00:00:00Z",
  "delivery_id": "delivery-uuid"
}
```

#### 获取会话列表
```
GET /api/v1/messages/conversations
Authorization: Bearer <token>

Response:
{
  "items": [
    {
      "conversation_id": 1,
      "other_user_id": 2,
      "last_message_at": "2024-01-01T00:00:00Z",
      "unread_count": 3
    }
  ]
}
```

### WebSocket 连接

```
ws://localhost:8080/api/v1/ws?token=<jwt_token>&device_id=<device_id>

消息格式：
{
  "type": "message",
  "data": {
    "message_id": 123,
    "from_user_id": 1,
    "to_user_id": 2,
    "ciphertext_base64": "...",
    "created_at": "2024-01-01T00:00:00Z"
  }
}
```

## 项目结构

```
├── backend/                 # 后端代码
│   ├── conf/               # 配置文件
│   ├── controllers/        # 控制器
│   ├── services/           # 业务逻辑
│   ├── models/             # 数据模型
│   ├── dao/                # 数据访问层
│   ├── signal/             # Signal Protocol 封装
│   ├── websocket/          # WebSocket 服务
│   ├── database/           # 数据库相关
│   │   └── migrations/     # 数据库迁移
│   ├── middleware/         # 中间件
│   ├── utils/              # 工具函数
│   └── main.go            # 入口文件
├── frontend/               # Flutter 前端
│   └── lib/
│       ├── models/         # 数据模型
│       ├── services/       # 服务层
│       ├── providers/      # 状态管理
│       └── ui/             # UI 界面
└── docker-compose.yml      # Docker 编排
```

## 数据库设计

### 核心表

- **users** - 用户表
- **devices** - 设备管理
- **contacts** - 好友关系
- **messages** - 单聊消息（密文）
- **groups** - 群组
- **group_members** - 群成员
- **group_messages** - 群消息（密文）

### Signal Protocol 密钥表

- **identity_keys** - 身份密钥（长期）
- **prekeys** - 预共享密钥（一次性）
- **signed_prekeys** - 签名预共享密钥（中期）
- **sessions** - Double Ratchet 会话状态
- **group_sender_keys** - 群组 Sender Key

## 安全特性

### 密钥管理

1. **身份密钥（Identity Key）**
   - 长期密钥，用户注册时生成
   - 私钥存储在设备安全存储（Keychain/Keystore）
   - 公钥上传服务器

2. **预共享密钥（PreKey）**
   - 一次性使用，用于建立会话
   - 每个用户维护 100 个 PreKey 池
   - 使用后标记为已用

3. **签名预共享密钥（Signed PreKey）**
   - 中期密钥，每月轮换
   - 用身份密钥签名

### 消息加密流程

1. **会话建立（X3DH）**
   - Alice 获取 Bob 的 PreKey Bundle
   - 执行 4 次 ECDH 计算
   - 生成共享密钥（Shared Secret）
   - 初始化 Double Ratchet

2. **消息加密（Double Ratchet）**
   - 推进发送链（Chain Key）
   - 派生消息密钥（Message Key）
   - AES-256-CBC 加密
   - 定期执行 DH Ratchet

3. **群聊加密（Sender Key）**
   - 每个成员生成 Sender Key
   - 用 1:1 会话加密分发
   - 用 Sender Key 加密群消息

## 开发路线图

- [x] Phase 1: 基础架构
- [x] Phase 1: 数据库设计
- [ ] Phase 1: 认证功能
- [ ] Phase 2: Signal Protocol 集成
- [ ] Phase 3: 单聊消息
- [ ] Phase 4: WebSocket 实时推送
- [ ] Phase 5: 群聊功能
- [ ] Phase 6: 通讯录管理
- [ ] Phase 7: 媒体文件
- [ ] Phase 8: 测试与部署

## 贡献指南

欢迎贡献代码！请遵循以下步骤：

1. Fork 项目
2. 创建功能分支 (`git checkout -b feature/AmazingFeature`)
3. 提交更改 (`git commit -m 'Add some AmazingFeature'`)
4. 推送到分支 (`git push origin feature/AmazingFeature`)
5. 开启 Pull Request

## 许可证

MIT License

## 联系方式

如有问题或建议，请提交 Issue。
