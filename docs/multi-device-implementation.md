# 批二：多端基础实现规格（2026-12-22 初稿，待审）

目标和分批见 [`multi-device-plan.md`](./multi-device-plan.md) 第 3、4 节；加密格式沿用 [`e2ee-hardening-implementation.md`](./e2ee-hardening-implementation.md)（下称批一规格）。本文定接口、表结构、状态机和并发规则，代码按本文写；要偏离先改本文。

范围：同一账号不限设备数量；批二只发手机端；桌面版是批三，接口在本批留好；网页端不做。

通用约定：

- 编码约定同批一规格 1.4：整数大端，`|` 表示拼接，字符串和未标字节数的二进制先写 2 字节长度。Base64 一律标准格式。
- 设备号一律取自 token，请求体里的设备号只在登录、注册、`/auth/device-session` 三处有效。
- 身份密钥相关接口仍固定用 `default-device`（批一规格 1.1），本文不改。
- 迁移编号从 021 起。线上是 MariaDB 11.4；仓库里 001 到 009 是 PostgreSQL 语法，不代表线上结构，以 `SHOW CREATE TABLE` 为准。
- 新错误码（编号被占用就顺延，三种语言文案都要有）：`DEVICE_NOT_AUTHORIZED` 2204、`ACTIVATE_FAILED` 2205、`RECORD_SYNC_CONFLICT` 2306、`PAIRING_NOT_FOUND` 2307、`PAIRING_STATE_INVALID` 2308、`GROUP_KEY_FORBIDDEN`（放群相关号段）。
- 新 WebSocket 类型：`self_sync`、`call_handled_elsewhere`、`device_removed`。

## 1. 设备号与登录会话

### 1.1 设备号

- 客户端首次启动生成 16 字节随机数，写成 32 位小写十六进制，存在不随登出清除、不带账号前缀的 Hive 键 `install_device_id`。卸载重装会换新号，等于一台新设备。
- 服务端校验 `^[0-9a-f]{32}$`，不合格返回参数错误。`default-device` 和 `legacy-` 开头的值是保留字，客户端不能显式传。
- 没传设备号视为旧版客户端，token 里写 `default-device`，行为与现在完全一样。

### 1.2 登录、注册

`POST /auth/login`、`POST /auth/register` 新增可选字段：

| 字段 | 说明 |
|---|---|
| `device_id` | 见 1.1 |
| `device_type` | `ios`、`android`、`macos`、`windows`；传了 `device_id` 就必填 |
| `device_name` | 可选，最长 100 |

响应新增 `device_id` 和 `auth_state`（`full` 或 `pending`）。旧版客户端忽略它们。

传了 `device_id` 时，登录在签发 token 之前先写设备行（见 2.2 的「登录时」），再决定授权状态：

| 情况 | `auth_state` |
|---|---|
| 没传 `device_id`（旧版），开关 `require_device_id` 关闭 | `full` |
| 没传 `device_id`，开关打开 | 拒绝，`CLIENT_UPGRADE_REQUIRED` |
| 服务器上该账号没有身份公钥（含新注册） | `full` |
| 设备行的 `identity_fp` 等于服务器当前指纹 | `full` |
| 其他 | `pending` |

开关 `require_device_id` 默认 `false`，放 `app.example.conf`。打开后 `default-device` 的 token 在校验时一律按 `CLIENT_UPGRADE_REQUIRED` 拒绝，只放行 `/auth/device-session` 和 `/auth/logout`。

### 1.3 token

`Claims` 新增两个字段，都可缺省：

- `dv`（整数）：签发时设备行的 `session_version`。`default-device` 的 token 不写。
- `st`（整数）：`1` 表示待授权，缺省或 `0` 表示正式。

`GenerateToken`、`GenerateRefreshToken` 改为接收一个结构体（用户、设备号、`tv`、`dv`、`st`），所有调用处一起改。

`ValidateTokenFully` 的顺序：解析 → 黑名单 → `token_version` → 设备会话。设备会话只对非 `default-device` 的 token 检查：设备行必须存在，且 `dv` 等于行里的 `session_version`，否则按 token 无效处理。`session_version` 的缓存做法与 `GetUserTokenVersion` 相同（Redis 键 `device_sv:<uid>:<device_id>`），变更时先写库再删缓存。

刷新 token：原样保留 `device_id`、`dv`、`st`。待授权不能通过刷新变成正式。

重签 token 的两处都要带上调用方的设备号、`dv` 和正式状态：`SetPassword`（`auth_controller.go` 现在写死 `default-device`）和批一的重置身份。

### 1.4 存量安装换设备号

升级后的手机手里是 `default-device` 的 token，刷新也不会变。不换的话两台升级后的手机继续互相顶替。

`POST /auth/device-session`，请求 `{device_id, device_type, device_name}`：

- 只接受设备号为 `default-device` 的正式 token，其他返回参数错误。
- 写设备行（见 2.2 的「旧行接管」），`identity_fp` 记为服务器当前指纹，签发同一账号、新设备号的正式 token 和刷新 token。
- 可以重复调用：同一个设备号再来一次，复用已有的行，重新签发。
- 服务端**不**作废旧 token。客户端保存新 token 成功后，用旧的一对调用 `/auth/logout` 作废。这样响应丢失时旧 token 还能用，下次启动重试。
- 客户端在冷启动且 token 的设备号是 `default-device` 时调用，成功后再连 WebSocket。失败不阻塞使用，下次启动再试。

### 1.5 待授权 token

**它能挡什么**：只知道密码的人不能悄悄读到好友列表、群列表和消息密文，只能走重置身份，而重置会让其他设备全部下线、联系人收到密钥变化提醒。**它挡不住什么**：在 `require_device_id` 打开之前，不传设备号就能拿到正式 token，这个限制对攻击者不存在；所以它在开关打开前只是界面流程，不是安全边界。恶意服务器不在它的防护范围内。

待授权 token 只能调用下列接口，其余一律返回 `DEVICE_NOT_AUTHORIZED`：

- `/auth/logout`、`/auth/refresh-token`
- `/auth/activate/challenge`、`/auth/activate`
- `/keys/status`
- `/keys/identity`，且必须带 `reset_identity=true`
- `/auth/password`，仅当账号还没有密码（见本节末尾）
- `/pairing/sessions` 及其下新设备一侧的接口（见第 6 节）

限制在三处同时生效：`BaseController.Prepare`（按路径白名单）、WebSocket 连接（直接拒绝）、刷新接口（保留 `st`）。

**转正：证明持有身份私钥**。服务器没有签名公钥可验，用 X25519 做一次挑战：

