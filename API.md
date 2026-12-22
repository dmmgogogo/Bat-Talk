# API 接口文档

> 以 `backend/routers/router.go` 为准的端点清单。加密为**静态 X25519 ECDH + HKDF + AES-256-GCM**（服务器只存/转发密文，无法解密；非 Signal Protocol，无 X3DH / Double Ratchet）。

## 通用约定

- **Base URL**：开发 `http://localhost:8080`，生产为线上域名；所有 API 前缀 `/api/v1`。
- **鉴权**：需登录的接口在请求头带 `Authorization: Bearer <token>`（服务端 `BaseController` 校验）。
- **统一响应体**：HTTP 状态码通常为 200，真实结果在 body 的 `code` 字段：
  ```json
  { "code": 200, "msg": "success", "data": { } }
  ```
  `code` 非 200 表示业务错误（见文末错误码）。
- **登录流程**：采用**口算题验证**——`math-challenge` 取题 → 前端计算 → `verify-sms` 校验 → `login`。`send-sms` / `register` 为早期短信流程的遗留接口，前端已不使用。

---

## 端点总览（以 router.go 为准）

> 「鉴权」列：✅ 需 `Authorization: Bearer`；⬜ 无需登录。

### 认证 `/api/v1/auth`
| 方法 | 路径 | 功能 | 鉴权 |
|------|------|------|------|
| POST | `/auth/math-challenge` | 获取口算题（登录/注册前置） | ⬜ |
| POST | `/auth/verify-sms` | 校验验证（口算题答案） | ⬜ |
| POST | `/auth/login` | 登录 | ⬜ |
| POST | `/auth/refresh-token` | 刷新 access token | ⬜ |
| POST | `/auth/send-sms` | （遗留）发送短信验证码 | ⬜ |
| POST | `/auth/register` | （遗留）注册 | ⬜ |
| POST | `/auth/password` | 设置 / 修改登录密码 | ✅ |
| GET / PUT | `/auth/profile` | 获取 / 更新个人资料 | ✅ |
| POST | `/auth/avatar` | 上传头像 | ✅ |
| POST | `/auth/support/ios/verify` | iOS 内购收据校验 | ✅ |
| DELETE | `/auth/account` | 注销账号 | ✅ |

### 密钥 `/api/v1/keys`（均需登录）
| 方法 | 路径 | 功能 |
|------|------|------|
| POST | `/keys/identity` | 上传身份公钥（X25519） |
| POST | `/keys/prekeys` | 批量上传一次性 prekey（早期设计，1v1 现走静态 ECDH） |
| POST | `/keys/signed-prekey` | 上传签名 prekey |
| GET | `/keys/prekey-bundle/:contact_user_id` | 获取对方公钥包（用于 ECDH） |
| GET | `/keys/identity-by-fp/:contact_user_id` | 按指纹取历史身份公钥（换机后回退解密） |
| GET | `/keys/status` | 查询本设备密钥状态 |

### 消息 `/api/v1/messages`（均需登录）
| 方法 | 路径 | 功能 |
|------|------|------|
| POST | `/messages/send` | 发送 1v1 加密消息 |
| POST | `/messages/upload` | 上传媒体文件（图片/语音/文件） |
| GET | `/messages/conversations` | 会话列表（只返回有消息的会话） |
| GET | `/messages/history` | 会话消息历史 |
| GET | `/messages/pull` | 拉取某消息 id 之后的新消息 |
| PUT | `/messages/status` | 更新送达/已读状态 |
| POST | `/messages/conversation-read` | 标记会话已读 |
| POST | `/messages/delete` | 删除消息 |
| POST | `/messages/delete-conversation` | 删除整段对话：双方全部消息，并通知对方（不在线则离线补投） |
| POST | `/messages/clear-conversation-for-me` | 只为我删除整段对话：记下我的删除水位（会话当前最大消息 id），此后消息列表、增量拉取、会话列表都不再给我返回水位及之前的消息；对方不受影响，只通知我自己的其他设备。会话不存在或不属于我返回 code 404（HTTP 仍是 200） |
| POST | `/messages/delete-my-messages` | 删除自己在会话中的全部消息（旧版客户端用） |

