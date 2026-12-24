# Bat Talk — 端到端加密即时通讯

基于 X25519 ECDH + AES-256-GCM 的端到端加密聊天应用，支持文字、图片、文件、语音消息、语音和视频通话、群聊，以及同一账号多台设备登录。本仓库包含 iOS、安卓、Mac 客户端和服务器。

## 技术栈

**后端**
- Go 1.24 + Beego v2
- MySQL 8 + Redis 7（Beego ORM + go-redis）
- WebSocket（实时消息 + 通话信令）
- APNs / 极光 / FCM（推送）

**前端**
- Flutter 3.x（iOS / Android / macOS）
- Riverpod（状态管理）
- Hive（本地加密密钥持久化）
- WebRTC（语音和视频通话）

## 核心功能

| 功能 | 说明 |
|------|------|
| 端到端加密 | X25519 ECDH 密钥交换 + HKDF-SHA256 派生 + AES-256-GCM 加密，私钥永不离开设备 |
| 单聊 | 文字、图片、语音消息，全部端到端加密 |
| 群聊 | 创建群组、邀请好友入群、群消息 |
| 实时语音通话 | WebRTC P2P 直连，DTLS-SRTP 加密，WebSocket 信令 |
| 好友系统 | 好友申请/接受/拒绝，实时 WebSocket 通知 + 离线队列 |
| 推送通知 | iOS APNs + Android FCM，离线消息推送 |
| 多账号密钥隔离 | 密钥按 `{环境}_{用户ID}` 隔离存储，切换账号不丢失密钥 |
| 多语言 | 中文 / English / 日本語 |
| 主题切换 | 系统默认 / 暗色科技 |

## 加密架构

```
发送方                         服务器                        接收方
  │                             │                             │
  │  1. 获取对方公钥             │                             │
  │ ◄──────────────────────────►│                             │
  │                             │                             │
  │  2. X25519 ECDH             │                             │
  │  shared = ECDH(my_priv,     │                             │
  │               their_pub)    │                             │
  │                             │                             │
  │  3. HKDF-SHA256 派生        │                             │
  │  session_key = HKDF(shared) │                             │
  │                             │                             │
  │  4. AES-256-GCM 加密        │                             │
  │  ciphertext = AES(key, msg) │                             │
  │                             │                             │
  │  5. 发送密文 ──────────────►│ 6. 转发密文 ──────────────►│
  │     (服务器无法解密)         │    (服务器无法解密)          │
  │                             │                             │
  │                             │  7. 接收方执行相同 ECDH      │
  │                             │     派生出相同 session_key   │
  │                             │     AES-GCM 解密 ✓          │
```

数学保证：`X25519(A_priv, B_pub) == X25519(B_priv, A_pub)`

## 项目结构

```
├── backend/
│   ├── controllers/api/    # REST API 控制器
│   ├── services/
│   │   ├── websocket/      # WebSocket Hub + 离线队列
│   │   └── push/           # APNs / FCM 推送服务
│   ├── models/             # ORM 数据模型
│   ├── dto/                # 请求/响应数据结构
│   ├── middleware/         # JWT 认证中间件
│   ├── database/migrations/ # SQL 迁移脚本
│   └── main.go
│
├── frontend/lib/
│   ├── services/
│   │   ├── signal_protocol_service.dart  # E2E 加密核心
│   │   ├── websocket_service.dart        # WebSocket 客户端
│   │   ├── call_service.dart             # WebRTC 语音通话
│   │   ├── message_service.dart          # 消息收发 + 解密
│   │   └── auth_service.dart             # 认证 + 密钥初始化
│   ├── ui/screens/
│   │   ├── chat/           # 聊天界面（文字、图片、语音）
│   │   ├── call/           # 语音通话 + 来电弹窗
│   │   ├── groups/         # 群聊
│   │   ├── friends/        # 好友管理
│   │   └── profile/        # 个人中心
│   ├── config/app_config.dart  # 环境配置
│   └── main.dart
│
└── docs/                   # 设计规格和实现说明
```