1. `POST /auth/activate/challenge` → `{challenge_id, server_pub, nonce, expires_in: 60}`。服务器生成临时密钥对和 32 字节随机数，私钥存 Redis 60 秒，绑定用户和设备号，用一次即删。
2. 客户端算 `dh = X25519(身份私钥, server_pub)`，全零就中止。`k = HKDF-SHA256(dh, info = "BT-ACT-v1" | uid(8) | device_id)`，`proof = HMAC-SHA256(k, nonce | 当前指纹)`。
3. `POST /auth/activate`，请求 `{challenge_id, proof}`。服务器用临时私钥和该账号当前身份公钥算同样的值，常数时间比较。
4. 通过：设备行 `identity_fp` 写为当前指纹，返回正式的 `token` 和 `refresh_token`。不通过返回 `ACTIVATE_FAILED`。同一设备每小时最多失败 5 次。
5. 客户端保存新 token 后，用待授权的那一对调用 `/auth/logout`。

三个出口都落到这一步：

- 扫码授权（第 6 节）导入私钥后走挑战。
- 现有离线迁移二维码导入后走挑战。
- 重置身份：`/keys/identity` 成功后直接返回正式 token，服务端同时把设备行的 `identity_fp` 写为新指纹，不用再挑战。

没有设置密码的老账号（已定，按放行设密码做）：重置和配对都要密码。如果待授权时不能设密码，只有一台手机的这类用户重装后三条路全断，等于批二新造成的永久失访。本文按下面的做法写：

- 账号没有密码时，待授权 token 可以调用 `/auth/password` 设置密码，设完按现有逻辑重签，新 token 仍是待授权。
- 风险与现状相同：这类账号现在只凭手机号和口算题就能登录并设密码。

### 1.6 其他会话规则

- 改密码：`token_version` 自增，全部设备下线，行为不变。其他设备重新登录时，设备行的 `identity_fp` 还在，直接拿到正式 token。
- 重置身份：批一规格不变。其他设备重新登录后 `identity_fp` 不等于新指纹，拿到待授权 token；本机旧钥过不了挑战，进入批一 1.2 的说明页。
- 登出：作废本机的一对 token，停用本机设备行，不动其他设备。
- 去掉每用户 5 个连接的上限（用户已确认不限设备数量）：删除 `MaxConnPerUser` 的判断和 `removeOldestDevice`。同一设备号重连仍然替换旧连接。
- `last_seen_at` 改为只更新当前设备号那一行；`default-device` 的连接沿用旧行为。

## 2. 设备表

### 2.1 迁移 021

测试库里的现状：唯一键 `uk_user_device_type (user_id, device_type)`，`device_id` 全是 `default-device`。直接加 `(user_id, device_id)` 唯一键会让同时有 iOS 行和安卓行的用户冲突，所以先改写旧行的设备号。

上线前只读预检，三项都应为 0，否则先处理数据：

```sql
SELECT COUNT(*) AS null_type FROM devices WHERE device_type IS NULL OR device_type = '';
SELECT COUNT(*) AS odd_type FROM devices WHERE device_type NOT IN ('ios', 'android');
SELECT COUNT(*) AS dup FROM (SELECT user_id FROM devices GROUP BY user_id, device_type HAVING COUNT(*) > 1) t;
SHOW CREATE TABLE devices;
```

迁移（索引名以线上 `SHOW CREATE TABLE` 的结果为准）：

```sql
ALTER TABLE devices
  ADD COLUMN session_version INT NOT NULL DEFAULT 0,
  ADD COLUMN identity_fp VARCHAR(16) NOT NULL DEFAULT '';

UPDATE devices SET device_id = CONCAT('legacy-', device_type);

ALTER TABLE devices
  DROP INDEX uk_user_device_type,
  ADD UNIQUE KEY uk_user_device (user_id, device_id);
```

执行顺序：停旧进程 → 执行 021 → 起新进程，三步在同一次发布里做完。`Device` 模型同步加字段，注释改成「每台设备一行」。

旧二进制不能跑在迁移后的表上：它按类型找到行后会把 `device_id` 写回 `default-device`（`RegisterOrUpdateDevice`），同时有 iOS 行和安卓行的用户会撞新唯一键，注册设备失败。部署脚本在健康检查失败时会自动换回旧二进制，所以回滚前必须先执行反向 SQL。它会删行，执行前备份 `devices` 表并得到用户确认：

```sql
ALTER TABLE devices DROP INDEX uk_user_device;

-- 同一用户同一类型只留最近更新的一行
DELETE d FROM devices d
JOIN devices k ON k.user_id = d.user_id AND k.device_type = d.device_type
 AND (k.updated_at > d.updated_at OR (k.updated_at = d.updated_at AND k.id > d.id));

UPDATE devices SET device_id = 'default-device';
ALTER TABLE devices ADD UNIQUE KEY uk_user_device_type (user_id, device_type);
```

新增的两列留着，旧二进制不读。

### 2.2 设备行的读写

| 场景 | 定位方式 | 行为 |
|---|---|---|
| 登录时（传了 `device_id`） | `(user_id, device_id)` | 没有就插入，有就更新名称和类型；不动 `push_token`、`session_version` |
| 旧行接管（`/auth/device-session`） | 见表后的三步 | 接管旧行或插入 |
| 旧版客户端（token 是 `default-device`）调设备接口 | `(user_id, 'legacy-' + 请求里的 device_type)` | 与现在一致：注册、更新推送 token、停用都按类型 |
| 新版客户端调设备接口 | `(user_id, token 里的设备号)` | 忽略请求体的 `device_id`；`device_type` 只用于展示 |

旧行接管按顺序做三步，保证重试和并发都安全：

1. 查 `(user_id, 新设备号)`，有就直接用。
2. 没有：`UPDATE devices SET device_id = <新设备号> WHERE user_id = ? AND device_id = 'legacy-<类型>'`，影响 1 行即接管成功，推送 token 保留。
3. 影响 0 行（没有旧行，或被另一台同类型手机抢先接管）：插入新行；撞唯一键说明是自己的并发重试，回到第 1 步。

- `/devices/register` 接受的类型扩为 `ios`、`android`、`macos`、`windows`。后两种不接推送，请求里的 `push_token` 忽略（批三用）。
- `/devices/:device_type/deactivate` 路径不变，新版客户端调用时停用的是 token 设备号那一行。
- 两台同类型的旧版手机以前共用一行。第一台升级的接管这一行，第二台插入新行；接管到的推送 token 如果是另一台的，等两台各自上报 token 后由下一条规则纠正。

**推送 token 唯一归属**：把 token 写进某一行时，在同一事务里清掉其他所有行上的同一个 token，包括同账号的行。现在的 `releasePushTokenFromOtherUsers` 只清别的账号，同账号两行持同一个 token 会推两次，要改掉并改名。