### 会话 `/api/v1/sessions`（均需登录）
| 方法 | 路径 | 功能 |
|------|------|------|
| POST / GET / PUT / POST | `/sessions/create` `/get` `/update` `/delete` | ECDH 会话状态的存取（非 Double Ratchet） |

### 好友 `/api/v1/friends`（均需登录）
| 方法 | 路径 | 功能 |
|------|------|------|
| POST | `/friends/request` | 发起好友请求。对方已屏蔽我时返回 403；关系已存在时照常返回成功，但不再通知对方 |
| POST | `/friends/accept` | 接受（仅被请求方，幂等；重复接受不再通知对方） |
| POST | `/friends/reject` | 拒绝（仅被请求方、且请求仍待确认，否则 403；幂等，重复拒绝不再通知对方） |
| DELETE | `/friends/delete` | 删除好友（对方若已屏蔽我，对方的屏蔽保持不变） |
| POST | `/friends/block` `/friends/unblock` | 拉黑 / 解除。解除只对已拉黑的关系生效，并还原到拉黑前的关系；对方也拉黑着我或已删除我时还原为已删除 |
| GET | `/friends/list` | 好友列表 |
| GET | `/friends/requests` | 待处理请求 |
| GET | `/friends/status` | 与某用户的关系状态 |

### 群组 `/api/v1/groups`（均需登录）
| 方法 | 路径 | 功能 |
|------|------|------|
| POST | `/groups/create` | 建群 |
| GET | `/groups/info` | 群详情 |
| PUT | `/groups/update` | 改群名/简介/头像（管理员） |
| POST | `/groups/avatar` | 上传群头像（管理员） |
| DELETE | `/groups/delete` | 解散群（群主） |
| GET | `/groups/list` | 我的群列表 |
| POST | `/groups/join` | 已停用，固定返回 2502；保留给旧版客户端看提示 |
| POST | `/groups/leave` | 退群 |
| GET | `/groups/members` | 成员列表 |
| POST | `/groups/invite` | 群成员邀请自己的好友入群（须互为好友，有一人不符合则整单拒绝） |
| POST | `/groups/remove-member` | 踢人（管理员） |
| POST | `/groups/update-role` | 设管理员/转让群主 |
| POST | `/groups/mute-member` `/groups/unmute-member` | 禁言 / 解禁 |
| POST | `/groups/distribute-key` | 分发群密钥（ECDH 包裹密文，存服务器中转） |
| GET | `/groups/fetch-key` | 拉取分发给自己的群密钥密文 |
| GET | `/groups/key-status` | 查询群内缺密钥成员 |
| POST | `/groups/messages/send` | 发群消息 |
| GET | `/groups/messages/list` | 群消息列表（增量同步 `after_message_id` + `has_more`） |
| POST | `/groups/messages/recall` | 撤回群消息 |
| POST | `/groups/messages/mark-read` `/mark-all-read` | 标记群消息已读 |

### 设备 / WebSocket / 通话 / 举报 / 页面
| 方法 | 路径 | 功能 | 鉴权 |
|------|------|------|------|
| POST | `/devices/register` | 注册设备 | ✅ |
| PUT | `/devices/push-token` | 更新推送 token | ✅ |
| GET | `/devices/list` | 设备列表 | ✅ |
| POST | `/devices/:device_type/deactivate` | 停用设备 | ✅ |
| GET | `/ws/connect` | 建立 WebSocket（token 走 query 或 Authorization） | ✅ |
| GET | `/call/turn-credentials` | 获取 TURN 临时凭证 | ✅ |
| POST | `/call/diag` | 上报通话诊断 | ✅ |
| POST | `/reports/submit` | 提交举报 | ✅ |
| GET | `/` `/privacy` `/terms` `/api/health` | 落地页 / 隐私 / 条款 / 健康检查 | ⬜ |

---

## 核心端点详细

### 认证：获取口算题
**POST** `/api/v1/auth/math-challenge`
```json
{ "phone_number": "13800138000", "scene": "login" }
```

