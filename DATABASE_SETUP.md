# 🗄️ 数据库配置指南

## 快速开始

### 方法 1：一键配置（推荐）

```bash
cd backend/scripts
./setup_db.sh
```

这个脚本会自动：
- ✅ 检查 PostgreSQL 服务状态
- ✅ 创建数据库 `secure_chat`
- ✅ 创建所有必需的表和索引
- ✅ 配置触发器（自动更新时间戳）

---

### 方法 2：手动配置

#### 1️⃣ 启动 PostgreSQL

```bash
# 检查是否已启动
pg_isready -h 127.0.0.1 -p 5432

# 如果未启动，启动服务
brew services start postgresql@14

# 或者临时启动
postgres -D /opt/homebrew/var/postgresql@14
```

#### 2️⃣ 创建数据库

```bash
# 连接到 PostgreSQL
psql postgres

# 创建数据库
CREATE DATABASE secure_chat;

# 退出
\q
```

#### 3️⃣ 执行初始化脚本

```bash
cd backend/scripts
psql secure_chat < init_db.sql
```

---

## 数据库配置说明

### 当前配置（backend/conf/app.conf）

```ini
# postgres配置
POSTGRES_CONFIG = {
  "AliasName":"default",
  "DriverName":"postgres",
  "Host":"127.0.0.1",
  "Port":"5432",
  "User":"postgres",
  "Password":"postgres",
  "DBName":"secure_chat",
  "SslMode":"disable",
  "MaxIdleConnes":5,
  "MaxOpenConnes":25,
  "MaxLifeTimeConnes":0,
  "OrmDebug":false
}
```

### 配置参数说明

| 参数 | 说明 | 默认值 |
|------|------|--------|
| Host | 数据库主机地址 | 127.0.0.1 |
| Port | 数据库端口 | 5432 |
| User | 数据库用户名 | postgres |
| Password | 数据库密码 | postgres |
| DBName | 数据库名称 | secure_chat |
| SslMode | SSL 模式 | disable |
| MaxIdleConnes | 最大空闲连接数 | 5 |
| MaxOpenConnes | 最大打开连接数 | 25 |
| OrmDebug | ORM 调试模式 | false |

---

## 修改数据库配置

### 场景 1：使用不同的用户名/密码

如果你的 PostgreSQL 使用了不同的用户名或密码，修改 `backend/conf/app.conf`：

```ini
POSTGRES_CONFIG = {"Host":"127.0.0.1","Port":"5432","User":"your_user","Password":"your_password",...}
```

### 场景 2：使用远程数据库

```ini
POSTGRES_CONFIG = {"Host":"your.database.host","Port":"5432","User":"postgres",...}
```

### 场景 3：启用 SSL

```ini
POSTGRES_CONFIG = {...,"SslMode":"require",...}
```

---

## 数据库表结构

### 核心表

| 表名 | 说明 | 主要字段 |
|------|------|---------|
| `users` | 用户表 | phone_number, username, nickname |
| `devices` | 设备表 | user_id, device_id, device_name |
| `sms_codes` | 短信验证码 | phone_number, code, expires_at |

### 加密密钥表

| 表名 | 说明 | 主要字段 |
|------|------|---------|
| `identity_keys` | 身份密钥 | user_id, device_id, identity_key |
| `prekeys` | 预共享密钥 | user_id, prekey_id, prekey_data |
| `signed_prekeys` | 签名预共享密钥 | user_id, signed_prekey_data, signature |
| `sessions` | 会话密钥 | user_id, contact_user_id, session_data |

### 消息表

| 表名 | 说明 | 主要字段 |
|------|------|---------|
| `conversations` | 会话列表 | user_1_id, user_2_id, last_message_at |
| `messages` | 消息内容 | conversation_id, ciphertext, message_type |
| `message_delivery_status` | 消息状态 | message_id, status, delivered_at |

---

## 验证配置

### 1. 检查数据库连接

```bash
psql -h 127.0.0.1 -p 5432 -U postgres secure_chat -c "SELECT version();"
```

### 2. 查看表列表

```bash
psql secure_chat -c "\dt"
```

### 3. 查看表结构

```bash
psql secure_chat -c "\d users"
```

### 4. 启动应用测试

```bash
cd backend
go run main.go
```

如果看到：
```
2026/02/03 15:32:24.278 [D] Loading language: zh
2026/02/03 15:32:24.279 [D] Loading language: en
2026/02/03 15:32:24.355 [I] [InitPostgreSQL] Successfully connected to PostgreSQL
```

说明配置成功！✅

---

## 常见问题

### ❌ 错误：role "postgres" does not exist

**原因**: PostgreSQL 默认用户名不是 `postgres`

**解决方案**:

```bash
# 方案 1：创建 postgres 用户
createuser -s postgres

# 方案 2：使用当前系统用户
# 修改 app.conf 中的 User 为你的系统用户名
whoami  # 查看当前用户名
```

### ❌ 错误：database "secure_chat" does not exist

**解决方案**:

```bash
# 创建数据库
createdb secure_chat

# 或使用脚本
./backend/scripts/setup_db.sh
```

### ❌ 错误：connection refused

**原因**: PostgreSQL 服务未启动

**解决方案**:

```bash
# 启动 PostgreSQL
brew services start postgresql@14

# 或
pg_ctl -D /opt/homebrew/var/postgresql@14 start
```

### ❌ 错误：password authentication failed

**解决方案**:

```bash
# 修改 PostgreSQL 配置允许本地无密码连接
# 编辑 pg_hba.conf
# 将 md5 改为 trust（仅开发环境）

# 或设置密码
psql postgres
ALTER USER postgres PASSWORD 'postgres';
```

---

## Redis 配置（可选）

### 启动 Redis

```bash
# 检查 Redis 是否安装
redis-cli ping

# 如果未安装
brew install redis

# 启动 Redis
brew services start redis

# 或临时启动
redis-server
```

### Redis 配置（backend/conf/app.conf）

```ini
# Redis配置
REDIS_CONFIG = {
  "AliasName":"default",
  "IsCluster":false,
  "Addrs":["127.0.0.1:6379"],
  "Network":"",
  "Username":"",
  "Password":"",
  "DB":0,
  "PoolSize":10,
  "MinIdleConns":5
}
```

---

## 🚀 完成！

配置完成后，启动应用：

```bash
cd backend
go run main.go
```

访问 API 文档：http://localhost:8080/swagger

---

**更新时间**: 2026-02-03  
**PostgreSQL 版本**: 14.20  
**数据库名称**: secure_chat