**推送投递**：`push.Manager.SendToUser` 已经遍历该用户全部在用的行，不改。在线设备是否少推，属批四。

### 2.3 设备列表和单独下线

`GET /devices/list` 返回数组，每项：`device_id`、`device_name`、`device_type`、`is_current`、`is_online`（Hub 里有这个设备号的连接；`legacy-` 行看有没有 `default-device` 连接）、`is_legacy`、`last_seen_at`、`created_at`。不返回推送 token。`legacy-` 行且推送 token 为空的不返回。

`POST /devices/remove`，请求 `{device_id}`：

- 只接受正式 token。目标是本机返回参数错误（本机用登出）；目标是 `legacy-` 行返回参数错误。
- 事务内：`session_version` 自增，`push_token` 置空，`is_active` 置 0。提交后删会话版本缓存，给该设备的连接发 `device_removed` 再断开（Hub 新增 `DisconnectDevice(userID, deviceID)`）。
- 被移除的设备下一次请求得到 token 无效，走现有的登出流程。它重新登录后 `dv` 取新值，可以正常使用；移除不是拉黑。

界面：「我的 → 登录设备」。

- 列表显示名称、类型、是否在线、最后活跃时间，本机标「本机」。
- 移除前弹确认：「下线后这台设备需要重新登录。它已经保存的密钥和聊天记录无法远程清除。」
- 旧版设备显示「旧版本，无法单独下线。修改密码可以让全部设备下线」。
- 页面顶部是「授权新设备」入口（第 6 节）。

## 3. 消息同步

### 3.1 游标的提交乱序

自增 id 在插入时分配、提交时才可见。id 小的事务后提交，读的一方已经把游标推过去，这条就永久漏掉。私聊增量、群聊增量、同步事件三个接口用同一个防法：

- 响应新增 `next_after_id`：本次返回的行按 id 升序看，从头起连续满足「创建时间早于当前时间 5 秒」的最后一行的 id。第一行就不满足时**不返回这个字段**。当前时间取应用进程的时钟，与写 `created_at` 用的是同一个。
- 客户端**保存的游标只用 `next_after_id` 推进**，没有这个字段就不动。`has_more` 为真时，循环里下一次请求用本次返回的最大 id，但不保存它。
- 一轮循环里，只要某一页没有 `next_after_id`，或者它小于该页最大 id，这一轮后面各页都不再推进保存的游标。
- 最近 5 秒的行会被重复拉到，客户端按服务端 id 去重。
- 写入一方的事务必须在 5 秒内提交；同步事件与它对应的删除在同一事务，不得在事务里做网络调用。

### 3.2 私聊增量

`GET /messages/history`：

- 带 `after_message_id` 时改为 `ORDER BY id ASC`（现在按 `created_at`），上限仍是 100。
- 响应新增 `next_after_id`；不带 `after_message_id` 的整页查询也返回它，供初始化游标。
- 「只为我删除」的水位过滤保持不变。

发送：`POST /messages/send` 落库后，

- 发给接收方的 `message` 通知在 `metadata` 里加 `message_id`。
- 给发送者的其他设备发 `self_sync`（Hub 新增 `SendToUserExcept(userID, exceptDeviceID, msg)`），不入离线队列，不发推送。

### 3.3 群聊增量

- `GetGroupMessages` 带 `after` 时已按 id 升序，只加 `next_after_id`。
- `SendGroupMessage` 现在广播时跳过发送者这个用户，改为跳过发送者这台设备：对发送者的其他设备发 `self_sync`，不发 `group_message`，避免响提示音。

### 3.4 `self_sync`

```json
{"type":"self_sync","timestamp":0,"metadata":{"kind":"private","conversation_id":1,"message_id":2}}
```

`kind` 取值：`private`（带 `conversation_id`、`message_id`）、`group`（带 `group_id`、`message_id`）、`events`、`identity_record`、`group_key`（带 `group_id`）。内容只有 id，不带密文。客户端收到后去拉对应的数据，不响提示音、不计未读。会话不在本地列表里就先刷新会话列表。

旧版客户端把未知类型放进消息流，预期会被忽略 `[待实测]`。

### 3.5 客户端游标

每个账号一个 Hive box `sync_state`，键带环境和账号前缀：

| 键 | 含义 |
|---|---|
| `pc_<会话 id>` | 私聊游标 |
| `gc_<群 id>` | 群聊游标 |
| `ev` | 同步事件游标 |
| `ikr_seen_<指纹>`、`ikr_hash_<指纹>` | 见第 5 节 |

- 游标只由拉取结果推进。本机发送成功、WebSocket 推送都不动它。现在两处取「本地最大服务端 id」当游标的代码（`message_provider.dart`、`group_provider.dart`）都换掉。
- **初始化**（没有游标：老用户升级或新设备）：拉最近 200 条（两页），用结果整体替换这个会话的缓存，只保留本机还没发出去的消息；游标设为第一页的 `next_after_id`。更早的历史仍靠上滑分页。
- **增量**：从游标起按 3.1 循环拉到 `has_more` 为假。触发时机：WebSocket 连上、进入会话、收到 `message`、`group_message` 或 `self_sync`。
- **对账**：WebSocket 重连和进入会话时，再拉最近一页（50 条）。页内有而本地没有的补上；本地有服务端 id、落在这一页 id 范围内、页里却没有的，按已删除移除。
- 去重沿用批一规格 1.4 的 `mid` 规则；旧格式消息按服务端 id 去重。

### 3.6 同步事件表

迁移 022：

```sql
CREATE TABLE IF NOT EXISTS sync_events (
    id         BIGINT AUTO_INCREMENT PRIMARY KEY,
    user_id    BIGINT       NOT NULL COMMENT '这条事件给谁',
    type       VARCHAR(32)  NOT NULL,
    payload    VARCHAR(1000) NOT NULL COMMENT 'JSON',
    created_at DATETIME     NOT NULL,
    KEY idx_sync_events_user (user_id, id),
    KEY idx_sync_events_created (created_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
```

事件与对应的数据修改在同一事务里写入：

| 类型 | 写给谁 | `payload` | 触发处 |
|---|---|---|---|
| `message_deleted` | 会话双方 | `conversation_id`、`message_id` | `DeleteMessage` |
| `conversation_deleted` | 会话双方 | `conversation_id`、`up_to_message_id`、`from_user_id`（0 表示双方的都删） | `DeleteConversation`、`DeleteMyConversationMessages` |
| `conversation_cleared` | 自己 | `conversation_id`、`up_to_message_id` | `ClearConversationForMe` |
| `conversation_read` | 读的人 | `conversation_id`、`up_to_message_id` | `MarkConversationRead` |
| `messages_read` | 读的人 | `message_ids`，每条事件最多 50 个 | `UpdateMessageStatus`（状态为已读时） |
| `group_message_recalled` | 全体群成员 | `group_id`、`message_id` | `RecallGroupMessage`，用一条 `INSERT ... SELECT` 写入 |
| `group_read` | 读的人 | `group_id`、`up_to_message_id` | `MarkAllGroupMessagesRead` |
| `group_message_read` | 读的人 | `group_id`、`message_id` | `MarkGroupMessageAsRead` |

