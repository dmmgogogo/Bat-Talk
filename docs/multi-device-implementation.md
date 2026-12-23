# 批二：多端基础实现规格（2026-12-22，已按 fable 审查修订）

目标和分批见 [`multi-device-plan.md`](./multi-device-plan.md) 第 3、4 节；加密格式沿用 [`e2ee-hardening-implementation.md`](./e2ee-hardening-implementation.md)（下称批一规格）。本文定接口、表结构、状态机和并发规则，代码按本文写；要偏离先改本文。

范围：同一账号不限设备数量；批二只发手机端；桌面版是批三，接口在本批留好；网页端不做。

通用约定：

- 编码约定同批一规格 1.4：整数大端，`|` 表示拼接，字符串和未标字节数的二进制先写 2 字节长度。Base64 一律标准格式。本文所有 HKDF 的 salt 都为空。
- 设备号一律取自 token，请求体里的设备号只在登录、注册、`/auth/device-session` 三处有效。
- 身份密钥相关接口仍固定用 `default-device`（批一规格 1.1），本文不改。
- 后端按单进程部署设计：Hub、通话记录、「当前时间」都在一个进程里。要多进程部署得先改本文。
- 迁移编号从 021 起。线上是 MariaDB 11.4；仓库里 001 到 009 是 PostgreSQL 语法，不代表线上结构，以 `SHOW CREATE TABLE` 为准。
- 新错误码（编号被占用就顺延，三种语言文案都要有）：`DEVICE_NOT_AUTHORIZED` 2204、`ACTIVATE_FAILED` 2205、`RECORD_SYNC_CONFLICT` 2306、`PAIRING_NOT_FOUND` 2307、`PAIRING_STATE_INVALID` 2308、`GROUP_KEY_FORBIDDEN`（放群相关号段）。
- 新 WebSocket 类型：`self_sync`、`call_handled_elsewhere`、`device_removed`。
- 不为旧数据做额外兼容：旧版客户端只保证现有行为不变，不做旧设备行接管之类的衔接。

## 1. 设备号与登录会话

### 1.1 设备号

- 客户端首次启动生成 16 字节随机数，写成 32 位小写十六进制，存在不随登出清除、不带账号前缀的 Hive 键 `install_device_id`。卸载重装会换新号，等于一台新设备。
- 服务端校验 `^[0-9a-f]{32}$`，不合格返回参数错误。
- 没传设备号视为旧版客户端，token 里写 `default-device`，行为与现在完全一样。

### 1.2 登录、注册

`POST /auth/login`、`POST /auth/register` 新增可选字段：

| 字段 | 说明 |
|---|---|
| `device_id` | 见 1.1 |
| `device_type` | `ios`、`android`、`macos`、`windows`；传了 `device_id` 就必填 |
| `device_name` | 可选，最长 100，去掉控制字符 |

响应新增 `device_id` 和 `auth_state`（`full` 或 `pending`）。旧版客户端忽略它们。

传了 `device_id` 时，登录在签发 token 之前先写设备行（2.2），再决定授权状态：

| 情况 | `auth_state` |
|---|---|
| 没传 `device_id`（旧版），开关 `require_device_id` 关闭 | `full` |
| 没传 `device_id`，开关打开 | 拒绝，`CLIENT_UPGRADE_REQUIRED` |
| 服务器上该账号没有身份公钥（含新注册） | `full` |
| 设备行的 `identity_fp` 等于服务器当前指纹 | `full` |
| 其他 | `pending` |

账号首次上传身份公钥时，同一事务里把上传设备那一行的 `identity_fp` 写为新指纹：钥就是这台设备生成的，下次登录不必再走挑战。

开关 `require_device_id` 默认 `true`（2026-12-23 起），放 `app.example.conf`。打开时 `default-device` 的 token 在校验时一律按 `CLIENT_UPGRADE_REQUIRED` 拒绝，只放行 `/auth/device-session`、`/auth/refresh-token` 和 `/auth/logout`：续期换出来的仍是 `default-device`，不放行的话，access token 过期的手机装上新版后换不了证。新客户端用旧 token 发出的请求收到这个错误码时，先换证、转正，再自动重试；没换成的按网络错误报，不提示升级，也不退出登录。

续期只认 refresh token：token 里有类型字段 `typ`（`access`、`refresh`）；没有这个字段的旧 token，签发时有效期比 access token（30 天）长的才算 refresh token。access token 拿来续期返回 `2201`。

开关 `legacy_token_until`（`YYYY-MM-DD`，默认空）：过了这天，`default-device` 的 token 一律 `2201`，包括换证和续期。建议填上线日加 180 天，那是旧 refresh token 的最长有效期。

### 1.3 token

`Claims` 新增两个字段，都可缺省：

- `dv`（整数）：签发时设备行的 `session_version`。`default-device` 的 token 不写。
- `st`（整数）：`1` 表示待授权，缺省或 `0` 表示正式。

`GenerateToken`、`GenerateRefreshToken` 改为接收一个结构体（用户、设备号、`tv`、`dv`、`st`），所有调用处一起改。

`ValidateTokenFully` 的顺序：解析 → 黑名单 → `token_version` → 设备会话。

- 设备会话只对非 `default-device` 的 token 检查：设备行必须存在，且 `dv` 等于行里的 `session_version`，否则按 token 无效处理。
- `session_version` 的缓存做法与 `GetUserTokenVersion` 相同（Redis 键 `device_sv:<uid>:<device_id>`），变更时先写库再删缓存。
- 查询出错时与现有 `token_version` 的处理一致（放行）。

刷新 token：原样保留 `device_id`、`dv`、`st`。待授权不能通过刷新变成正式。

重签 token 的两处都要带上调用方的设备号、`dv` 和原来的 `st`：`SetPassword`（`auth_controller.go` 现在写死 `default-device`）和批一的重置身份（重置成功后一律是正式）。

### 1.4 存量安装换设备号

升级后的手机手里是 `default-device` 的 token，刷新也不会变。不换的话两台升级后的手机继续互相顶替。

`POST /auth/device-session`，请求 `{device_id, device_type, device_name}`：

- 只接受设备号为 `default-device` 的正式 token，其他返回参数错误。
- 按 2.2 写设备行，**不写 `identity_fp`**，签发同一账号、新设备号的**待授权** token 和刷新 token，由登录闸门走 1.5 的挑战转正。旧 token 证明不了这台设备持有身份私钥：直接给正式的，拿到旧 token 的人就能得到一台「已授权」的设备。设备行里已有指纹的也要重新证明。
- 例外：账号在服务器上从没登记过公钥，没有东西可证明，直接给正式的，与登录的判断一致（1.2），否则首次上传公钥都做不了。首次登记公钥时，同账号其他设备的登录随之失效（它们没有证明过持有这把钥），返回 `2207`，客户端回登录页说明原因，本机记录保留。
- 可以重复调用：同一个设备号再来一次，复用已有的行，重新签发。
- 服务端**不**作废旧 token。客户端保存新 token 成功后，用旧的一对调用 `/auth/logout` 作废。这样响应丢失时旧 token 还能用，下次启动重试。
- 客户端在登录闸门比对指纹**之前**换证，本机有没有钥、指纹对不对都换；WebSocket 连接前、请求收到 `2305` 时也会换。失败不阻塞使用，下次再试。
- 停在身份不一致、换机询问页、重置待输密码的，换来的会话保持待授权，闸门页照常可用，本机记录不动。1.9.0 的消息缓存文件没有账号前缀，换过账号的手机上几个账号的混在一起。启动和登录时逐个判断，能确证是当前账号的才改名归它：私聊看有没有自己发的，或密文外层的收发双方指纹里有没有自己的（缓存里没有接收人字段）；群聊看有没有自己发的，或本机有没有这个群的密钥。其余的原样留着、任何界面都不显示，等主人登录时再认领；身份不一致页点「查看历史」时，从本机缓存列出会话（名字在服务器上，只显示编号）。
- 换证没成、旧 token 失效、待授权的会话失效、refresh token 到期而退出登录时，**不清本机的聊天记录、附件和密钥**。会清的只有：用户主动登出、注销账号、被其他设备移除，以及带设备号的正式登录被服务器作废（在别处移除、改了密码、重置了身份、管理员重置了密码）。封禁后又解封的（`2714`）也保留。

### 1.5 待授权 token

**它能挡什么**：只知道密码的人不能悄悄读到好友列表、群列表和消息密文，只能走重置身份，而重置会让其他设备全部下线、联系人收到密钥变化提醒。**它挡不住什么**：在 `require_device_id` 打开之前，不传设备号就能拿到正式 token，这个限制对攻击者不存在；所以它在开关打开前只是界面流程，不是安全边界。恶意服务器不在它的防护范围内。

待授权 token 只能调用下列接口，其余一律返回 `DEVICE_NOT_AUTHORIZED`：

- `/auth/logout`、`/auth/refresh-token`
- `/auth/activate/challenge`、`/auth/activate`
- `/keys/status`
- `/keys/identity`，且必须带 `reset_identity=true`
- `/auth/password`，仅当账号还没有密码（见本节末尾）；用管理员给的一次性密码登录的例外，凭一次性密码就能改
- `GET /auth/profile`：要知道有没有密码，才能让没有密码的先设一个
- `/pairing/sessions` 及其下新设备一侧的接口（见第 6 节）