## 快速开始

### 前置要求

- Go 1.24+
- Flutter 3.x+
- MySQL 8+
- Redis 7+

### 后端

```bash
cd backend
go mod download

# 建库建表
mysql -u root -p -e "CREATE DATABASE secure_chat CHARACTER SET utf8mb4"
mysql -u root -p secure_chat < database/schema.sql

# 复制并编辑配置文件：数据库、Redis，以及必填的 jwt_secret
cp conf/app.example.conf conf/app.conf

# 运行
go run main.go
# 启动于 http://localhost:8080
```

### 前端

```bash
cd frontend
flutter pub get

# 默认连的是占位域名，要先改 lib/config/app_config.dart：
#   连本机后端：currentEnvironment 改成 AppEnvironment.development（http://localhost:8080）
#   连自己的服务器：保持 production，把域名、公钥和下载地址换成自己的

# 运行
flutter run -d macos                    # Mac
flutter run                             # 默认设备
flutter run --release -d <device_id>    # iOS 真机
```

## 数据库设计

### 业务表
- **users** — 用户（手机号、用户名、昵称、头像）
- **friendships** — 好友关系（申请/接受/拒绝）
- **messages** — 单聊消息（密文存储）
- **groups** / **group_members** — 群组与成员
- **group_messages** — 群消息
- **devices** — 设备管理（推送 token）

### 密钥相关表
- **identity_keys** — 身份公钥（X25519，长期，1v1 ECDH 用）
- **identity_key_history** — 身份公钥历史（换机后按指纹回退解密旧消息）
- **group_encrypted_keys** — 群密钥分发（AES-256 群密钥经 ECDH 为各成员包裹后的密文）
- **prekeys** / **signed_prekeys** — 早期 Signal 设计的预共享密钥表；当前 1v1 走静态 ECDH，不参与加密路径（保留未清理）

## WebSocket 消息类型

| 类型 | 用途 |
|------|------|
| `message` | 加密聊天消息 |
| `friend_request` / `friend_accepted` / `friend_rejected` | 好友通知 |
| `group_message` | 群消息 |
| `call_offer` / `call_answer` / `call_ice` | WebRTC 信令 |
| `call_hangup` / `call_ringing` / `call_busy` / `call_reject` | 通话控制 |
| `typing` / `read` / `delivery` | 输入状态 / 已读回执 |
| `ping` / `pong` | 心跳保活 |

## 自己部署要换的东西

仓库里的域名、苹果团队号、TestFlight 链接和 Shorebird 应用号都是占位内容：

- `frontend/lib/config/app_config.dart`：服务器和下载站域名、清单签名公钥、安卓证书指纹
- `frontend/macos/Runner/Info.plist`：Mac 更新地址和 Sparkle 公钥
- `frontend/ios`、`frontend/macos` 工程：团队号和应用标识
- `frontend/shorebird.yaml`：热更新应用号，不用热更新可以不管
- `backend/conf/app.conf`：从 `app.example.conf` 复制后填写，不要提交
- `frontend/android/app/google-services.json`：可选，要用 FCM 推送才放，不要提交

已知问题：Flutter 3.41.6 配 Xcode 27.2 编译 iOS 模拟器版会报 `Flutter does not contain architectures`，真机版不受影响。

## 许可证

[AGPL-3.0](LICENSE)，附加的署名和商标条款见 [NOTICE](NOTICE)。

可以自由使用、修改、商用；发布改过的版本，或者用它给别人提供服务，就要把源码提供给用户，保留署名，并换掉名字和图标。

Copyright (C) 2026 [dmmgogogo](https://github.com/dmmgogogo)

## 彩蛋

有一只蝙蝠藏在应用里。它不联网，也不记录任何东西。长按试试。