- 事件的范围必须等于服务端这次实际改动的范围，不能写大，否则另一台设备会把没读的也标成已读。
- 删除和清空的 `up_to_message_id`：事务内该会话当时的最大消息 id。
- `conversation_read` 的 `up_to_message_id`：这次被标为已读的消息里的最大 id（接口里已经在算），没有改动任何行就不写事件。
- `group_read` 的 `up_to_message_id`：事务内该群当时的最大消息 id，这个接口本来就是全部标为已读。
- 提交后给事件接收者的全部在线设备发 `self_sync`（`kind=events`），发起操作的那台除外。现有的 `message_deleted`、`conversation_cleared`、`read` 通知照发，旧版还要用。
- 好友和群的变动不进事件表，重连后重新拉列表。
- 群聊的「清空聊天记录」现在是本机状态，批二不同步。

`GET /sync/events?after_id=&limit=`（上限 200）：

```json
{"events":[{"id":1,"type":"message_deleted","payload":{},"created_at":0}],
 "next_after_id":1,"has_more":false,"min_available_id":1}
```

- `min_available_id`：全表现存的最小 id，表为空时为 0。
- 不带 `after_id`：不返回事件，`next_after_id` 为「创建时间早于 5 秒前的全表最大 id」，供新设备初始化。
- 保留 30 天：后端进程每小时清一次，`DELETE ... WHERE created_at < ? LIMIT 5000` 循环到删不动。

客户端：

- 没有 `ev` 游标：**先**取初始值，**再**做 3.5 的初始化。两步之间产生的事件会被重复应用，事件处理必须幂等。
- 重连和收到 `self_sync`（`kind=events`）时循环拉取并应用：删除和清空作用于缓存和界面；已读更新未读数。
- `ev` 小于 `min_available_id - 1`：说明离线超过保留期。清掉全部消息缓存和 `pc_`、`gc_` 游标，重新初始化，`ev` 取初始值。这与「没有游标」是两条路，不能混用。

### 3.7 离线队列

- `default-device` 的连接连上时写 Redis 标记 `legacy_seen:<uid>`，30 天过期。
- 入队条件由「该用户没有任何设备在线」改为「有这个标记，且没有 `default-device` 连接在线」。队列每次入队都会续期，没有这个标记的话，只用新版的账号没人取，会一直增长。
- 只有 `default-device` 的连接在连上时取队列；新版客户端的连接不取、不删。
- 新版客户端不依赖队列：连上后依次拉同步事件、会话列表和群列表、各会话增量。

## 4. 群主自包群密钥

### 4.1 服务端

`DistributeGroupKey` 增加三条检查，都在保存之前：

1. `key_version` 必须等于 1（批四做群密钥更换时放开）。现在版本取自请求，任一成员写一个版本 2 就能让全群取到假密钥。
2. 目标是群主时，分发者必须是群主本人，否则返回 `GROUP_KEY_FORBIDDEN`。
3. 目标已有包裹时，只有原分发者、群主、管理员可以覆盖。

保存成功后，目标是分发者自己时给他的其他设备发 `self_sync`（`kind=group_key`）。

### 4.2 包裹格式

- 群主自包：分发者和接收者都是自己，会话密钥由自己的私钥和自己的公钥算出。
- `kSendV3 = false`：用现有格式，即 `encryptGroupKeyForMember` 传入自己的公钥。`kSendV3 = true`：用批一规格的 v3 群密钥包裹，分发者和接收者都填自己的 uid。读取端两种都要能读。

### 4.3 客户端

- **建群**：生成群密钥并存到本机后立即上传自包。失败就写标记 `gk_selfwrap_pending_<gid>`，启动和重连时重试。
- **存量补传**：闸门放行后，对自己是群主且本机有密钥的群，串行执行：取自己的包裹；没有，或者用自包的密钥解不开，就上传；成功后写 `gk_selfwrap_done_<gid>`，以后不再检查。每个群间隔 200 毫秒。本机没有密钥的群不处理。
- **接收规则**：自己是群主的群，只接受能用「自己的私钥和自己的公钥」解开的包裹。服务器返回的分发者字段不可信，以能否解开为准。解不开就当作没有密钥，不退回去用别人的公钥再试。
- 自己不是群主的群，规则不变（批一规格 1.3）：分发者的公钥必须已记录。
- 收到 `self_sync`（`kind=group_key`）或进入没有密钥的群时取一次包裹。

群密钥在新设备上的三个来源：扫码授权的载荷、群主自包、别人包给自己的包裹（依赖第 5 节同步过来的公钥记录）。

## 5. 公钥记录和验证状态跨设备同步

### 5.1 存储和接口

迁移 023：

```sql
CREATE TABLE IF NOT EXISTS identity_record_sync (
    user_id     BIGINT      NOT NULL PRIMARY KEY,
    version     BIGINT      NOT NULL,
    identity_fp VARCHAR(16) NOT NULL COMMENT '这份数据属于哪一把身份钥',
    blob        MEDIUMTEXT  NOT NULL,
    updated_at  DATETIME    NOT NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
```

- `GET /keys/record-sync` → `{version, identity_fp, blob}`，没有时 `version` 为 0。
- `PUT /keys/record-sync`，请求 `{base_version, version, identity_fp, blob}`：
  - `identity_fp` 必须等于服务器当前指纹；`blob` 不超过 1MB。
  - `version` 必须大于 `base_version`。
  - 条件写：`base_version` 为 0 时插入（已存在算冲突），否则 `UPDATE ... WHERE user_id = ? AND version = base_version`。影响 0 行返回 `RECORD_SYNC_CONFLICT`，带当前 `version`。
  - 成功后给其他设备发 `self_sync`（`kind=identity_record`）。
- 批一的重置身份事务里删掉该用户这一行。

### 5.2 加密

- 密钥：`HKDF-SHA256(身份私钥 32 字节, info = "BT-IKR-v1" | uid(8))`。
- `blob` 是 Base64 的 `{"v":1,"iv","ct"}`，AES-256-GCM，`iv` 12 字节随机。
- 附加认证数据：`"BT-IKR-v1" | uid(8) | version(8) | identity_fp`。版本号在认证范围内，服务器不能把旧密文标成新版本。
- 明文：`{"contacts":{"<uid>":{"current":"<公钥>","history":["<公钥>"],"verified":true,"gen":0}}}`。`gen` 是这个联系人已确认的换钥次数；`verified` 绑定 `current`。`pending` 是本机状态，不同步。