限制在三处同时生效：`BaseController.Prepare`（按路径白名单）、WebSocket 连接（直接拒绝）、刷新接口（保留 `st`）。

**转正：证明持有身份私钥**。服务器没有签名公钥可验，用 X25519 做一次挑战：

1. `POST /auth/activate/challenge` → `{challenge_id, server_pub, nonce, expires_in: 60}`。服务器生成临时密钥对和 32 字节随机数，私钥存 Redis 60 秒，绑定用户和设备号，用一次即删。`challenge_id` 是 16 字节随机数的十六进制。
2. 客户端算 `dh = X25519(身份私钥, server_pub)`，全零就中止。`k = HKDF-SHA256(dh, salt 为空, info = "BT-ACT-v1" | uid(8) | device_id)`，`proof = HMAC-SHA256(k, challenge_id | server_pub(32) | nonce(32) | 当前指纹)`。
3. `POST /auth/activate`，请求 `{challenge_id, proof}`。服务器用临时私钥和该账号当前身份公钥算同样的值，常数时间比较。
4. 通过：设备行 `identity_fp` 写为当前指纹，返回正式的 `token` 和 `refresh_token`。不通过返回 `ACTIVATE_FAILED`。同一设备每小时最多失败 5 次。
5. 客户端保存新 token 后，用待授权的那一对调用 `/auth/logout`。

三个出口都落到这一步：

- 扫码授权（第 6 节）导入私钥后走挑战。
- 现有离线迁移二维码导入后走挑战。
- 重置身份：`/keys/identity` 成功后直接返回正式 token，服务端同时把设备行的 `identity_fp` 写为新指纹，不用再挑战。

没有设置密码的老账号（已定，按放行设密码做）：重置和配对都要密码。如果待授权时不能设密码，只有一台手机的这类用户重装后三条路全断，等于批二新造成的永久失访。

- 账号没有密码时，待授权 token 可以调用 `/auth/password` 设置密码，设完按现有逻辑重签，新 token 仍是待授权。
- 风险与现状相同：这类账号只凭手机号就能登录并设密码（口算题已于 2026-12-23 去掉）。

### 1.6 其他会话规则

- 改密码：`token_version` 自增，全部设备下线，行为不变。其他设备重新登录时，设备行的 `identity_fp` 还在，直接拿到正式 token。
- 重置身份：批一规格不变。其他设备重新登录后 `identity_fp` 不等于新指纹，拿到待授权 token；本机旧钥过不了挑战，进入批一 1.2 的说明页。
- 登出（`/auth/logout`）：一律作废请求带来的一对 token。只有 token 是正式的、设备号不是 `default-device` 时，才同时停用这台设备的行（`is_active` 置 0，`session_version` 自增）并断开这台设备的连接；更新带条件 `session_version` 等于 token 的 `dv`，没有改到行就不断开，迟到的重复登出因此不会影响重新登录的会话。可选参数 `forget_identity=true` 表示这台设备会删掉本机密钥（桌面主动登出），同一条更新里清空 `identity_fp`，重新登录得到待授权 token；不传时保留。待授权 token 和 `default-device` token 的登出不动设备行——1.4、1.5 里换证后作废旧 token 走的就是这条，不能把刚建好的设备行停掉。旧版客户端仍然自己调停用接口。
- 去掉每用户 5 个连接的上限（用户已确认不限设备数量）：删除 `MaxConnPerUser` 的判断和 `removeOldestDevice`。同一设备号重连仍然替换旧连接。
- 注销账号：`token_version` 自增，提交后断开该用户的全部连接。
- 连接登记到 Hub 之后再校验一次 `token_version` 和设备会话，直接查库、不走缓存，失效就断开。移除、改密码、重置身份、登出、注销都是先提交再断开已登记的连接，握手通过但还没登记的连接靠这一步发现。查库在单独的协程里做，不占用 Hub 主循环。
- `last_seen_at` 改为只更新当前设备号那一行；`default-device` 的连接沿用旧行为。

## 2. 设备表

### 2.1 迁移 021（不停机）

现状（本机 `secure_chat` 库）：唯一键 `uk_user_device_type (user_id, device_type)`，`device_id` 全是 `default-device`。线上的索引名以 `SHOW CREATE TABLE devices` 为准。

做法：新增 `install_id`，新版设备的行按 `(user_id, install_id)` 定位；旧行保持 `NULL`，**「旧版行」就是 `install_id IS NULL` 的行**，仍按类型定位。唯一键对 `NULL` 不生效，旧行之间不冲突。

分三步：

```sql
-- 第一步：换二进制之前。旧二进制不读这些列，可以照常运行
ALTER TABLE devices
  ADD COLUMN install_id CHAR(32) NULL,
  ADD COLUMN session_version INT NOT NULL DEFAULT 0,
  ADD COLUMN identity_fp VARCHAR(16) NOT NULL DEFAULT '',
  ADD UNIQUE KEY uk_devices_user_install (user_id, install_id);

-- 第二步：换成新二进制，健康检查通过

-- 第三步：删旧唯一键（名字以线上为准）
ALTER TABLE devices DROP INDEX uk_user_device_type;
```

- 第二步和第三步之间，同一用户同类型的第二台设备写行会撞旧唯一键而失败。这时还没有新版客户端，实际不会发生；第三步紧跟着做。
- 新版设备的行，`install_id` 和旧列 `device_id` 都写设备号。
- `Device` 模型加三个字段，注释改成「新版每台设备一行，旧版每种类型一行」。

回滚：

- 第三步之前：直接换回旧二进制。
- 第三步之后：旧二进制按 `(user_id, device_type)` 取一行，同类型有多行会出错。换回之前先执行下面的 SQL。它会删行，执行前备份 `devices` 表并得到用户确认：

```sql
-- 同一用户同一类型只留最近更新的一行
DELETE d FROM devices d
JOIN devices k ON k.user_id = d.user_id AND k.device_type = d.device_type
 AND (k.updated_at > d.updated_at OR (k.updated_at = d.updated_at AND k.id > d.id));

ALTER TABLE devices ADD UNIQUE KEY uk_user_device_type (user_id, device_type);
```

新增的列和新唯一键留着，旧二进制不读。

### 2.2 设备行的读写

| 调用方 | 定位方式 | 行为 |
|---|---|---|
| 登录、注册、`/auth/device-session`（带设备号） | `(user_id, install_id)` | 没有就插入，有就更新名称和类型；不动 `push_token`、`session_version`。并发插入撞唯一键就改为读取 |
| 新版客户端调设备接口 | `(user_id, token 里的设备号)` | 忽略请求体的 `device_id`；`device_type` 只用于展示 |
| 旧版客户端（token 是 `default-device`）调设备接口 | `user_id`、请求里的 `device_type`、`install_id IS NULL` | 注册、更新推送 token、停用，行为与现在一致 |

- 新版设备写设备行时（注册、更新推送 token），在用户行锁内复核 `token_version` 和设备行的 `session_version`，不一致按 token 失效返回。入口的校验有缓存，不复核的话被移除的设备能把自己写回在用。`PUT /keys/record-sync` 同样复核。
- 旧唯一键删掉后，旧版行的「先查后插」没有约束兜底。注册时先 `SELECT ... FROM users WHERE id = ? FOR UPDATE` 锁住用户行，在同一事务里查和插。
- `/devices/register` 接受的类型扩为 `ios`、`android`、`macos`、`windows`。后两种不接推送，请求里的 `push_token` 忽略（批三用）。
- `/devices/:device_type/deactivate` 路径不变，新版客户端调用时停用的是 token 设备号那一行。
- 手机升级后原来的旧版行还在，推送 token 也还在，所以升级当下推送不断。新行上报同一个 token 时，旧版行上的被下一条规则清掉。

**推送 token 唯一归属**：把 token 写进某一行时，在同一事务里清掉其他所有行上的同一个 token，包括同账号的行。现在的 `releasePushTokenFromOtherUsers` 只清别的账号，同账号两行持同一个 token 会推两次，要改掉并改名。

**推送投递**：`push.Manager.SendToUser` 已经遍历该用户全部在用的行，不改。在线设备是否少推，属批四。

### 2.3 设备列表和单独下线

`GET /devices/list` 返回数组，每项：

| 字段 | 说明 |
|---|---|
| `device_id` | 旧版行为空串 |
| `device_name`、`device_type` | 名称由那台设备自报，界面上要标明，显示前去掉控制字符 |
| `is_current` | 是不是发请求的这台 |
| `is_online` | Hub 里有这个设备号的连接；旧版行看有没有 `default-device` 连接 |
| `is_legacy` | `install_id IS NULL` |
| `authorized` | `identity_fp` 等于服务器当前指纹，或服务器没有身份公钥。不另加列 |
| `last_seen_at`、`created_at` | |

不返回推送 token。旧版行且推送 token 为空的不返回。

