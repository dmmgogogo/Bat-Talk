# 快速启动指南

> 项目已实现完整功能：端到端加密单聊 / 群聊、WebRTC 语音通话、推送、好友系统、消息撤回等。
> 加密为**静态 X25519 ECDH + HKDF + AES-256-GCM**（非 Signal Protocol，无 X3DH / Double Ratchet）；数据库为 **MySQL**。

---

## 前置要求

- Go 1.24+
- Flutter 3.x+
- MySQL 8+（本机运行）
- Redis 7+（本机运行）

> 本项目**没有** `docker-compose`，请在本机直接运行 MySQL 与 Redis。

---

## 启动后端

```bash
cd backend
go mod download

# 配置：复制模板并填入 MySQL / Redis / jwt_secret
cp conf/app.example.conf conf/app.conf
# 编辑 conf/app.conf：
#   MYSQL_CONFIG —— Host/Port/User/Password/DBName（DriverName 为 mysql）
#   REDIS_CONFIG
#   jwt_secret   —— 必填强随机值，缺失会 fail-closed 拒绝启动
#                   生成：openssl rand -base64 48

go run main.go
# 监听 conf/app.conf 的 httpport（模板默认 8080）
```

### 数据库说明

- 通过 `MYSQL_CONFIG`（JSON）连接，配置项 `SyncDB=false`，ORM **不自动建表**。
- ⚠️ `database/migrations/` 目录方言混杂（部分是 PostgreSQL 遗留、含已废弃的死表），**不能直接照跑**；一份统一、可在 MySQL 一次跑通的建表脚本尚待整理（见 `OPTIMIZATION_PLAN.md` P1 #8）。本地开发暂需从已有环境导出 schema，或按 `models/`（`models/auth`、`key`、`message`、`social`、`call`）下的 ORM 模型手工建表。

---

## 启动前端

```bash
cd frontend
flutter pub get

flutter run                            # 默认设备
flutter run -d chrome                  # Web
flutter run --release -d <device_id>   # iOS 真机
```

后端地址在 `lib/config/app_config.dart` 配置（开发默认 `http://localhost:8080`，生产为线上域名）。
iOS 模拟器用 `localhost`、Android 模拟器用 `10.0.2.2`、真机用实际 IP。

---

## 测试登录

登录采用**口算题验证**（非短信验证码，也不走 `/auth/register`）。流程：
`POST /auth/math-challenge` 取口算题 → 前端计算答案 → `POST /auth/verify-sms` 校验 → `POST /auth/login` 登录。

```bash
# 获取口算题示例
curl -s -X POST http://localhost:8080/api/v1/auth/math-challenge \
  -H 'Content-Type: application/json' \
  -d '{"phone_number":"13800138000","scene":"login"}'
```

完整的注册/登录与收发消息请在 Flutter 应用内操作（消息端到端加密，密钥在设备本地 Hive 生成、私钥永不上传）。

---

## 架构

```
┌───────────────────────────────────┐
│  Flutter App                      │
│  ECDH + AES-256-GCM 端到端加密     │  ← 私钥留在设备（Hive）
└───────────────────────────────────┘
                ↕ HTTPS / WSS
┌───────────────────────────────────┐
│  Beego 后端（REST + WebSocket Hub）│  ← 只转发密文，服务器无法解密
└───────────────────────────────────┘
                ↕
┌──────────────────┬────────────────┐
│  MySQL           │  Redis         │
│  用户 / 密文消息  │  离线队列       │
│  群密钥 / 身份钥  │  在线状态 / 会话 │
└──────────────────┴────────────────┘
```

---

## 故障排查

| 现象 | 处理 |
|------|------|
| 数据库连接失败 | 确认本机 MySQL 运行、`conf/app.conf` 的 `MYSQL_CONFIG` 正确 |
| 服务拒绝启动（jwt secret） | `conf/app.conf` 缺 `jwt_secret` 会 fail-closed，填入强随机值 |
| `bind: address already in use` | `lsof -i :8080`，改 `httpport` 或终止占用进程 |
| 前端连不上后端 | 核对 `app_config.dart`；按模拟器/真机选对 host（见上「启动前端」） |

---

## 相关文档

- 项目总览与加密架构：`README.md`
- 后端开发规范（MySQL / Beego / dbase）：`backend/CLAUDE.md`
- 优化与待办路线图：`OPTIMIZATION_PLAN.md`