### 5.3 合并规则

对每个联系人，本机记录 L 与远端记录 R 合并，结果与先后顺序无关：

| 情况 | 结果 |
|---|---|
| 只有一边有 | 采用有的那边 |
| `current` 相同 | `history` 取并集，`verified` 取或，`gen` 取大 |
| `current` 不同，R 的 `gen` 更大，且 L 的 `current` 在 R 的 `history` 里 | 采用 R（另一台设备上已确认换钥），L 的 `history` 并入 |
| `current` 不同，L 的 `gen` 更大，且 R 的 `current` 在 L 的 `history` 里 | 保留 L，R 的 `history` 并入 |
| 其他 | **冲突**：本机 `current` 不变，把 R 的 `current` 写入 `pending`，停止向该联系人发送和分发，提示「你的另一台设备记录了不同的密钥」，走批一规格 1.3 的确认流程 |

- 批一规格 1.3 里用户确认换钥时 `gen` 加 1。升级前的记录 `gen` 记 0。
- 处于冲突的联系人，上传时原样保留远端那一条，也不参与「是否与远端不同」的比较。否则两台设备会轮流用自己的记录覆盖对方。用户确认后 `gen` 加 1，按正常规则上传。
- 合并结果与远端不同才上传，上传的版本号取 `max(本机见过的最高版本, 远端版本) + 1`。返回冲突就重新拉取、合并、再传，最多 3 次。

### 5.4 时机

- 启动、WebSocket 重连、收到 `self_sync`（`kind=identity_record`）时拉取并合并。
- 本机记录有变化（首次记录、确认换钥、标为已验证）后上传。
- 首次记录一个联系人的公钥之前先拉一次；拉不到就先按本机记录，之后合并时再比对。
- 扫码授权的载荷里带全部记录和当时的版本号，新设备以它为起点。

### 5.5 防回滚

本机按身份指纹保存见过的最高版本 `ikr_seen_<指纹>` 和该版本密文的 SHA-256 `ikr_hash_<指纹>`。拉取结果出现下面任一情况，都不合并，提示「服务器返回的验证数据异常」，并用本机记录重新上传：

- 版本低于见过的最高版本，或者见过版本却返回「没有」。
- 版本相同但密文哈希不同。
- 解密失败，或 `identity_fp` 不是本机这把钥。

`ikr_seen` 和 `ikr_hash` 只在两种时候写：上传成功后，或拉取结果通过上面的检查后。上传返回冲突时不写。

挡不住的：服务器一直只给某台设备旧版本（这台设备没见过新的）。这种情况下各设备的记录分叉，要等对方真的换钥、或者数据同步恢复时才会以冲突的形式暴露。

## 6. 扫码授权（方案 C）

角色：N 是新设备（待授权 token，没有私钥），O 是已登录设备（正式 token，有私钥）。N 显示二维码，O 扫。

### 6.1 接口

状态存 Redis，键 `pairing:<pairing_id>`，状态转移用 Lua 脚本保证每一步只成功一次。

| 接口 | 谁调 | 作用 |
|---|---|---|
| `POST /pairing/sessions` | N | 建会话，返回 `pairing_id`（服务器生成 16 字节，十六进制）和 `expires_in: 120`。同一设备建新的会作废旧的；每个账号每小时最多 10 次 |
| `GET /pairing/sessions/:id` | N | 轮询，每 2 秒。返回 `status`；`delivered` 之后带 `eph_pub_o` 和 `ciphertext` |
| `POST /pairing/sessions/:id/received` | N | 请求 `{nonce}`，16 字节随机数。只接受一次 |
| `POST /pairing/sessions/:id/complete` | N | 请求 `{confirm}`。服务器删掉密文 |
| `GET /pairing/sessions/:id/peer` | O | 返回新设备的名称、类型、`status`、`nonce`、`confirm`。会话不属于调用者的账号时返回 `PAIRING_NOT_FOUND` |
| `POST /pairing/sessions/:id/payload` | O | 请求 `{eph_pub_o, ciphertext}`，密文不超过 1MB。只接受一次 |
| `POST /pairing/sessions/:id/cancel` | 双方 | 作废 |

- O 一侧的接口只接受正式 token，N 一侧只接受建会话的那台设备。
- 账号没有设置密码时，建会话返回 `PASSWORD_NOT_SET`。
- 状态不对的调用返回 `PAIRING_STATE_INVALID`。

状态机：

```
waiting ──payload──▶ delivered ──received──▶ acknowledged ──complete──▶ done
   │                     │                        │
   └──── 过期或 cancel ───┴────────────────────────┴──▶ 作废（键删除）
```

- `waiting` 最多 120 秒。进入 `delivered` 后键的过期时间重设为 120 秒，留给用户核对短码。`done` 保留 60 秒供 O 读取确认值。
- N 可以重复读取密文直到 `complete`；密文只有 N 能解，重复读不泄露内容。

### 6.2 二维码

二进制后用 Base45 编码（沿用迁移码的编码器），前缀 `BTPAIR1:`：

| 字段 | 字节 |
|---|---|
| 版本，固定 1 | 1 |
| `uid` | 8 |
| `pairing_id` | 16 |
| N 的临时公钥 `eph_pub_n` | 32 |
| 随机秘密 `S` | 32 |

共 89 字节。临时私钥和 `S` 只在 N 的内存里，离开页面、切到后台或过期就清掉。N 本地也计时 120 秒，到时换一张新码（新会话、新密钥）。

### 6.3 密钥和载荷

- O 生成临时密钥对，`dh = X25519(O 的临时私钥, eph_pub_n)`，全零就中止。
- 握手记录 `T = "BT-PAIR-v1" | uid(8) | pairing_id(16) | eph_pub_n(32) | eph_pub_o(32) | 身份指纹`。
- `K = HKDF-SHA256(dh | S, info = T)`，取 64 字节：前 32 是加密密钥 `K_enc`，后 32 是 `K_mac`。
- `ciphertext = iv(12) | AES-256-GCM(K_enc, iv, 明文, 附加认证数据 = T)`，Base64。
- 明文是 JSON：

```json
{"v":1,"uid":1,
 "identity":{"priv":"<32 字节>","pub":"<32 字节>"},
 "group_keys":[{"gid":1,"kv":1,"key":"<32 字节>"}],
 "identity_records":{"<uid>":{"current":"","history":[],"verified":false,"gen":0}},
 "ikr_version":0}
```