`POST /devices/remove`，请求 `{device_id}`：

- 只接受正式 token。目标是本机返回参数错误（本机用登出）；旧版行不能单独下线。
- 事务内：`session_version` 自增，`push_token` 置空，`is_active` 置 0，`identity_fp` 清空。提交后删会话版本缓存，给该设备的连接发 `device_removed` 再断开（Hub 的 `DisconnectDevice(userID, deviceID)`）。
- 被移除的设备下一次请求得到 token 无效，走现有的登出流程。它重新登录后 `dv` 取新值，得到待授权 token：本机还有钥的（手机）自动走 1.5 的挑战转正，用户无感；没有钥的（桌面被移除时已清除）要扫码授权。移除不是拉黑。

界面：「设置 → 所有设备」。

- 列表显示名称、类型、是否在线、最后活跃时间，本机标「本机」，`authorized` 为假的标「待授权」。
- 移除前弹确认：「下线后这台设备需要重新登录。它已经保存的密钥和聊天记录无法远程清除。」
- 旧版设备显示「旧版本，无法单独下线。修改密码可以让全部设备下线」。
- 页面顶部是「授权新设备」入口（第 6 节）。

## 3. 消息同步

### 3.1 游标的提交乱序

自增 id 在插入时分配、提交时才可见。id 小的事务后提交，读的一方已经把游标推过去，这条就永久漏掉。私聊增量、群聊增量、同步事件三个接口用同一个防法：

- 响应新增 `next_after_id`：本次返回的行按 id 升序看，从头起连续满足「创建时间早于当前时间 5 秒」的最后一行的 id。第一行就不满足时**不返回这个字段**（同步事件不带 `after_id` 的查询除外，见 3.6）。当前时间取应用进程的时钟，与写 `created_at` 用的是同一个。同步事件的 `created_at` 存到毫秒，用 5 秒；`messages.created_at` 和 `group_messages.sent_at` 只存到秒，最多比实际早 1 秒，这两个接口按 6 秒算。
- 客户端**保存的游标只用 `next_after_id` 推进**，没有这个字段就不动。`has_more` 为真时，循环里下一次请求用本次返回的最大 id，但不保存它。
- 一轮循环里，只要某一页没有 `next_after_id`，或者它小于该页最大 id，这一轮后面各页都不再推进保存的游标。
- 最近 5 秒的行会被重复拉到，客户端按服务端 id 去重。
- 写入一方：从取 `created_at` 到事务提交不得超过 4 秒，事务里不做网络调用。消息是单条插入，自然满足。同步事件的 `INSERT` 放在事务的最后一条语句，`created_at` 在执行它时才取。注意 ORM 把 `time.Time` 参数格式化到秒，写入和比较都要另外补上毫秒。

### 3.2 私聊增量

`GET /messages/history`：

- 带 `after_message_id`：改为 `ORDER BY id ASC`（现在按 `created_at`），上限仍是 100。
- 不带 `after_message_id`：改为 `ORDER BY id DESC`（现在按 `created_at DESC`）。`before_message_id` 分页同样按 id。
- 两种查询的响应都带 `next_after_id`（按 3.1 的定义）。
- 「只为我删除」的水位过滤保持不变。

发送：`POST /messages/send` 落库后，

- 发给接收方的 `message` 通知在 `metadata` 里加 `message_id`。
- 请求可带 `client_msg_id`（32 位小写十六进制）：重发同一条时返回已入库的那条，不再通知；群聊发送相同。
- 给发送者的其他设备发 `self_sync`（Hub 的 `SendToUserExcept(userID, exceptDeviceID, msg)`），不入离线队列，不发推送。

### 3.3 群聊增量

- `GetGroupMessages` 带 `after` 时已按 id 升序，只加 `next_after_id`。不带 `after` 时由 `sent_at DESC, id DESC` 改为 `id DESC`，也返回 `next_after_id`。
- `SendGroupMessage` 现在广播时跳过发送者这个用户，改为跳过发送者这台设备：对发送者的其他设备发 `self_sync`，不发 `group_message`，避免响提示音。

### 3.4 `self_sync`

```json
{"type":"self_sync","timestamp":0,"metadata":{"kind":"private","conversation_id":1,"message_id":2}}
```

`kind` 取值：`private`（带 `conversation_id`、`message_id`）、`group`（带 `group_id`、`message_id`）、`events`、`identity_record`、`group_key`（带 `group_id`）。内容只有 id，不带密文。

客户端收到后去拉对应的数据，不响提示音、不计未读。会话不在本地列表里就先刷新会话列表。同一个会话（或同一种 `kind`）300 毫秒内的多次触发合并成一次拉取。

旧版客户端把未知类型放进消息流，预期会被忽略 `[待实测]`。

### 3.5 客户端游标

每个账号一个 Hive box `sync_state`，键带环境和账号前缀：

| 键 | 含义 |
|---|---|
| `pc_<会话 id>` | 私聊游标 |
| `gc_<群 id>` | 群聊游标 |
| `ev` | 同步事件游标 |
| `<上面的键>_init` | 是否已初始化。游标本身可以是 0，不能用「有没有值」「是不是 0」来判断 |
| `ikr_seen_<指纹>`、`ikr_hash_<指纹>` | 见第 5 节，实际存在 keys box |

- 游标只由拉取结果推进。本机发送成功、WebSocket 推送都不动它。现在两处取「本地最大服务端 id」当游标的代码（`message_provider.dart`、`group_provider.dart`）都换掉。
- **初始化**（没有 `_init` 标记：老用户升级或新设备）：拉最近 200 条（两页），用结果整体替换这个会话的缓存，只保留本机还没发出去的消息；群聊替换时继续套用本机的 `_clearedBefore` 过滤。游标设为第一页的 `next_after_id`，没有这个字段就设 0。然后写 `_init`。更早的历史仍靠上滑分页。
- **增量**：从游标起按 3.1 循环拉到 `has_more` 为假。触发时机：WebSocket 连上、进入会话、收到 `message`、`group_message` 或 `self_sync`。
- **对账**：WebSocket 重连和进入会话时，再拉最近一页（50 条）。页内有而本地没有的补上。本地有服务端 id、页里却没有的，只有 id 落在「页内最小 id 到本次响应的 `next_after_id`」之间才按已删除移除；响应没有 `next_after_id` 就不移除。
- 去重沿用批一规格 1.4 的 `mid` 规则；旧格式消息按服务端 id 去重。

### 3.6 同步事件表

迁移 022：

```sql
CREATE TABLE IF NOT EXISTS sync_events (
    id         BIGINT AUTO_INCREMENT PRIMARY KEY,
    user_id    BIGINT        NOT NULL COMMENT '这条事件给谁',
    type       VARCHAR(32)   NOT NULL,
    payload    VARCHAR(1000) NOT NULL COMMENT 'JSON',
    created_at DATETIME(3)   NOT NULL,
    KEY idx_sync_events_user (user_id, id),
    KEY idx_sync_events_created (created_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
```

事件与对应的数据修改在同一事务里写入，事件的 `INSERT` 是事务的最后一条语句：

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
- 事件按用户过滤，`min_available_id` 却是全表的。`has_more` 为假时，`next_after_id` 改为返回**全表**的 5 秒水位（定义同下一条），不是「本次返回的行里」的。否则 30 天内没有自己事件的用户，游标一直不动，会被误判为过期。
- 不带 `after_id`：不返回事件，`next_after_id` **一定返回数字**，供新设备初始化：有创建时间早于 5 秒前的行，取其中最大的 id；有行但都不满 5 秒，取现存最小 id 减 1；空表取 0。
- 保留 30 天：后端进程每小时清一次，`DELETE ... WHERE created_at < ? AND id < <当前最大 id> LIMIT 5000` 循环到删不动。**id 最大的一行永远不删**，否则表被清空后 `min_available_id` 变回 0，离线很久的设备发现不了自己的游标已经过期。

客户端：

- 没有 `ev_init`：**先**取初始值并写标记，**再**做 3.5 的初始化。两步之间产生的事件会被重复应用，事件处理必须幂等。
- 重连和收到 `self_sync`（`kind=events`）时循环拉取并应用：删除和清空作用于缓存和界面；已读更新未读数。
- 已初始化且 `ev` 小于 `min_available_id - 1`：说明离线超过保留期。清掉全部消息缓存、`pc_`、`gc_` 游标和它们的 `_init` 标记，重新初始化，`ev` 取初始值。这与「没有初始化」是两条路，不能混用。

### 3.7 离线队列

- `default-device` 的连接连上时写 Redis 标记 `legacy_seen:<uid>`，30 天过期。
- 入队条件由「该用户没有任何设备在线」改为「有这个标记，且没有 `default-device` 连接在线」。队列每次入队都会续期，没有这个标记的话，只用新版的账号没人取，会一直增长。
- 这个判断只写在 `QueueOfflineNotification` 里。`hub.go` 和 `client.go` 里直接调 `offlineQueue.Push` 的三处都改成调它，控制器不再自己判断在线。
- 群发（群消息）一次查出哪些成员有标记，不逐个查。
- 标记要等旧版客户端重连才写。2026-12-23 改为一次切换后旧版连不上，正常上线不用预写；只有回滚到允许旧版使用时才跑 `backend/scripts/mark_legacy_seen`（见 8.4）。
- 只有 `default-device` 的连接在连上时取队列；新版客户端的连接不取、不删。
- 新版客户端不依赖队列：连上后依次拉同步事件、会话列表和群列表、各会话增量。

