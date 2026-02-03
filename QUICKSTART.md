# 快速启动指南

## 项目当前状态

✅ **已完成 Phase 1（基础架构）**

### 后端（Golang + Beego v2）
- ✅ 完整的项目结构
- ✅ 数据库设计（11 张表，包含 Signal Protocol 密钥表）
- ✅ 数据库迁移文件
- ✅ 基础模型层（User、Message、SignalKeys）
- ✅ JWT 认证系统
- ✅ 认证控制器（注册、登录、短信验证）
- ✅ API 路由配置
- ✅ Docker 配置

### 前端（Flutter）
- ✅ Flutter 项目结构
- ✅ 依赖配置（pubspec.yaml）
- ✅ API 服务层
- ✅ 用户模型
- ✅ 登录注册界面
- ✅ 主页界面（聊天列表、通讯录、个人中心）

---

## 立即运行项目

### 方式一：使用 Docker（推荐）

```bash
# 1. 进入项目目录
cd private-chat-app

# 2. 启动所有服务
docker-compose up -d

# 3. 查看后端日志
docker-compose logs -f backend

# 服务地址：
# - 后端 API: http://localhost:8080
# - PostgreSQL: localhost:5432
# - Redis: localhost:6379
```

### 方式二：本地开发

#### 启动后端

```bash
# 1. 安装 Go 1.21+
# 2. 进入后端目录
cd backend

# 3. 安装依赖
go mod download

# 4. 启动 PostgreSQL 和 Redis
docker-compose up -d postgres redis

# 5. 运行数据库迁移
psql -h localhost -U postgres -d secure_chat -f database/migrations/001_create_users.sql
psql -h localhost -U postgres -d secure_chat -f database/migrations/002_create_contacts.sql
psql -h localhost -U postgres -d secure_chat -f database/migrations/003_create_messages.sql
psql -h localhost -U postgres -d secure_chat -f database/migrations/004_create_groups.sql
psql -h localhost -U postgres -d secure_chat -f database/migrations/005_create_identity_keys.sql
psql -h localhost -U postgres -d secure_chat -f database/migrations/006_create_prekeys.sql
psql -h localhost -U postgres -d secure_chat -f database/migrations/007_create_signed_prekeys.sql
psql -h localhost -U postgres -d secure_chat -f database/migrations/008_create_sessions.sql
psql -h localhost -U postgres -d secure_chat -f database/migrations/009_create_group_sender_keys.sql

# 6. 运行后端
go run main.go
```

#### 启动前端

```bash
# 1. 安装 Flutter 3.x+
# 2. 进入前端目录
cd frontend

# 3. 安装依赖
flutter pub get

# 4. 运行（选择平台）
flutter run -d macos      # macOS
flutter run -d windows    # Windows
flutter run -d linux      # Linux
flutter run -d chrome     # Web
flutter run -d android    # Android
flutter run -d ios        # iOS
```

---

## 测试功能

### 1. 注册账号

**使用 Flutter 应用：**
1. 打开应用，进入登录页
2. 输入手机号（任意格式，如：13800138000）
3. 点击"获取验证码"
4. 查看后端日志获取验证码（开发模式下会打印在控制台）
5. 输入验证码登录

**或使用 API：**
```bash
# 1. 注册并获取验证码
curl -X POST http://localhost:8080/api/v1/auth/register \
  -H "Content-Type: application/json" \
  -d '{
    "phone_number": "13800138000",
    "username": "alice",
    "password_hash": ""
  }'

# 响应（验证码会打印在后端日志）：
# {
#   "verification_id": 1,
#   "expires_in": 300,
#   "message": "Verification code sent"
# }

# 2. 验证短信并完成注册
curl -X POST http://localhost:8080/api/v1/auth/verify-sms \
  -H "Content-Type: application/json" \
  -d '{
    "phone_number": "13800138000",
    "code": "123456",
    "username": "alice"
  }'

# 响应：
# {
#   "user_id": 1,
#   "token": "eyJhbGc...",
#   "refresh_token": "eyJhbGc...",
#   "expires_in": 86400
# }
```

### 2. 登录

```bash
curl -X POST http://localhost:8080/api/v1/auth/login \
  -H "Content-Type: application/json" \
  -d '{
    "phone_number": "13800138000",
    "code": "123456"
  }'
```

---

## 下一步开发计划

### Phase 2: Signal Protocol 集成（预计 60 小时）

**后端任务：**
1. 安装 `libsignal-protocol-go`
2. 实现 Signal Protocol 核心封装
   - `signal/protocol_wrapper.go`
   - `signal/session_store.go`
   - `signal/identity_store.go`
   - `signal/prekey_store.go`
   - `signal/signed_prekey_store.go`
3. 实现密钥管理服务
   - `services/signal_protocol_service.go`
   - `services/key_exchange_service.go`
4. 实现密钥管理 API
   - `controllers/key_controller.go`
5. 单元测试

**前端任务：**
1. 安装 `libsignal_protocol_dart`
2. 实现密钥管理服务
   - `services/key_manager_service.dart`
   - `services/signal_service.dart`
3. 配置安全存储（Keychain/Android Keystore）
4. 实现密钥生成和上传流程
5. 单元测试