### 认证：注册（校验口算题答案）
**POST** `/api/v1/auth/verify-sms`
```json
{
  "phone_number": "+8613800138000",
  "username": "batuser",
  "answer": 42,
  "math_token": "<math-challenge 下发的 token>",
  "password": "<登录密码>"
}
```
- `password`：注册密码。强度规则见「密码规则」，不合规返回 `2703`。
- 过渡期开关 `reject_register_without_password` 为 `false` 时，不传 `password` 仍可注册（老客户端兼容），创建出的账号 `has_password=false`；开关为 `true` 时不传返回 `2704`。

响应：
```json
{ "code": 200, "msg": "success",
  "data": { "user_id": 1, "token": "eyJ...", "refresh_token": "eyJ...", "expires_in": 2592000,
            "has_password": true } }
```
- `has_password`：账号是否已设置登录密码。为 `false` 时客户端应立即引导用户去 `/auth/password` 设置。

### 认证：登录
**POST** `/api/v1/auth/login`
```json
{
  "phone_number": "+8613800138000",
  "answer": 42,
  "math_token": "<math-challenge 下发的 token>",
  "password": "<登录密码>"
}
```
- `password`：登录密码。老用户（`password_hash` 为空）尚未设置密码时该字段被忽略；此时是否放行由过渡期开关 `reject_login_without_password` 决定，开关为 `true` 时返回 `2701`。

响应：
```json
{ "code": 200, "msg": "success",
  "data": { "user_id": 1, "token": "eyJ...", "refresh_token": "eyJ...", "expires_in": 2592000,
            "has_password": false } }
```
- `has_password`：为 `false` 表示这是尚未设置密码的老账号，客户端登录成功后应直接进强制设置密码页，不要等到下次冷启动。

### 认证：设置 / 修改密码
**POST** `/api/v1/auth/password`　请求头 `Authorization: Bearer <token>`
```json
{ "old_password": "<当前密码>", "new_password": "<新密码>" }
```
- 账号已有密码：`old_password` 必填，缺失返回 `2704`，不匹配返回 `2702`。
- 账号未设置密码（老用户首次设置）：不传 `old_password`，凭当前 token 直接设置；即使传了也会被忽略。
- `new_password` 不合规返回 `2703`。

响应：
```json
{ "code": 200, "msg": "success",
  "data": { "token": "eyJ...", "refresh_token": "eyJ...", "expires_in": 2592000 } }
```
> ⚠️ 设置密码会自增 `token_version`，**作废该账号的所有旧 token（含当前设备）** 并断开其已建立的 WebSocket 连接。客户端**必须**用响应里的新 `token` / `refresh_token` 覆盖本地存储，否则下一个请求就会被判定为未授权而掉线。

### 认证：获取个人资料
**GET** `/api/v1/auth/profile`　请求头 `Authorization: Bearer <token>`

响应 `data` 除既有资料字段外，还包含：
- `has_password`：账号是否已设置登录密码，`false` 时客户端应引导用户设置。老客户端升级后本地无缓存时，靠这个字段判断是否要弹强制设置密码页。

### 密钥：获取对方公钥包
**GET** `/api/v1/keys/prekey-bundle/:contact_user_id?device_id=default-device`

返回对方 `identity_key`（X25519 公钥）等，发送方用 `ECDH(自己私钥, 对方 identity_key)` 派生会话密钥。`prekey` 字段可能为 `null`（1v1 走静态 ECDH，不强依赖一次性 prekey）。

### 消息：发送 1v1 加密消息
**POST** `/api/v1/messages/send`　请求头 `Authorization: Bearer <token>`
```json
{
  "recipient_user_id": 2,
  "recipient_device_id": "default-device",
  "encrypted_content": "<Base64 密文>",
  "message_type": 1
}
```
> 早期 DTO 含 `is_prekey_message` 字段，但 `messages` 表无该列、不落库，属僵尸字段，可不传。

`message_type`：1 文本、2 图片、3 视频、4 文件、5 语音、7 贴纸、10 通话记录（6 是群系统消息，客户端不发）。
贴纸的明文是 `[贴纸] 组id/贴纸id`（如 `[贴纸] bat/hi`），和文本一样加密后放在 `encrypted_content`；
图片打包在 App 里，服务端只看得到类型，推送文案为「[贴纸]」。群消息（`/api/v1/groups/messages/send`）同样用 7。
群消息发 `message_type: 6` 会被拒绝，返回 code 400「不支持的消息类型」（HTTP 仍是 200）：群系统通知只由服务端生成，客户端会把它渲染成系统提示。