## 4. 群主自包群密钥

### 4.1 服务端

`DistributeGroupKey` 一次请求带一个 `key_version` 和多个成员的包裹。

- `key_version` 是请求级的字段，必须等于 1（批四做群密钥更换时放开），不是 1 整个请求拒绝。现在版本取自请求，任一成员写一个版本 2 就能让全群取到假密钥。
- 保存前对每一条包裹做两项检查，不通过的**只跳过这一条**，其余照常保存：
  1. 目标是群主时，分发者必须是群主本人。
  2. 目标已有包裹时，只有原分发者、群主、管理员可以覆盖。

- 响应：`{saved: [uid], rejected: [{user_id, reason}]}`。全部被拒才返回 `GROUP_KEY_FORBIDDEN`。
- 保存成功的条目里，目标是分发者自己时，给他的其他设备发 `self_sync`（`kind=group_key`）。
- `UpdateMemberRole` 的目标是群主时拒绝，包括群主改自己。否则群里没有群主，上面第 1 项检查失效。
- 批一的重置身份事务里，删掉该用户在 `group_encrypted_keys` 里 `user_id` 等于自己的全部行。这些包裹是包给旧钥的，新钥解不开；删掉后他重新出现在各群的「待确认成员」里。
- **重新申请群密钥**：`POST /groups/rerequest-key`，请求 `{group_id}`。只限群成员本人，群主除外（群主只认自包）。删掉自己在这个群的包裹行，让自己重新出现在「待确认成员」里；没有行也返回成功。每个账号每小时最多 20 次。客户端在群密钥解不开的横幅上提供「重新申请」，点了之后显示等待确认。它不会自动拿到密钥，仍要群主或管理员确认。
- 群主在一台没有群密钥的手机上重置身份后，拿不回自己群的密钥，这些群对他不可读（已定：接受，与「重置后不找回历史」一致，不加机制；批四的群密钥更换上线后可以换一把新钥继续用）。界面在重置确认里写明「你创建的群将无法再读写」。

迁移 022 同时补唯一键 `(group_id, user_id, key_version)`（本机测试库里没有，仓库的 010 写了但没执行到）。上线前只读自查，第一条应无结果，第二条应只有版本 1，否则先处理数据：

```sql
SELECT group_id, user_id, key_version, COUNT(*) c FROM group_encrypted_keys
GROUP BY group_id, user_id, key_version HAVING c > 1;
SELECT key_version, COUNT(*) FROM group_encrypted_keys GROUP BY key_version;
SHOW INDEX FROM group_encrypted_keys;

ALTER TABLE group_encrypted_keys ADD UNIQUE KEY uk_group_user_version (group_id, user_id, key_version);

-- 分发时按 (group_id, user_id) 锁成员行。已有以这两列开头的索引就跳过；可能有重复成员行，不用唯一键
ALTER TABLE group_members ADD INDEX idx_group_members_group_user (group_id, user_id);
```

### 4.2 包裹格式

- 群主自包：分发者和接收者都是自己，会话密钥由自己的私钥和自己的公钥算出。
- 1.10.0 起 `kSendV3 = true`：用批一规格的 v3 群密钥包裹，分发者和接收者都填自己的 uid。读取端两种都要能读。

### 4.3 客户端

分发和接收的代码在 `group_key_distributor.dart`。

- **建群**：生成群密钥并存到本机后立即上传自包。失败就写标记 `gk_selfwrap_pending_<gid>`，启动和重连时重试。
- **存量补传**：闸门放行后，对自己是群主且本机有密钥的群，串行执行：取自己的包裹；没有，或者用自包的密钥解不开，就上传；成功后写 `gk_selfwrap_done_<身份指纹>_<gid>`，以后不再检查。每个群间隔 200 毫秒。本机没有密钥的群不处理。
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
    `blob`        MEDIUMTEXT  NOT NULL,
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
- 明文：`{"contacts":{"<uid>":{"current":"<公钥>","history":["<公钥>"],"verified":true,"gen":0}},"owned_groups":[1]}`。`owned_groups` 是自己创建的群的 id，升序去重，缺失按空处理。`gen` 是这个联系人已确认的换钥次数；`verified` 绑定 `current`。`pending` 是本机状态，不同步。
- 记录在 `contact_key_service.dart` 和 `e2ee/identity_key_record.dart`，`gen` 是本批新加的字段：用户确认换钥时加 1，已有的记录记 0。

### 5.3 合并规则

对每个联系人，本机记录 L 与远端记录 R 合并，结果与先后顺序无关。先看继承关系，再看 `gen`：

| 情况 | 结果 |
|---|---|
| 只有一边有 | 采用有的那边 |
| `current` 相同 | `history` 取并集，`verified` 取或，`gen` 取大 |
| L 的 `current` 在 R 的 `history` 里，R 的 `current` 不在 L 的 `history` 里 | 采用 R（另一台设备上已确认换钥），`history` 取并集 |
| R 的 `current` 在 L 的 `history` 里，L 的 `current` 不在 R 的 `history` 里 | 保留 L，`history` 取并集 |
| 互相都在对方的 `history` 里 | 采用 `gen` 大的一边；`gen` 相等算冲突 |
| 互相都不在 | 冲突 |

- **冲突**：本机 `current` 不变，把 R 的 `current` 写入 `pending`，停止向该联系人发送和分发，提示「你的另一台设备记录了不同的密钥」，走批一规格 1.3 的确认流程。
- 合并后 `current` 等于本机的 `pending` 时，清掉 `pending`（另一台设备已经替用户确认过了）。
- 处于冲突的联系人，上传时原样保留远端那一条，也不参与「是否与远端不同」的比较。否则两台设备会轮流用自己的记录覆盖对方。用户确认后 `gen` 加 1，按正常规则上传。
- 冲突时用户也可以保留本机的 `current`：R 的 `current` 进 `history`，`gen` 加 1，`verified` 不变，清掉 `pending`，按正常规则上传。界面同时列出两把钥的安全码，让用户核对后选。
- **自己的群**（`owned_groups`）取并集，只增不减（群主不能转让），另一台设备据此写本机标记 `gk_owner_<gid>`。有标记的群一律按群主的规则接收群密钥，不听服务器的。标记的来源：本机建群时；服务器说我是群主、并且自包已验证能解开或刚由本机上传时（存量群）；其他设备同步或授权载荷带来时。
- 合并结果与远端不同才上传，上传的版本号取 `max(本机见过的最高版本, 远端版本) + 1`。返回冲突就重新拉取、合并、再传，最多 3 次。

### 5.4 时机

- 启动、WebSocket 重连、收到 `self_sync`（`kind=identity_record`）时拉取并合并。
- 本机记录有变化（首次记录、确认换钥、标为已验证）后上传。
- 首次记录一个联系人的公钥之前先拉一次；拉不到就先按本机记录，之后合并时再比对。
- 扫码授权的载荷里带全部记录、当时的版本号和密文哈希，新设备以它为起点。

### 5.5 防回滚

本机按身份指纹保存见过的最高版本 `ikr_seen_<指纹>` 和该版本密文的 SHA-256 `ikr_hash_<指纹>`（对 Base64 解码后的 `blob` 字节算）。拉取结果出现下面任一情况，都不合并，提示「服务器返回的验证数据异常」，并用本机记录重新上传：

- 版本低于见过的最高版本，或者见过版本却返回「没有」。
- 版本相同但密文哈希不同。
- 解密失败，或 `identity_fp` 不是本机这把钥。

`ikr_seen` 和 `ikr_hash` 只在三种时候写：上传成功后、拉取结果通过上面的检查后、导入授权载荷时。上传返回冲突时不写。

挡不住的：服务器一直只给某台设备旧版本（这台设备没见过新的）。这种情况下各设备的记录分叉，要等对方真的换钥、或者数据同步恢复时才会以冲突的形式暴露。

### 5.6 查询联系人当前公钥

现在只能靠取密钥包知道「对方当前是哪把公钥」，每次消耗对方一个一次性 PreKey。新增只读接口：

`POST /keys/identity/lookup`，请求 `{user_ids: [...]}`，最多 100 个 → `{keys: [{user_id, identity_key, fingerprint}]}`。

- 不消耗 PreKey，不写任何数据。返回完整公钥，取值与 `/keys/status` 的「当前钥」一致。
- 只返回与调用者是好友、同在一个群、或者有过会话的用户；其余的和没有公钥的用户直接不出现在结果里，不报错。
- 限流：每个用户每分钟 300 次（每次发消息都会查一次）。
- 客户端 `ServerContactKeySource.currentIdentityKey` 改用它。结果仍然不可信，照常走公钥固定的比对。取密钥包的调用不再用于查公钥。

## 6. 扫码授权（方案 C）