### Phase 3: 单聊消息加密（预计 70 小时）

**后端任务：**
1. 实现 X3DH 密钥协商
2. 实现 Double Ratchet 加密
3. 实现消息服务
4. 端到端加密测试

**前端任务：**
1. 实现加密服务
2. 实现聊天界面
3. 实现消息收发
4. 本地消息存储

### Phase 4: WebSocket 实时推送（预计 45 小时）

### Phase 5: 群聊功能（预计 65 小时）

### Phase 6-8: 后续功能完善

---

## 项目架构图

```
┌─────────────────────────────────────────────────┐
│                  Flutter App                     │
│  ┌──────────┐  ┌──────────┐  ┌──────────┐      │
│  │  登录    │  │  聊天    │  │  通讯录  │      │
│  └──────────┘  └──────────┘  └──────────┘      │
│                                                  │
│  ┌─────────────────────────────────────────┐   │
│  │    Signal Protocol (libsignal_dart)     │   │
│  │  - 密钥生成   - 消息加密   - 会话管理  │   │
│  └─────────────────────────────────────────┘   │
└─────────────────────────────────────────────────┘
                     ↕ HTTPS / WSS
┌─────────────────────────────────────────────────┐
│              Beego Backend API                   │
│  ┌──────────┐  ┌──────────┐  ┌──────────┐      │
│  │  认证    │  │  密钥    │  │  消息    │      │
│  └──────────┘  └──────────┘  └──────────┘      │
│                                                  │
│  ┌─────────────────────────────────────────┐   │
│  │  Signal Protocol (libsignal-go)         │   │
│  │  - PreKey 管理  - 会话存储  - 加解密   │   │
│  └─────────────────────────────────────────┘   │
└─────────────────────────────────────────────────┘
                     ↕
┌─────────────────────────────────────────────────┐
│         PostgreSQL          │       Redis        │
│  - 用户数据                │  - 会话缓存       │
│  - 加密消息（密文）        │  - 在线状态       │
│  - Signal 密钥（公钥）     │                    │
└─────────────────────────────────────────────────┘
```

---

## 核心文件说明

### 后端关键文件

| 文件 | 说明 |
|------|------|
| `main.go` | 应用入口 |
| `routers/router.go` | API 路由配置 |
| `controllers/auth_controller.go` | 认证控制器 |
| `middleware/auth_middleware.go` | JWT 认证中间件 |
| `utils/jwt_util.go` | JWT 工具 |
| `database/postgres.go` | PostgreSQL 初始化 |
| `database/migrations/*.sql` | 数据库迁移 |
| `models/*.go` | 数据模型 |

### 前端关键文件

| 文件 | 说明 |
|------|------|
| `lib/main.dart` | 应用入口 |
| `lib/config/app_config.dart` | 配置文件 |
| `lib/services/api_service.dart` | API 服务 |
| `lib/ui/screens/auth/login_screen.dart` | 登录界面 |
| `lib/ui/screens/home/home_screen.dart` | 主页界面 |
| `lib/models/*.dart` | 数据模型 |

---

## 故障排查

### 后端无法启动

**问题：数据库连接失败**
```
Failed to connect to PostgreSQL
```

**解决：**
1. 确认 PostgreSQL 已启动：`docker-compose ps`
2. 检查连接配置：`backend/database/postgres.go`
3. 重启数据库：`docker-compose restart postgres`

**问题：端口被占用**
```
bind: address already in use
```

**解决：**
1. 查找占用进程：`lsof -i :8080`
2. 终止进程或修改端口

### 前端无法连接后端

**问题：Network Error**

**解决：**
1. 确认后端已启动
2. 检查 API 地址：`lib/config/app_config.dart`
3. iOS 模拟器使用 `http://localhost:8080`
4. Android 模拟器使用 `http://10.0.2.2:8080`
5. 真机使用实际 IP 地址

---

## 开发建议

### 1. 使用 Git 进行版本控制

```bash
git init
git add .
git commit -m "Initial commit: Phase 1 完成"
```

### 2. 代码规范

**后端（Go）：**
- 遵循 Go 官方代码规范
- 使用 `gofmt` 格式化代码
- 添加必要的注释

**前端（Dart）：**
- 遵循 Dart 官方风格指南
- 使用 `flutter format` 格式化代码
- Widget 拆分保持简洁

### 3. 测试驱动开发

- 为核心加密逻辑编写单元测试
- 为 API 编写集成测试
- 使用 Signal Protocol 官方测试向量验证加密正确性

---

## 获取帮助

如果在开发过程中遇到问题：

1. 查看完整的实施计划：`/sessions/stoic-loving-gates/mnt/.claude/plans/fluttering-plotting-spring.md`
2. 参考项目 README：`README.md`
3. 查看 API 文档：README.md 中的 API 部分
4. 查看数据库设计：`database/migrations/*.sql`

---

## 下一步行动

1. **运行项目**：使用 Docker Compose 启动完整环境
2. **测试基础功能**：注册、登录流程
3. **开始 Phase 2**：集成 Signal Protocol
4. **逐步完善**：按照计划逐个 Phase 实施

祝开发顺利！🚀