响应：
```json
{ "code": 200, "msg": "success",
  "data": { "message_id": 1, "message_key": "1-2-1738572345123456789", "sent_at": 1738572345, "status": "sent" } }
```

### 消息：会话历史
**GET** `/api/v1/messages/history?conversation_id=1&before_message_id=100&limit=20`（`limit` 默认 20，最多 100）

### 群消息：增量拉取
**GET** `/api/v1/groups/messages/list?group_id=1&after_message_id=42&limit=20`

- 传 `after_message_id`：增量模式，返回 `id > after_message_id` 的消息，按 `id` 升序，最多 `limit` 条；
- 响应含 `has_more`（是否还有更多），客户端据此循环续拉；
- 不传 `after_message_id`：正常分页（`limit` + `offset`，按时间倒序）。

### 群密钥：分发 / 拉取
- **POST** `/api/v1/groups/distribute-key`：持钥成员为其他成员用 `ECDH(自己私钥, 成员公钥)` 包裹群密钥后提交，服务器仅中转存储密文。
- **GET** `/api/v1/groups/fetch-key?group_id=1`：成员拉取分发给自己的群密钥密文，本地用 `ECDH(自己私钥, 分发者公钥)` 解开。

---

## 错误码

### 标准 HTTP / 业务顶层
- `200` 成功 ｜ `400` 参数错误 ｜ `401` 未授权 ｜ `403` 禁止访问 ｜ `404` 未找到 ｜ `500` 服务器错误

### 业务错误码
| 段 | 码 | 含义 |
|----|----|------|
| 用户 | 2001/2002/2003/2004 | 用户不存在 / 已存在 / 手机号已注册 / 用户名被占用 |
| 验证码 | 2101/2102/2103/2104/2105 | 无效 / 过期 / 已使用 / 发送失败 / 过于频繁 |
| Token | 2201/2202/2203 | 无效 / 已过期 / 解析失败 |
| 密钥 | 2301/2302/2303 | PreKey 不存在 / 身份密钥不存在 / 签名 PreKey 无效 |
| 消息 | 2401/2402/2403 | 发送失败 / 解密失败 / 会话不存在 |
| 群组 | 2501/2502/2503/2504/2505 | 群不存在 / 无权限 / 成员不存在 / 群已满 / 群主不能退群 |
| 好友 | 2601/2602/2603 | 好友不存在 / 已是好友 / 请求待处理 |
| 密码 | 2701/2702/2703/2704 | 账号未设置密码 / 手机号或密码错误 / 密码强度不足 / 未提供密码 |

> **登录端（`/auth/login`）不会返回 `2704`**：手机号未注册、已设密码但没传 `password`、密码错误，三种情况一律归并为 `2702`，错误码与文案完全一致（服务端还会对不存在的账号补跑一次同 cost 的 bcrypt 拉平耗时），目的是不泄露某手机号是否已注册。`2704` 只出现在注册端（`/auth/verify-sms`，开关开启且未传密码）和改密端（`/auth/password`，已有密码却缺 `old_password`，或 `new_password` 为空）。

（以 `backend/conf/error_code.go` 为准。）

---

## 测试

后端接口测试脚本在 `backend/tests/`（如 `test_api.sh`、`test_social.sh`、`test_messages.sh` 等）：
```bash
cd backend/tests
./test_api.sh
```

手动测试（登录用口算题）：
```bash
BASE=http://localhost:8080/api/v1
# 取口算题 → 计算答案 → 登录
curl -s -X POST $BASE/auth/math-challenge -H 'Content-Type: application/json' \
  -d '{"phone_number":"13800138000","scene":"login"}'
curl -s -X POST $BASE/auth/login -H 'Content-Type: application/json' \
  -d '{"phone_number":"+8613800138000","answer":<答案>,"math_token":"<token>","password":"<密码>"}'
# 带 token 调用需登录接口
curl -s $BASE/messages/conversations -H "Authorization: Bearer <token>"
```