角色：N 是新设备（待授权 token，没有私钥），O 是已登录设备（正式 token，有私钥）。N 显示二维码，O 扫。

### 6.1 接口

状态存 Redis，键 `pairing:<pairing_id>`，状态转移用 Lua 脚本保证每一步只成功一次。

| 接口 | 谁调 | 作用 |
|---|---|---|
| `POST /pairing/sessions` | N | 建会话，返回 `pairing_id`（服务器生成 16 字节，十六进制）和 `expires_in: 120`。同一设备建新的会作废旧的；每个账号每小时最多 60 次（二维码每 120 秒自动换一张，10 次约 20 分钟就会用完） |
| `GET /pairing/sessions/:id` | N | 轮询，每 2 秒。返回 `status`；`delivered` 之后带 `eph_pub_o` 和 `ciphertext` |
| `POST /pairing/sessions/:id/received` | N | 请求 `{nonce}`，16 字节随机数。只接受一次 |
| `POST /pairing/sessions/:id/complete` | N | 请求 `{confirm}`。服务器删掉密文 |
| `GET /pairing/sessions/:id/peer` | O | 返回新设备的名称、类型、`status`、`nonce`、`confirm`。会话不属于调用者的账号时返回 `PAIRING_NOT_FOUND` |
| `POST /pairing/sessions/:id/payload` | O | 请求 `{eph_pub_o, ciphertext}`，密文不超过 1MB。只接受一次 |
| `POST /pairing/sessions/:id/cancel` | 双方 | 作废 |

- O 一侧的接口只接受正式 token，N 一侧只接受建会话的那台设备。
- 账号没有设置密码时，建会话返回 `PASSWORD_NOT_SET`。
- 状态不对的调用返回 `PAIRING_STATE_INVALID`。
- 新设备的名称是它自报的，O 的界面要写明「对方设备自称」，显示前去掉控制字符。

状态机：

```
waiting ──payload──▶ delivered ──received──▶ acknowledged ──complete──▶ done
   │                     │                        │
   └──── 过期或 cancel ───┴────────────────────────┴──▶ 作废（键删除）
```

- `waiting` 最多 120 秒。进入 `delivered` 后键的过期时间重设为 120 秒，留给用户输入短码。`done` 保留 60 秒供 O 读取确认值。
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

共 89 字节。临时私钥和 `S` 只在 N 的内存里，离开页面、切到后台或过期就清掉。N 本地也计时 120 秒，到时换一张新码（新会话、新密钥）；**一旦拿到密文就停掉这个计时**，否则用户输短码时会话被换掉。

### 6.3 密钥和载荷

- O 生成临时密钥对，`dh = X25519(O 的临时私钥, eph_pub_n)`，全零就中止。
- 握手记录 `T = "BT-PAIR-v1" | uid(8) | pairing_id(16) | eph_pub_n(32) | eph_pub_o(32) | 身份指纹`。
- `K = HKDF-SHA256(dh | S, info = T)`，取 64 字节：前 32 是加密密钥 `K_enc`，后 32 是 `K_mac`。
- `ciphertext = iv(12) | AES-256-GCM(K_enc, iv, 明文, 附加认证数据 = T)`，传输时 Base64。
- 明文是 JSON：

```json
{"v":1,"uid":1,
 "identity":{"priv":"<32 字节>","pub":"<32 字节>"},
 "group_keys":[{"gid":1,"kv":1,"key":"<32 字节>"}],
 "identity_records":{"<uid>":{"current":"","history":[],"verified":false,"gen":0}},
 "owned_groups":[1],
 "ikr_version":0,"ikr_hash":"<十六进制，没有时为空串>"}
```

- `owned_groups` 与 5.2 的相同，缺失按空处理。
- 群密钥带本机全部群、全部版本。不带归档的旧身份钥。
- 大小估算：200 个群加 500 个联系人约 100KB，上限 1MB。

### 6.4 短码

防的是：偷看到二维码的人与服务器合谋，抢先给 N 送一份用攻击者私钥做的载荷。

- N 拿到密文后先解密，成功才生成 `nonce` 并调用 `received`。此后 N 不再接受这个会话的其他密文。
- `短码 = HMAC-SHA256(K_mac, "BT-PAIR-SAS" | SHA-256(密文) | nonce)`，取前 4 字节按大端转整数，对 1000000 取余，补零到 6 位。SHA-256 对 Base64 解码后的密文字节（含 `iv`）算，不对 Base64 文本算。
- O 轮询 `peer` 拿到 `nonce` 后**显示**短码，只接受第一次拿到的 `nonce`。
- N **不显示**短码，让用户输入 O 上显示的 6 位数，在本机与自己算出的值做常数时间比较。一致才写入；**输错一次就作废会话**，要重新开始。
- `nonce` 必须在密文固定之后才产生：攻击者要让 O 显示的数字等于 N 期望的数字，得在不知道 `nonce` 时先把密文定下来，只有百万分之一的机会；而 O 的 `K_mac` 攻击者算不出来，无法反过来挑 `nonce`。

### 6.5 流程

**O（「设置 → 所有设备 → 授权新设备」）**

1. 页面先显示警告：「授权后，这台新设备可以永久读取你的消息，无法远程收回。不要扫描别人发给你的二维码。」确认后才打开扫码。只在这个页面里扫；系统相机扫到的内容不触发任何动作，不注册链接协议。
2. 校验前缀、版本、长度，`uid` 等于本机账号。
3. 调 `peer`：会话存在、状态是 `waiting`。显示新设备自称的名称和类型，用户点「授权」。
4. 本机闸门不是 `ready`（指纹不一致、有待确认的重置）时拒绝授权。
5. 算密钥、加密、调 `payload`。
6. 轮询 `peer`：拿到 `nonce` 显示短码和「在新设备上输入这 6 位数字」；拿到 `confirm` 且等于 `HMAC-SHA256(K_mac, "BT-PAIR-DONE" | T)` 时显示「新设备已导入」；过期还没有就显示「未能确认新设备是否导入」。
7. 离开页面时清掉临时私钥和 `K`。

**N（闸门的询问页）**

1. 建会话，显示二维码，轮询。
2. 拿到密文：停掉换码计时。解密失败就作废会话，提示重新开始。
3. 检查明文：`uid` 等于本机账号；由私钥算出的公钥等于 `identity.pub`；公钥指纹等于 `/keys/status` 的当前指纹。任一不符就作废。
4. 调 `received`，显示输入框，等用户输入短码。输错就调 `cancel` 并清掉内存里的密钥。
5. 在 `runWithKeyWriteLock` 里一次写入：身份密钥、群密钥、公钥记录、`ikr_seen`、`ikr_hash`。复用 `KeyMigrationService.importPayload` 的写入和自检部分。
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
- 旧版手机没有授权页：询问页写明「已登录的设备需要先升级到最新版」。

## 7. 多设备来电

### 7.1 通话能力声明

WebSocket 连接地址加查询参数 `call=1` 或 `call=0`，缺省按 1。手机传 1；批三的桌面端传 0，并且直接忽略收到的通话信令。`Client` 上加 `callCapable` 字段。下面说的「设备」「连接」都只指支持通话的。

### 7.2 服务端状态

`pendingCalls` 换成两张表：响铃中的（每个被叫最多一条）和已接听的（按双方账号）。

```go
type callSession struct {
    callerID, calleeID int64
    callerDevice       string          // 发出 offer 的那台
    callID             string          // offer 的 metadata.call_id
    offer              *WebSocketMessage
    delivered          map[string]bool // 已向它投递过 offer 的被叫设备
    confirmed          map[string]bool // 回过 ringing、busy、reject、answer 的被叫设备
    declined           map[string]bool // 自动回绝的被叫设备
    answeredBy         string          // 接听的那台，空表示还在响铃
    expireAt           time.Time       // 响铃期 30 秒
}
```

旧版客户端的连接设备号都是 `default-device`，在这些集合里算一台。

### 7.3 规则

**offer**

- 发起频率：每个主叫对同一被叫每分钟最多 6 次，合计每分钟最多 20 次，超过回 `call_busy`，不响铃不推送。
- 被叫正在响铃、主叫是另一个人：给新主叫回 `call_busy`，不覆盖原来的记录。同一个主叫再发 offer 就替换记录。
- 否则建响铃记录，然后：
  - 给被叫全部在线连接投递，记入 `delivered`。
  - 给被叫**全部在用的手机设备行**（`ios`、`android`）发推送，不看是否在线。连接在线不代表手机在前台，也不代表这次投递真的送到了。
- 服务器不再因为「被叫已有一通已接听的通话」而自己回忙线。通话中的那台设备会自动回 `call_busy`，按下面的汇总处理，被叫的其他设备照常响铃。

**已投递不等于已送达**

- 设备回过 `call_ringing`、`call_busy`、`call_reject`、`call_answer` 中任意一个，才记入 `confirmed`。
- 响铃期内，被叫的任何一台还没 `confirmed` 的设备连上或重连，就再投递一次 offer。客户端按 `call_id` 去重（批一规格 1.5 已要求），不会重复响铃。
- 不支持通话的连接连上时不触发任何动作。