- 群密钥带本机全部群、全部版本。不带归档的旧身份钥。
- 大小估算：200 个群加 500 个联系人约 100KB，上限 1MB。

### 6.4 短码

防的是：偷看到二维码的人与服务器合谋，抢先给 N 送一份用攻击者私钥做的载荷。

- N 拿到密文后先解密，成功才生成 `nonce` 并调用 `received`。此后 N 不再接受这个会话的其他密文。
- `短码 = HMAC-SHA256(K_mac, "BT-PAIR-SAS" | SHA-256(ciphertext) | nonce)`，取前 4 字节按大端转整数，对 1000000 取余，补零到 6 位。
- O 轮询 `peer` 拿到 `nonce` 后显示短码，只接受第一次拿到的 `nonce`。N 同时显示短码。
- N 上提示「两台设备显示的数字一致才继续」，用户点「一致，导入」才写入本机。O 上不需要操作。
- `nonce` 必须在密文固定之后才产生：攻击者要让两边短码相同，得在不知道 `nonce` 时先把密文定下来，只有百万分之一的机会；而 O 的 `K_mac` 攻击者算不出来，无法反过来挑 `nonce`。

### 6.5 流程

**O（「我的 → 登录设备 → 授权新设备」）**

1. 页面先显示警告：「授权后，这台新设备可以永久读取你的消息，无法远程收回。不要扫描别人发给你的二维码。」确认后才打开扫码。只在这个页面里扫；系统相机扫到的内容不触发任何动作，不注册链接协议。
2. 校验前缀、版本、长度，`uid` 等于本机账号。
3. 调 `peer`：会话存在、状态是 `waiting`。显示新设备的名称和类型，用户点「授权」。
4. 本机闸门不是 `ready`（指纹不一致、有待确认的重置）时拒绝授权。
5. 算密钥、加密、调 `payload`。
6. 轮询 `peer`：拿到 `nonce` 显示短码；拿到 `confirm` 且等于 `HMAC-SHA256(K_mac, "BT-PAIR-DONE" | T)` 时显示「新设备已导入」；过期还没有就显示「未能确认新设备是否导入」。
7. 离开页面时清掉临时私钥和 `K`。

**N（闸门的询问页）**

1. 建会话，显示二维码，轮询。
2. 拿到密文：解密失败就作废会话，提示重新开始。
3. 检查明文：`uid` 等于本机账号；由私钥算出的公钥等于 `identity.pub`；公钥指纹等于 `/keys/status` 的当前指纹。任一不符就作废。
4. 调 `received`，显示短码，等用户确认。
5. 在 `runWithKeyWriteLock` 里一次写入：身份密钥、群密钥、公钥记录、`ikr_seen`。复用 `KeyMigrationService.importPayload` 的写入和自检部分。
6. 调 `complete`（尽力而为），然后走 1.5 的挑战换正式 token，回到闸门。

### 6.6 中断恢复

| 中断点 | 处理 |
|---|---|
| N 在拿到密文前被杀或切后台 | 临时私钥已丢，会话作废，重新显示新码 |
| N 拿到密文、还没写入就被杀 | 同上，重新配对。O 显示「未能确认」 |
| N 已写入，`complete` 或挑战失败 | 下次启动本机有钥、token 待授权，闸门自动走挑战 |
| O 扫码后没发出载荷 | N 等到过期，换新码 |
| O 发出后 N 一直没取 | 过期删除 |
| 写入中途被杀 | 沿用迁移导入的自检：身份密钥没写成就当没导入 |

### 6.7 与批一 1.2 闸门的衔接

- 闸门判断顺序不变。新增一步：结果本来是 `ready`、而 token 是待授权时，先走 1.5 的挑战。通过才放行；返回 `ACTIVATE_FAILED` 按 `identityMismatch` 处理；网络失败停在「正在验证设备」页，可以重试或退出登录。
- 本机没有钥（`needsMigrationPrompt`）时，询问页的选项改为：
  - 「用已登录的设备授权」：本节流程，默认项。
  - 「扫旧手机的迁移码」：现有离线流程，保留。
  - 「重置身份」：批一规格 1.2。批三的桌面端不显示，只提示去手机上操作。
  - 「退出登录」。
- 待授权期间不上报设备和推送 token，不连 WebSocket。
- 任何接口返回 `DEVICE_NOT_AUTHORIZED` 时回到闸门重新判断。
- 旧版手机没有授权页：询问页写明「已登录的设备需要升级到 x.y.z 以上」。

## 7. 多设备来电

### 7.1 通话能力声明

WebSocket 连接地址加查询参数 `call=1` 或 `call=0`，缺省按 1。手机传 1；批三的桌面端传 0，并且直接忽略收到的通话信令。`Client` 上加 `callCapable` 字段。下面说的「设备」都指支持通话的连接。

### 7.2 服务端状态

`pendingCalls` 从「每个被叫一个 offer」改为每个被叫一条通话记录：

```go
type callSession struct {
    callerID, calleeID int64
    callerDevice       string          // 发出 offer 的那台
    offer              *WebSocketMessage
    delivered          map[string]bool // 已投递 offer 的被叫设备
    declined           map[string]bool // 自动回绝的被叫设备
    answeredBy         string          // 接听的那台，空表示还在响铃
    expireAt           time.Time       // 响铃期 30 秒
}
```

接听后记录保留到挂断，或连接断开后 60 秒。

### 7.3 规则

**offer**

- 被叫已有一通已接听的通话：服务器直接给主叫回 `call_busy`，不投递。
- 否则建记录：给被叫全部在线设备投递；同时给不在线的设备行发推送（在线与否按设备号比对，`legacy-` 行看有没有 `default-device` 连接）。
- 响铃期内新连上的被叫设备，没投递过就投递一次。**不再取走即删**；不支持通话的连接连上时不触发任何动作。
- 30 秒到期还没人接：沿用现有的超时通知。

**振铃、忙线、拒接**

- `call_ringing`：转给 `callerDevice`。
- `call_busy`，以及 `metadata.reason` 非空的 `call_reject`（批一规格 1.5 的 `clock_skew`、`upgrade_required`）是单台设备的自动回复：只把这台记入 `declined`。当已投递的设备全部回绝，并且没有还在等推送唤醒的设备时，才把最后一条转给主叫并结束；否则等其他设备或到期。
- `reason` 为空的 `call_reject` 是用户手动拒接：转给主叫，给被叫其他已投递的设备发 `call_handled_elsewhere`（`metadata.reason = "rejected"`），结束。

**接听**

- 第一个 `call_answer`：记 `answeredBy`，转给 `callerDevice`，给被叫其他已投递的设备发 `call_handled_elsewhere`（`reason = "answered"`）。
- 之后别的设备再发 `call_answer`：丢弃，并给它回 `call_handled_elsewhere`。