**振铃、忙线、拒接**

- `call_ringing`：转给 `callerDevice`。发起时被叫没有设备在线，服务器自己给主叫发一条，没有发送方，`metadata.callee_offline = 1`：主叫显示「对方可能不在线」，收到设备发来的振铃后改为「对方振铃中」。
- `call_busy`，以及 `metadata.reason` 非空的 `call_reject`（批一规格 1.5 的 `clock_skew`、`upgrade_required`）是单台设备的自动回复：只把这台记入 `declined`，不转给主叫。下面这个集合里的设备都已回绝时，才把最后一条转给主叫并结束；否则等其他设备或到期。集合是：`is_active` 且 `push_token` 非空的手机设备行对应的设备（旧版行对应 `default-device`），加上当前在线的连接。升级后留下的、推送 token 已被清空的旧版行不算，否则永远凑不齐。
- `reason` 为空的 `call_reject` 是用户手动拒接：转给主叫，给被叫其他已投递的设备发 `call_handled_elsewhere`（`metadata.reason = "rejected"`），结束。
- 30 秒到期没人接：按现有逻辑通知主叫，并给被叫已投递的设备发 `call_handled_elsewhere`（`reason = "timeout"`），结束。

**接听**

- 第一个 `call_answer`：记 `answeredBy`，记录从响铃表移到已接听表，转给 `callerDevice`，给被叫其他已投递的设备发 `call_handled_elsewhere`（`reason = "answered"`）。
- 同一对账号可以用不同的设备同时有几通已接听的电话，按 `call_id` 和设备区分。新接通的两台设备里任何一台还留着旧记录，就把旧记录删掉（一台设备同时只能通一个话）。
- 之后别的设备再发 `call_answer`：丢弃，并给它回 `call_handled_elsewhere`。

**ICE、校验、挂断**

- 接听前：主叫的 `call_ice` 投给被叫全部已投递的设备；主叫挂断投给它们全部并结束。被叫设备发出的信令只转给 `callerDevice`。
- 接听后：`call_ice`、`call_sas`、`call_hangup` 只在 `callerDevice` 和 `answeredBy` 之间转发。
- 主叫的其他设备始终收不到这通电话的信令。
- 找不到通话记录的信令（记录已过期、服务重启过）：按现有逻辑转给对方全部支持通话的连接。

**已接听记录何时删除**

- 任一方发 `call_hangup`，或通话中的设备被踢下线、由服务器代发（见 `Hub.endRevokedCalls`）。
- `callerDevice` 或 `answeredBy` 的连接断开或被同设备号的新连接替换，60 秒内没有续上。
- 满 4 小时。

**旧版客户端**

- `default-device` 的连接不认识 `call_handled_elsewhere`，对它改发 `call_hangup`（发送者填主叫）。它会记一条未接来电，属于预期。
- 旧版的 `call_reject` 没有 `reason`，按手动拒接处理。

### 7.4 客户端

- 收到 `call_handled_elsewhere`：停止响铃、关掉来电界面，不回任何信令。`answered` 提示「已在其他设备接听」且不记未接来电；`rejected` 不记未接；`timeout` 记未接来电。
- 自动回的 `call_reject` 一律带 `metadata.reason`，服务器只看有没有，不看内容；用户手动拒接不带。取值：
  - `clock_skew`：来电时间晚于本机超过 5 分钟
  - `upgrade_required`：对方发来明文来电，本机只接受密文
  - `contact_key_changed`：对方公钥有未确认的变更
  - `contact_key_unreadable`：本机保存的对方公钥记录损坏或不可用
  - `security_check_failed`：DTLS 指纹不合规等安全检查未通过
  - `timeout`：本机响铃超时，没人接
  - `device_error`：点了接听，但麦克风等本机故障接不起来
- 身份只读的设备不响铃，也不回任何信令。
- 推送唤醒后连上 WebSocket，会收到补投的 offer，按 `call_id` 去重。
- 通话信令的加密（批一规格 1.5）绑定的是双方账号，不绑定设备，任何一台都能解，不用改。已处理的 `call_id` 各设备各自保存。

## 8. 任务拆分

按文件归属拆，同一时间一个文件只属于一个任务。子代理大约有 20 轮的上限，每份要能一次做完；做不完就停下报告，不要留半截。批一全部提交之后，客户端任务才能开始。

### 8.1 后端（5 份）

B1 先做。B1 把后面四份要用的接口都定好并放空实现，之后 B2、B3、B4、B5 可以同时做。

| 任务 | 内容 | 独占文件 | 前置 |
|---|---|---|---|
| B1 会话和设备行 | 1.2、1.3、1.4、1.6 的登出和 `last_seen_at`、2.1、2.2（含推送 token 归属、停用）、1.5 里「账号没有密码时待授权 token 可以设密码」的判断。`friend_controller.go` 里自己判断在线的地方改成直接调 `QueueOfflineNotification`。另外一次加完：全部新路由、错误码、三种语言文案、配置项；其他任务的控制器方法先放返回「未实现」的空方法；Hub 的 `SendToUserExcept`、`DisconnectDevice`、`OnlineDeviceIDs(userID)` 放空实现 | `utils/jwt_util.go`、`controllers/api/token_validator.go`、`auth_controller.go`、`dto/auth.go`、`models/auth/user.go`、`friend_controller.go`、迁移 021、`routers/router.go`、`conf/error_code.go`、`conf/locale_*.ini`、`conf/app.example.conf`、新 `services/websocket/hub_devices.go`（只放三个空方法） | 无 |
| B2 授权和设备管理 | 1.5（白名单、挑战）、重置身份事务里的三处新增（写 `identity_fp`、删公钥记录同步行、删群密钥包裹行）和重签 token、2.3 | `controllers/api/base.go`、新 `auth_activate_controller.go`、`key_controller.go`、`models/key/key.go`、`device_controller.go`、`dto/device.go`、新 `models/auth/device_session.go` | B1 |
| B3 连接和来电 | 1.6 的连接上限、按设备号调用 B1 提供的 `last_seen_at` 更新函数、WebSocket 拒绝待授权 token、`call` 参数、3.7、三个 Hub 方法的实现、第 7 节 | `services/websocket/*`（含 `hub_devices.go`）、`websocket_controller.go`、`services/push/manager.go` | B1 |
| B4 消息同步和群密钥 | 3.2、3.3、3.6、4.1、迁移 022 | `message_controller.go`、`group_controller.go`、`models/message/*`、`models/social/*`、新 `sync_controller.go`、新 `models/sync/event.go`、`dto/message.go`、`dto/social.go` | B1 |
| B5 配对、记录同步、公钥查询 | 5.1、5.6、6.1、迁移 023 | 新 `pairing_controller.go`、新 `record_sync_controller.go`、新 `key_lookup_controller.go`、新 `models/key/record_sync.go`、新 `dto/pairing.go` | B1 |

- B4 的 `message_controller.go`、`group_controller.go` 里调离线队列的地方同样改成直接调 `QueueOfflineNotification`。
- B2 删公钥记录同步行、删群密钥包裹行都直接写 SQL，不依赖 B4、B5 的代码；测试库要先建好 022、023 的表。
- B3 太大时拆成两份先后做：连接和离线队列一份，来电一份。

### 8.2 客户端（6 份）

F1 先做，并把后面要互相引用的类和页面放空实现。之后 F2、F3、F4、F6 可以同时做，F5 最后。

| 任务 | 内容 | 独占文件 | 前置 |
|---|---|---|---|
| F1 设备号和会话 | 1.1、登录注册字段、`device-session`、保存 `auth_state`、WebSocket 的 `call` 参数和三个新类型、待授权时不上报设备。一次加完全部新文案键。放空实现：`DeviceActivation`、`GroupKeySelfWrapService.run()`、`IdentityRecordSyncService.sync()`、`SyncCoordinator`、`PairingRequestScreen`、`DeviceListScreen` | `config/app_config.dart`、新 `services/device_identity.dart`、`services/auth_service.dart`、`api_service.dart`、`device_service.dart`、`push_token_service.dart`、`websocket_service.dart`、`ui/i18n/app_text.dart` | B1 |
| F2 闸门和挑战 | 1.5 的挑战、6.7 | 新 `services/device_activation.dart`、`key_migration/identity_key_gate.dart`、`ui/screens/auth/key_gate_screen.dart`、`migration_prompt_screen.dart` | F1、B2 |
| F3 消息同步 | 3.4、3.5、3.6 的客户端部分；在 `home_screen.dart` 的启动和重连回调里调用 F4 的两个服务 | `providers/message_provider.dart`、`group_provider.dart`、`message_cache_service.dart`、`message_service.dart`、新 `services/sync/*`、`chat_screen.dart`、`group_chat_screen.dart`、`home_screen.dart` | F1、B4 |
| F4 群密钥和公钥记录 | 4.2、4.3、5.2 到 5.6 的客户端部分；记录的导出和导入方法（给 F5 用） | 新 `services/group_key_selfwrap_service.dart`、`group_key_distributor.dart`、`create_group_screen.dart`、`contact_key_service.dart`、`e2ee/identity_key_record.dart`、新 `e2ee/identity_record_sync_codec.dart`、新 `services/identity_record_sync_service.dart`、`key_service.dart` | F1、B4、B5 |
| F5 扫码授权和设备页 | 6.2 到 6.6 的客户端部分、2.3 的界面、9.2 的调试输入 | 新 `services/pairing/*`、新 `ui/screens/devices/*`、`profile_screen.dart`、`key_migration/key_migration_service.dart` | F2、F4、B2、B5 |
| F6 来电 | 7.4 | `services/call_service.dart`、`call_signaling.dart`、`ui/screens/call/*` | F1、B3 |

- 配对的编码、密钥派生、短码，挑战的 `proof`，公钥记录的加解密和合并，都写成不依赖界面和网络的纯函数，带固定输入输出的测试向量。
- F5 太大时拆成两份先后做：配对的纯函数和服务一份，两个页面一份。

### 8.3 测试和反例

每一项安全检查都要有反例：去掉这项检查，测试必须失败。后端集成测试要设 `TEST_MYSQL_DSN` 和 `TEST_REDIS_ADDR`，不设会静默跳过。

| 任务 | 必须有的测试 | 反例 |
|---|---|---|
| B1 | 授权状态判断表逐行；刷新后 `st`、`dv` 不变；`device-session` 只收 `default-device`、重复调用结果一致；改密码后重签的 token 带原设备号；待授权和 `default-device` 的登出不停用设备行；两台同类型新版设备各有一行；旧版按类型注册、停用仍可用，并发注册只有一行；同一推送 token 只留在最后写入的行 | 去掉 `dv` 比较；登出一律停用设备行；旧版行不加用户行锁；推送 token 只清别的账号 |
| B2 | 待授权 token 调非白名单接口被拒；挑战成功、`proof` 错、过期、重复使用；重置后设备行指纹更新、同步行和包裹行被删；移除一台后它的 token 失效、另一台不受影响 | 去掉路径白名单；挑战不校验 `proof`；移除时不加 `session_version` |
| B3 | 8 个不同设备号同时在线；同设备号重连替换旧连接；待授权 token 连不上；新版连接不取离线队列；没有 `legacy_seen` 不入队；`call=0` 的连接不影响来电；未确认的设备重连后再收到 offer；一台自动回忙线时其他台继续响；一台接听后其他台收到 `call_handled_elsewhere`；到期发 `timeout`；接听后 `call_sas` 只到接听那台 | 恢复连接上限；offer 只投一次；忙线直接转给主叫；不同主叫的 offer 覆盖记录 |
| B4 | 增量按 id 升序、整页按 id 倒序；`next_after_id` 不越过 5 秒内的行；发送者其他设备收到 `self_sync`、发送设备收不到；每种事件与数据修改同事务（回滚后没有事件）；清理后 id 最大的一行还在；不带 `after_id` 的三种情况；`key_version` 不是 1 整个请求被拒；包裹两项检查逐条跳过、全部被拒才报错 | 排序改回 `created_at`；`next_after_id` 直接取最大 id；去掉群主包裹的检查；一条被拒就整个请求失败 |
| B5 | 条件写的冲突；指纹不符被拒；配对状态机每一步只成功一次；别的账号读不到会话；过期后读不到密文；公钥查询只返回有关系的用户、不消耗 PreKey、超过 100 个被拒 | 去掉条件写；`payload` 可重复提交；公钥查询不查关系 |
| F1 | 设备号生成一次后不变；待授权时不连 WebSocket、不上报设备 | 待授权当作正式放行 |
| F2 | `proof` 的测试向量；闸门各分支：有钥待授权走挑战、挑战失败进说明页、网络失败停在验证页 | 跳过挑战直接放行 |
| F3 | 本机发送不推进游标；游标为 0 且已初始化时不重新初始化；手机发 100、电脑发 102 后两端都有；120 条离线消息循环拉完无重复；对账不移除 `next_after_id` 之后的本地消息；游标过旧时清缓存重建；事件重复应用结果不变；300 毫秒内多次触发只拉一次 | 游标取本地最大 id；不循环；对账按整页范围移除 |
| F4 | 合并表逐行，并交换 L、R 验证结果一致；合并后清 `pending`；冲突时不上传本机那一条；版本回退、同版本不同密文、解密失败都报警；群主的群拒收别人包的密钥；两种包裹格式都能读 | 去掉版本检查；群主的群接受任意包裹；先比 `gen` 再看继承 |
| F5 | 编码和密钥派生的测试向量；替换 `eph_pub_o`、改密文一个比特、换 `pairing_id`、换 `uid` 都解密失败；`nonce` 不同短码不同；短码输错后会话作废且没有写入；载荷指纹与服务器不符时不写入 | 附加认证数据去掉 `T`；密钥派生去掉 `S`；短码输错可以重试 |
| F6 | 三种 `reason` 的处理；补投的 offer 不重复响铃 | 不按 `call_id` 去重 |

### 8.4 上线顺序（2026-12-23 改为一次切换，没有过渡期）

只支持 1.10.0 及以后的客户端，旧版一律提示升级。代码默认值和 `app.example.conf` 已经是新规则：`reject_login_without_password`、`reject_register_without_password`、`reject_identity_overwrite`、`require_device_id` 都是 `true`；客户端 `kSendV3`、`kSendEncryptedCall` 都是 `true`。

**先后步骤**（部署、发布、改正式服配置都要先得到用户确认）：

0. **确认没有测试入口**（用户 2026-12-23 要求）：发版脚本会在三端的包里搜 `DEBUG_PAIR_COPY`、`DEBUG_PAIR_PASTE` 等标记，搜到就停；版本号连点 10 次的调试日志只在测试环境的包里有。打出正式包后再人工看一遍：设备授权的两个页面、设置页底部连点版本号、登录页，不能有任何测试按钮、测试地址或 DEBUG 字样。
1. **准备新包**：1.10.0 三端打包并在自己的设备上走完实测；iOS 在 TestFlight 过审、可以下载，但先不通知用户。
2. **上线前查数据**（只读）：
   - **结构**：执行 `backend/database/checks/001_020_schema_check.sql`，缺的排在最前面。「缺，必须补」的按来源里的编号先执行对应脚本；「影响性能」的低峰期补；「可有可无」的不用管。
   - 没有密码的账号数（`password-auth-spec.md` 7.4 的 SQL）、4.1 和批一规格末尾的自查 SQL。没有密码的账号会受影响，见下。
   - 没有身份公钥的账号数：

     ```sql
     SELECT COUNT(*) FROM users u WHERE u.deleted_at IS NULL AND NOT EXISTS (
       SELECT 1 FROM identity_keys k WHERE k.user_id = u.id AND k.device_id = 'default-device' AND k.is_active = 1);
     ```

     这些账号的手机换证后直接是正式会话，第一台登记公钥的会让同账号其他设备重新登录。
   - 2026-12-23 对线上的核对结果（MariaDB 11.4.5）：020 没有执行过；群密钥包裹有 2 组重复，版本都是 1；`uk_user_device_type` 名字与 021_3 一致；`group_members` 只有单列索引、没有重复；没有公钥的账号 1 个。
3. **迁移**：先备份数据库，再按这个顺序执行，都在换二进制之前。每个脚本都可以重复执行，中途断了从头再来即可。

   | 顺序 | 脚本 | 说明 |
   |---|---|---|
   | 1 | `020` | 021_1 的前提，没有它每次写推送 token 都会锁全表 |
   | 2 | `021_1` | |
   | 3 | `022_0` | 群密钥包裹去重。先加 `SET @dry_run = 1;` 试跑，看打算怎么处理；试跑什么都不改，有重复时 `problems` 不为 0 是正常的。正式执行后 `problems` 应为 0。有「不动，要人选」的组时按脚本开头的说明处理 |
   | 4 | `022`、`023` | 不先跑 022_0，022 的唯一键会建不上 |
   | 5 | `024`、`025` | 缺列会让设备、登录等接口全部报错 |
   | 6 | 换二进制，健康检查通过 | 第 5 步 |
   | 7 | `021_3` | 紧跟着执行，不能提前 |

   不用跑 `mark_legacy_seen`：它只让旧版重连后能从离线队列取到通知，而切换后旧版连不上，新版也不取队列。新版升级后不靠队列补：待处理的好友请求和好友列表在进首页时从服务器取；消息缓存没有初始化标记，整段从服务器重拉，删掉的、清空的自然不在。队列里剩下的 30 天内自己过期。