**ICE 和挂断**

- 接听前：主叫的 ICE 投给被叫全部已投递的设备；主叫挂断投给它们全部并结束。
- 接听后：双方的 ICE、挂断只在 `callerDevice` 和 `answeredBy` 之间转发。
- 主叫的其他设备始终收不到这通电话的信令。

**旧版客户端**

- `default-device` 的连接不认识 `call_handled_elsewhere`，对它改发 `call_hangup`（发送者填主叫）。它会记一条未接来电，属于预期。
- 旧版的 `call_reject` 没有 `reason`，按手动拒接处理。

### 7.4 客户端

- 收到 `call_handled_elsewhere`：停止响铃、关掉来电界面，不记未接来电，不回任何信令。`reason = "answered"` 时提示「已在其他设备接听」。
- 自动回的 `call_reject` 一律带 `metadata.reason`。
- 通话信令的加密（批一规格 1.5）绑定的是双方账号，不绑定设备，任何一台都能解，不用改。已处理的 `call_id` 各设备各自保存。

## 8. 任务拆分

按文件归属拆，同一时间一个文件只属于一个任务。每份派单只放三四处修改，下表的任务可以再按小节拆成多份。批一的 1.2 到 1.5 提交之后，客户端任务才能开始。

### 8.1 后端

| 任务 | 内容 | 独占文件 | 前置 |
|---|---|---|---|
| B1 | 第 1 节：token、待授权、挑战、`device-session`；全部新路由、错误码、文案、配置项一次加完，其他任务的控制器先放返回「未实现」的空方法 | `utils/jwt_util.go`、`controllers/api/token_validator.go`、`base.go`、`auth_controller.go`、新 `auth_activate_controller.go`、`key_controller.go` 和 `models/key/key.go`（重置身份：重签 token、写 `identity_fp`、删公钥记录同步行）、迁移 023、`dto/auth.go`、`routers/router.go`、`conf/error_code.go`、`conf/locale_*.ini`、`conf/app.example.conf` | 无 |
| B2 | 第 2 节：迁移 021、设备行读写、推送 token 归属、列表、下线 | `models/auth/user.go`、新 `models/auth/device_session.go`、`device_controller.go`、`dto/device.go`、迁移 021 | B1（登录要调用设备行写入，函数签名先在 B1 里定）、B3（用 `DisconnectDevice` 和在线查询） |
| B3 | 1.6 的连接上限、WebSocket 拒绝待授权 token、3.7、第 7 节、`SendToUserExcept`、`DisconnectDevice`、按设备号查在线、新类型常量 | `services/websocket/*`、`websocket_controller.go` | B1 |
| B4 | 3.2、3.3、3.6、4.1 | `message_controller.go`、`group_controller.go`、`models/message/*`、`models/social/*`、新 `sync_controller.go`、新 `models/sync/event.go`、`dto/message.go`、迁移 022 | B1、B3 |
| B5 | 5.1、第 6 节的接口 | 新 `record_sync_controller.go`、新 `pairing_controller.go`、新 `models/key/record_sync.go`、新 `dto/pairing.go` | B1，可与 B3、B4 并行 |

### 8.2 客户端

| 任务 | 内容 | 独占文件 | 前置 |
|---|---|---|---|
| F1 | 设备号、登录字段、`device-session`、待授权处理和挑战、WebSocket 参数和新类型、推送上报；全部新文案键一次加完 | `config/app_config.dart`、新 `services/device_identity.dart`、`services/auth_service.dart`、`api_service.dart`、`device_service.dart`、`push_token_service.dart`、`websocket_service.dart`、`key_migration/identity_key_gate.dart`、`ui/i18n/app_text.dart` | B1、B2 |
| F2 | 3.5、3.6 的客户端部分 | `providers/message_provider.dart`、`group_provider.dart`、`message_cache_service.dart`、`message_service.dart`、新 `services/sync/*`、`chat_screen.dart`、`group_chat_screen.dart`、`home_screen.dart` | F1、B4 |
| F3 | 4.2、4.3、第 5 节的客户端部分 | 新 `services/group_key_selfwrap_service.dart`、新 `services/e2ee/identity_record_sync_codec.dart`、新 `services/identity_record_sync_service.dart`、`signal_protocol_service.dart`、`group_service.dart`、`key_service.dart`、`create_group_screen.dart` | F1、B4、B5，可与 F2 并行 |
| F4 | 第 6 节的客户端部分、设备列表页 | 新 `services/pairing/*`、新 `ui/screens/devices/*`、`migration_prompt_screen.dart`、`profile_screen.dart`、`key_migration/key_migration_service.dart` | F1、F3、B5 |
| F5 | 7.4 | `services/call_service.dart`、通话界面 | B3，可与 F2、F3 并行 |

- F1 先建好 `GroupKeySelfWrapService.run()` 和 `IdentityRecordSyncService.sync()` 的空实现。F2 在 `home_screen.dart` 的启动和重连回调里各加一行调用；F3 只填这两个文件，不碰 `home_screen.dart`。
- 配对的编码、密钥派生、短码，以及公钥记录的加解密和合并，都写成不依赖界面和网络的纯函数，放 `services/e2ee/` 或 `services/pairing/`，带固定输入输出的测试向量。

### 8.3 测试和反例

每一项安全检查都要有反例：去掉这项检查，测试必须失败。后端集成测试要设 `TEST_MYSQL_DSN` 和 `TEST_REDIS_ADDR`，不设会静默跳过。

| 任务 | 必须有的测试 | 反例 |
|---|---|---|
| B1 | 授权状态判断表逐行；待授权 token 调非白名单接口、连 WebSocket、刷新后仍是待授权；挑战成功和失败；`device-session` 只收 `default-device`；改密码后重签的 token 带原设备号 | 去掉路径白名单；去掉 `dv` 比较；挑战不校验 `proof` |
| B2 | 两台同类型设备各有一行；旧版按类型注册和停用仍然可用；同一推送 token 只留在最后写入的行；移除一台后它的 token 失效、另一台不受影响；迁移 021 在有 iOS 行和安卓行的用户上可执行 | 推送 token 只清别的账号；移除时不加 `session_version` |
| B3 | 8 个不同设备号同时在线；同设备号重连替换旧连接；`call=0` 的连接不影响来电暂存和投递；一台接听后其他台收到 `call_handled_elsewhere`；一台自动回忙线时其他台继续响；新版连接不取离线队列 | 恢复连接上限；暂存来电被任意连接取走；忙线直接转给主叫 |
| B4 | 增量按 id 升序；`next_after_id` 不越过 5 秒内的行；发送者其他设备收到 `self_sync`、发送设备收不到；每种事件与数据修改同事务（事务回滚后没有事件）；`key_version` 不是 1 被拒；别人写群主包裹被拒 | 排序改回 `created_at`；`next_after_id` 直接取最大 id；去掉群主包裹的检查 |
| B5 | 条件写的冲突；指纹不符被拒；配对状态机每一步只成功一次；别的账号读不到会话；过期后读不到密文 | 去掉条件写；`payload` 可重复提交 |
| F1 | 设备号生成一次后不变；待授权时不连 WebSocket、不上报设备；闸门各分支 | 待授权当作正式放行 |
| F2 | 本机发送不推进游标；手机发 100、电脑发 102 后两端都有；120 条离线消息循环拉完无重复；游标过旧时清缓存重建；事件重复应用结果不变 | 游标取本地最大 id；不循环 |
| F3 | 合并表逐行，并交换 L、R 验证结果一致；版本回退、同版本不同密文、解密失败都报警；群主的群拒收别人包的密钥；两种包裹格式都能读 | 去掉版本检查；群主的群接受任意包裹 |
| F4 | 编码和密钥派生的测试向量；替换 `eph_pub_o`、改密文一个比特、换 `pairing_id`、换 `uid` 都解密失败；`nonce` 不同短码不同；载荷指纹与服务器不符时不写入 | 附加认证数据去掉 `T`；密钥派生去掉 `S` |
| F5 | 收到 `call_handled_elsewhere` 停止响铃且不记未接 | 无 |

### 8.4 上线顺序

1. 后端全部先上线（021 到 023 与新二进制同一次发布，见 2.1）。两个开关保持关闭，旧版客户端行为不变。
2. 发新版客户端。此时新旧手机混用：旧版看不到另一台设备发的消息，属于预期。
3. 抬高最低版本之后，再打开 `require_device_id`。
4. `kSendV3` 的切换按批一规格的节奏，与本批无关。

部署、抬高最低版本、打开开关都要先得到用户确认。

## 9. 验收

总方案第 5 节里批二的各项，都在本机后端加 iOS 模拟器上做。真机推送只能用 TestFlight 包验（模拟器拿不到推送 token，Xcode 直接安装的包也不行）。

### 9.1 环境

- `docker start battalk-test-mariadb battalk-test-redis`，在 `backend/` 下编译并运行，端口 8080，记下进程号；结束时按进程号停，不用 `pkill -f`。测完 `docker stop`。
- 在测试库执行 021 到 023。
- 三台模拟器 S1、S2、S3，`flutter run -d <设备>` 装调试版，指向本机后端。
- 账号甲登录 S1 和 S2，账号乙登录 S3。8 台同时在线那一项另用脚本。
- 脚本没有私钥，用新设备号登录只能拿到待授权 token，连不上 WebSocket。脚本的取法：不带设备号登录，再调 `/auth/device-session` 换成指定设备号的正式 token，每个设备号做一次。只在 `require_device_id` 关闭时可用，验收期间保持关闭。
- iOS 26 模拟器上表情显示成方块是已知现象，不算缺陷。

### 9.2 扫码的替代输入

模拟器没有摄像头。只在调试版里提供：

- N 的二维码页多一个「复制二维码内容」按钮；O 的扫码页多一个「粘贴二维码内容」按钮，粘贴后走与扫码完全相同的校验。
- 两个按钮都包在 `if (kDebugMode)` 里。`kDebugMode` 是编译期常量，发布版里这段代码会被整体剔除。不能改成运行时开关或服务器下发的配置。
- 按钮文字直接写成 `kDebugMode` 块里的字面量 `DEBUG_PAIR_PASTE`、`DEBUG_PAIR_COPY`，不进 `app_text.dart`（文案表不会被剔除）。发布前验证：打发布包后对产物执行 `strings` 搜这两个标记，必须搜不到。
- 模拟器之间传内容：`xcrun simctl pbpaste <N> | xcrun simctl pbcopy <O>`。

### 9.3 步骤

| 验收项 | 做法 |
|---|---|
| 两个账号互发 | S1（甲）与 S3（乙）互发文字、图片、语音、文件，建群互发 |
| 8：新设备不生成新钥 | 甲在 S1 已登录。S2 登录甲，记下此时 `/keys/status` 的指纹；停在询问页；走 9.2 完成授权；再查指纹，前后相同。S2 能读 S1 上的历史群消息 |
| 16：替换临时公钥或伪造密文 | 纯函数测试覆盖。实测：授权途中在 Redis 里改掉密文的一个字符，S2 解密失败、没有写入任何密钥 |
| 1：互不顶替 | S1、S2 同时在线 30 分钟，后端日志没有替换连接的记录 |
| 2：两端都有 | S1 发一条，S2 立刻再发一条，两端都有这两条。私聊和群聊各一次 |
| 3：离线补齐 | 关掉 S2 的应用，S1 与乙互发共 120 条；打开 S2，数量一致、没有重复 |
| 4：删除和已读 | 关掉 S2；S1 删一条、清空一个对话、把另一个对话读完；乙在 S3 删一条发给甲的消息。打开 S2，状态一致 |
| 13：缓存有缺口 | 在旧版本构建上造出缺口（发一批消息后删掉缓存中间几条），升级后缺的补齐 |
| 11：群密钥 | S1 建群后 S2 能读能发；S2 建群后 S1 能读能发。用乙的 token 调分发接口写甲（群主）的包裹，被拒 |
| 22：只对一台替换公钥 | 在测试库把乙的身份公钥临时换成另一把，S2 清掉对乙的本机记录后重新记录，再换回。S1、S2 同步后出现冲突提示并停止发送 |
| 5、14：来电 | 用脚本以 `call=0` 连上甲的账号充当电脑。S1、S2 都在后台，乙呼叫甲；随后脚本断开重连；再打开 S1，仍能接到 |
| 24：同时响铃 | S1、S2 都在前台，乙呼叫甲，两台都响；S1 接听，S2 停止响铃且没有未接记录 |
| 24：8 台在线 | 脚本用 8 个设备号登录甲并各自保持 WebSocket 连接；乙发消息，8 个连接都收到通知，没有连接被服务器关闭 |
| 23：推送和移除 | 模拟器上只验：两台各有一行设备记录；在 S1 的设备列表里移除 S2，S2 立即回到登录页，它那一行的推送 token 被清空，S1 不受影响。两台 iPhone 都收到推送，用 TestFlight 包在真机上验 |
| 10：旧版手机配新后端 | S3 装批二之前的构建登录乙，与甲互发、未读数、通话都正常 |

每项留实测记录。关键项（2、3、8、11、16、22）要确认改回旧逻辑后会失败。