4. **改正式服 `app.conf`**：
   - 四个开关删掉或写成 `true`。**线上如果留着从旧示例抄来的 `= false`，新默认值不会生效。**
   - `[upgrade]`：`force = true`，`min_ios_version`、`min_android_version`、`min_macos_version` 填新包的版本号（如 `1.10.0+20`），`message` 和两个地址照 `app.example.conf`。旧版只认这里，不认签名清单的 `min_build`。
   - `legacy_token_until`：建议填上线日加 180 天。
   - 管理后台要开的话，`[admin]` 段按 [`admin-console.md`](./admin-console.md) 配。
   - **nginx**（和 `app.conf` 一起改，`nginx -t` 通过后再 reload）：
     - 域名下**每一个**转发到后端的 `location` 都要设 `proxy_set_header X-Real-IP $remote_addr;` 和 `proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;`。线上 `bat-talk.example.com` 有三个，第一个（配置第 712 行附近）两个都没设，要补上。限流和后台名单靠它们认来源 IP：都不设时，所有人会算成同一个 IP（`127.0.0.1`），首次设密码每小时合计只剩 100 次、登录每分钟合计 60 次，客户端还能自己填一个地址绕过限流。
     - `client_max_body_size` 现在是 `20M`，改成 `52M` 以上，否则大附件会被以 413 拒绝。
5. **安装包先就位**：先上传安装包和签名清单，确认下载站的地址已经指向新包、iOS 的 TestFlight 可以下载，**再同时**换上新配置和新后端程序并重启。后端一换旧版立即不能用，那时必须已经能下到新包。安装包就位到后端切换之间要短：先装上新版的人，连旧后端用不了。
6. **验证**：
   - 不带 `device_id` 调 `/auth/login`、`/auth/verify-sms` 得到 `2305`。
   - 下面两条带 `device_id`（32 位小写十六进制）的，要同时带 `device_type`（如 `ios`），否则得到的是参数错误。
   - 不带密码注册得到 `2704`。
   - 用一个没有密码的测试账号登录得到 `2701`。
   - 拿 access token 去续期得到 `2201`。
   - `/api/health` 的 `upgrade.force` 为 `true`；一台 1.9.0 冷启动弹出不能关闭的升级框，覆盖安装新版后不用重新登录、历史都在。
   - 新版之间收发消息、语音和视频通话正常。

**旧版（1.9.0）会看到什么**：冷启动弹出不能关闭的升级框（1.1.3 及更早没有这个弹窗）；登录、注册在登录页显示「当前版本过低，请升级到最新版本后再试」；一直开着没重启的，WebSocket 连不上（服务器日志「拒绝未上报设备号的客户端」带累计次数，按次数不按用户），各接口返回同一句提示。登录状态保留，装上新版后自动换证（`/auth/device-session`），不用重新登录。续期接口因此对旧 token 放行，换出来的仍是 `default-device`，只能换证、续期和登出。

**没有密码的老账号**：
- 还在登录状态：装上新版后自动换证、用本机身份钥转正，然后必须先设密码才能进首页，设完继续使用。access token 过期、只剩 refresh token（180 天内）的也走得通：先续期，再换证，再设密码。启动时查不到服务器的先放行进首页，连上后再要求设密码。
- 设第一个密码：每个账号每小时 5 次，每个来源 IP 每小时合计 100 次，同一出口的老用户可以集中升级。显式写了 `reject_login_without_password = false` 时，仍按每个来源 IP 每小时 5 次。
- 设密码后该账号其他设备的旧登录全部失效，要用新密码重新登录。
- 还在登录状态、但停在换机询问页或身份已在别处重置：换来的会话是待授权的，可以在重置身份时先设第一个密码，再重置；或用旧手机迁移。
- 已退出登录，或 refresh token 也过期：要重新登录，而登录返回 `2701`，没有自助办法，只能由管理员在后台重置密码，得到一次性密码（`admin-console.md`）。

**回滚**：
- 应急让 1.9.0 能用：只把 `require_device_id` 显式写成 `false`，`[upgrade]` 的 `force` 改成 `false`，重启，不用换二进制。**`reject_identity_overwrite` 保持 `true`**：放开它，旧版重装后会直接换掉账号的公钥。1.9.0 仍**读不了新版发出的 v3 消息，也接不了新版打来的电话**。要维持一段时间的话再跑 `mark_legacy_seen -write`，否则旧版重连之前的好友请求、删除通知不入队。
- 后台保存过升级设置的话，`[upgrade]` 段已经不起作用，改 `force` 要在后台改；进不了后台时删掉 `admin_upgrade_settings` 里 id=1 那一行并重启，才会重新读配置文件。
- 换回旧后端二进制，顺序不能换：
  1. 停掉新程序。它还在运行时会继续写入同类型的多台设备，唯一键会加不上，或加上后让新程序报错。
  2. 执行过 021_3 的，备份 `devices` 表，再跑 `backend/database/rollback/021_devices_type_unique.sql`（会删设备行）。没执行过的跳过这一步。
  3. 换上并启动旧程序，健康检查通过。

  之后要恢复新版：换上新程序、健康检查通过后，**重跑一次 `021_3`**，否则同类型的第二台设备登录不了；其他迁移不用重跑。换新程序之前还要按 `024` 脚本开头的说明，清掉旧程序期间留下的来电推送凭据。
- 020 到 025 只加列、表和索引，换回旧程序时除上面第 2 步外数据库不用退。022_0 删掉的重复行在 `group_encrypted_keys_dedup_backup`，不用恢复。新版客户端连旧后端不受支持。另外旧程序不认下面两样：
  - **封禁失效**，被封禁的账号能重新登录。
  - **一次性密码变成长期有效的普通密码**，也不再要求先修改。换回之前先查 `SELECT id, username FROM users WHERE must_change_password = 1;`，通知他们马上改。
- 客户端不能退回 1.9.0（读不了已经发出的 v3 消息和 v3 群密钥）。要退只能发一个构建号更高、把两个常量改回 `false` 的新包；它仍能读 v3，也能收明文来电。

## 9. 验收

总方案第 5 节里批二的各项，都在本机后端加 iOS 模拟器上做。真机推送只能用 TestFlight 包验（模拟器拿不到推送 token，Xcode 直接安装的包也不行）。

### 9.1 环境

- `docker start battalk-test-mariadb battalk-test-redis`，在 `backend/` 下编译并运行，端口 8080，记下进程号；结束时按进程号停，不用 `pkill -f`。测完 `docker stop`。
- 在测试库执行 021 到 023。
- 三台模拟器 S1、S2、S3，`flutter run -d <设备>` 装调试版，指向本机后端。
- 账号甲登录 S1 和 S2，账号乙登录 S3。8 台同时在线那一项另用脚本。
- 脚本的取法：不带设备号注册，再调 `/auth/device-session` 换成指定设备号的 token；账号上传公钥之后换来的是待授权的，用脚本生成的私钥走一次挑战转正。只在 `require_device_id` 关闭时可用，验收期间保持关闭。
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
| 8：新设备不生成新钥 | 甲在 S1 已登录。S2 登录甲，记下此时 `/keys/status` 的指纹；停在询问页；走 9.2 完成授权，在 S2 上输入 S1 显示的短码；再查指纹，前后相同。S2 能读 S1 上的历史群消息。另做一次故意输错短码：会话作废，S2 没有写入任何密钥 |
| 16：替换临时公钥或伪造密文 | 纯函数测试覆盖。实测：授权途中在 Redis 里改掉密文的一个字符，S2 解密失败、没有写入任何密钥 |
| 1：互不顶替 | S1、S2 同时在线 30 分钟，后端日志没有替换连接的记录 |
| 2：两端都有 | S1 发一条，S2 立刻再发一条，两端都有这两条。私聊和群聊各一次 |
| 3：离线补齐 | 关掉 S2 的应用，S1 与乙互发共 120 条；打开 S2，数量一致、没有重复 |
| 4：删除和已读 | 关掉 S2；S1 删一条、清空一个对话、把另一个对话读完；乙在 S3 删一条发给甲的消息。打开 S2，状态一致 |
| 13：缓存有缺口 | 在旧版本构建上造出缺口（发一批消息后删掉缓存中间几条），升级后缺的补齐 |
| 11：群密钥 | S1 建群后 S2 能读能发；S2 建群后 S1 能读能发。用乙的 token 调分发接口写甲（群主）的包裹，被拒 |
| 22：只对一台替换公钥 | 在测试库把乙的身份公钥临时换成另一把，S2 清掉对乙的本机记录后重新记录，再换回。S1、S2 同步后出现冲突提示并停止发送 |
| 5、14：来电 | 用脚本以 `call=0` 连上甲的账号充当电脑。S1、S2 都在后台，乙呼叫甲；随后脚本断开重连；再打开 S1，仍能接到 |
| 24：同时响铃 | S1、S2 都在前台，乙呼叫甲，两台都响；S1 接听，S2 停止响铃且没有未接记录。再测一次都不接：30 秒后两台都停、各有一条未接 |
| 24：8 台在线 | 脚本用 8 个设备号各自保持 WebSocket 连接；乙发消息，8 个连接都收到通知，没有连接被服务器关闭 |
| 23：推送和移除 | 模拟器上只验：两台各有一行设备记录；在 S1 的设备列表里移除 S2，S2 立即回到登录页，它那一行的推送 token 被清空，S1 不受影响。两台 iPhone 都收到推送，用 TestFlight 包在真机上验 |
| 10：旧版手机配新后端 | S3 装批二之前的构建登录乙，与甲互发、未读数、通话都正常 |

每项留实测记录。关键项（2、3、8、11、16、22）要确认改回旧逻辑后会失败。
