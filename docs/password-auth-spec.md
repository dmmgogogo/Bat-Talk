# 登录密码 · 设计规范（spec）

> 状态：待实施
> 日期：2026-07-26
> 关联：[key-migration-spec.md](key-migration-spec.md)（密钥迁移，独立功能，本方案不依赖它）

标注约定：`[代码引用]` = 已读过源码确认；`[决策]` = 产品决策，不要当 bug 重开；`[推测]` = 未验证的假设。

> **2026-12-23 变更（与下文不一致的以这里为准）**
>
> 1. **去掉口算题**（用户决定）。登录只要手机号和密码，注册只要手机号、用户名、密码，`answer`、`math_token` 带了也忽略。`/auth/math-challenge` 只为 1.9.0 及更早的客户端保留，旧版全部升级后连同 `utils/math_challenge.go` 删除。§5.3 和各处「口算」步骤作废。
> 2. **防批量只靠限流**：依次判断，前一级拒绝的不计入后一级：
>    - 来源 IP：登录每分钟 60 次；注册每小时 30 次（一次注册提交能探测一个手机号是否已注册，所以取得低；代价是多人共用一个出口集中注册时，超过 30 次的要等下一小时）。
>    - 同一 IP 对同一手机号：每分钟 10 次、每小时 40 次。没有小时上限的话，一个 IP 20 分钟就能占满下面的每小时 200 次，让号码主人登录不了。
>    - 同一手机号所有来源合计：每分钟 30 次、每小时 200 次。至少要 3 个 IP 才能占满一分钟、5 个 IP 占满一小时；掌握更多 IP 的人仍能锁住一个号码，这是防撞库的代价。
>    - 重置身份、`/auth/password` 校验旧密码与登录共用这几组桶。
>    - 没有密码的账号，首次设密码：每个账号每小时 5 次，同一 IP 每小时合计 100 次。显式关掉 `reject_login_without_password` 时，改为同一 IP 每小时最多放行登录 5 次、首次设密码 5 次。
>
>    计数在进程内存里，重启清零，多个实例各算各的。
> 3. **限流用的 IP** 不取 `X-Forwarded-For` 第一段（客户端可以伪造）。只有同机 nginx 转来的请求才看请求头，取最后一段。上线前要在服务器上确认 nginx 对后端设了 `proxy_set_header X-Real-IP $remote_addr` 和 `proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for`：都没设时，伪造请求头仍能绕过；前面若还有 CDN，要先配 `real_ip`，否则很多用户会算成同一个 IP。**nginx 与后端不在同一台机器时，后端只认连接地址，所有人共用一个桶**，每分钟合计只能登录 60 次、每小时合计只能注册 30 次；要改成分机部署，得先让 `rateLimitIP` 信任那台 nginx 的地址。
> 4. **登录必须填密码；没有密码的老账号一律先设密码再进首页**，登录后和已登录启动时都查。服务器查不到（断网、3 秒没回）就放行，WebSocket 连上后再查一次，没有密码就拦到设密码页；正在通话时等通话结束再拦。先过身份钥闸门、再设密码：设密码会让账号的其他设备全部下线，放在前面会把正要用来扫码授权的旧手机踢下线。
>
> **2026-12-23 起两个开关默认都是 `true`，与新版一次切换**，不再等无密码账号清零；下面第 1、3、4 步和 §7.4 是原来的过渡方案，步骤改看 `multi-device-implementation.md` 8.4。无密码账号的影响：还在登录状态的，装上新版后必须先设密码；已退出登录的登录返回 `2701`，只能走 §8 路径 B。上线前先用 §7.4 的 SQL 数一遍。
>
> **部署顺序**：
>
> 0. 部署检查（nginx）：
>    - `/api` 段设了 `X-Real-IP` 和 `X-Forwarded-For`（2026-12-23 核对线上已设，nginx 与后端同机）。
>    - WebSocket 那段只设了 `Upgrade` 和 `Connection`，目前不用补：握手和连接后的限流都不看来源 IP（消息、通话按用户限流），只是「新连接」日志里的 IP 会是 `127.0.0.1`。以后握手要按 IP 限流时，必须先补这两个头，否则所有人共用一个桶。
>    - `client_max_body_size` 线上目前是 `20M`，加密附件至少要 `52M`，部署前改掉，否则大附件会被 nginx 以 413 拒绝。
> 1. 先部署后端，两个开关保持 `false`。新客户端不带 `math_token`，先上客户端的话登录会被旧后端以 `2101` 拒绝。
> 2. 用新旧两版客户端各登录一次，再发布新客户端。
> 3. 不带密码的注册归零后，把 `reject_register_without_password` 改为 `true`。影响：还能注册无密码账号的旧客户端会收到 `2704`。
> 4. 无密码账号数为 0（§7.4 的 SQL）之后，才把 `reject_login_without_password` 改为 `true`。影响：打开时仍无密码、又已退出登录的老账号会收到 `2701`，登录不了，只能由管理员按 §8 路径 B 写入临时密码；还在登录态的可以继续在 App 里设。
>
> **已知风险**：打开第 4 步的开关之前，知道手机号的人可以登录无密码账号，并抢先设上自己的密码（待授权会话也可以），原主人全部下线。§7.4 已接受这一风险；去掉口算题后，批量尝试更容易，现在靠每个 IP 每小时 5 次的上限拖慢，不能防住针对某一个号码的夺号。
>
> **暂不做：禁止待授权会话设第一个密码**。`require_device_id` 没打开时没有效果：登录时不传 `device_id` 拿到的就是正式会话，照样能设。以后要做，下面四条同时成立才拒绝，否则重装或换机的老用户会无路可走（重置身份和扫码授权都要先有密码）：
>
> 1. `require_device_id` 已打开；
> 2. 当前会话是待授权；
> 3. 账号没有密码，且服务器上有身份公钥；
> 4. 账号另有一台近期活跃的正式设备，原主人能在那台上设密码：不是调用方自己、`is_active=1`，且是旧版行（`install_id IS NULL`）或 `identity_fp` 等于服务器当前公钥指纹，且 `COALESCE(last_seen_at, updated_at)` 在 30 天内。时间限制不能省：`is_active` 只在登出或被移除时才关，丢掉的手机会一直算在用，会把原主人锁死。
>
> 第 3 条的「没有密码」要在写库的行锁里再核对一次。
>
> 光打开开关还不够，`/auth/device-session` 会把旧会话洗白：开关打开前不带 `device_id` 登录攒下的 token，打开后仍能调它换成带设备号的**正式** token（这个接口必须对旧 token 放行，否则老用户无法升级），再去设第一个密码，上面四条都拦不到。所以顺序是：
>
> 1. 发布会传 `device_id` 的客户端，抬高最低版本，打开 `require_device_id`；
> 2. 等正常用户的旧 token 换完，再处理剩下的：让没有密码的账号不能再用旧 token 换正式会话（或作废这些账号的旧 token）。旧 refresh token 有效期 180 天，不处理就要等这么久；
> 3. 最后才加「待授权会话不得设第一个密码」。
>
> 全部账号都有密码并打开 `reject_login_without_password` 之后，这个问题不再存在，优先走那条路。

---

## 0. 设计立场

**这不是加功能，是补漏洞。** 当前登录只校验"手机号存在"，不校验任何凭据 `[代码引用: controllers/api/auth_controller.go:330]`——知道谁的手机号就能登录谁的账号。

**密码只做账号层认证，不参与 E2EE 密钥派生。** `[决策]` 理由：一旦密码参与密钥派生，改密码就会导致历史消息解不开，且会与已定的"keypair 整体搬走"的迁移方案冲突。

**忘记密码不提供自助找回。** `[决策]` 当前无可用短信通道（验证码硬编码 `111111` `[代码引用: auth_controller.go:121]`，且前端从未调用 `send-sms`）。忘记密码走管理员人工重置。与项目既有的"丢机 = 永久失访"立场一致。

---

## 1. 目标 / 非目标

### 目标

1. 注册必须设置密码；登录必须验证密码。
2. 老用户（无密码）平滑迁移，不被锁在门外。
3. 已登录状态可改密码，**必须验旧密码**。
4. 忘记密码 → 管理员重置。

### 非目标（明确不做，防范围蔓延）

| 不做 | 原因 |
|---|---|
| 短信/邮箱验证码找回 | 无可用短信通道 |
| ECDH 私钥持有证明 | "改密码验旧密码"已经堵住 token 泄露改密码的路径，不需要 |
| 公钥变更告警（安全码提示） | 独立问题，独立一期，见 §11 |
| 密码参与 E2EE 密钥派生 | 见 §0 |
| **删除账号加密码校验** | `[决策]` 保持现状（只验 `confirmation = DELETE`），不在本期动 |
| **管理员重置密码 CLI 工具** | `[决策]` 不做工具，直接改数据库，见 §8 |
| 多设备独立密码 / 生物识别 / 二次验证 | 超出当前需求 |
| 密码过期策略、历史密码禁用 | 过度设计 |

---

## 2. 现状锚点（只列本设计要改动/依赖的点）

| 事实 | 位置 |
|---|---|
| 登录只查用户存在性，无凭据校验 | `controllers/api/auth_controller.go:330` |
| 注册要求 手机号 + 用户名(≥6) + 口算答案 | `auth_controller.go:203-290` |
| `users` 表**没有** `password_hash` 字段 | `models/auth/user.go:22-39` |
| 口算题只防机器人，不验身份 | `utils/math_challenge.go` |
| access token 30 天 / refresh token 180 天 | `utils/jwt_util.go:43-45` |
| 鉴权中间件 + 登出黑名单 | `controllers/api/base.go:27-88` |
| **`refresh-token` 在免登录白名单**，绕过 `Prepare()` | `conf/error_code.go:63` |
| 限流：按手机号 10 次/分钟（内存实现） | `controllers/api/ratelimit.go:14,34` |
| 错误码 2300 段已被密钥占用，2700 段空闲 | `conf/error_code.go:36-54` |
| `golang.org/x/crypto` 已在依赖（indirect） | `go.mod:34` |
| token 明文存 Hive，`logout` 时 `box.clear()` | `frontend/lib/services/auth_service.dart:233` |
| `DeleteAccount` 只要求填 `DELETE` 即可删号 | `auth_controller.go:767` |

---

## 3. 数据模型

迁移脚本 `backend/database/migrations/018_add_password_to_users.sql`：

```sql
ALTER TABLE users
  ADD COLUMN password_hash    VARCHAR(255) NULL DEFAULT NULL COMMENT 'bcrypt hash；NULL=未设置密码（老用户）',
  ADD COLUMN password_set_at  DATETIME     NULL DEFAULT NULL COMMENT '密码最后设置时间',
  ADD COLUMN token_version    INT          NOT NULL DEFAULT 0 COMMENT '改密码后自增，用于作废旧 token';
```

`models/auth/user.go` 的 `User` 结构体对应新增：

```go
PasswordHash   string     `orm:"column(password_hash);size(255);null" json:"-"`   // 必须 json:"-"
PasswordSetAt  *time.Time `orm:"column(password_set_at);null;type(datetime)" json:"-"`
TokenVersion   int        `orm:"column(token_version);default(0)" json:"-"`
```

**`password_hash IS NULL` 就是"老用户未迁移"的状态标记**，不需要额外的迁移状态字段。

---

## 4. 端点设计

### 4.1 注册 `POST /api/v1/auth/verify-sms`（沿用现有路径）

`dto.VerifySMSReq` 新增 `password` 必填。校验顺序：口算答案 → 用户名 → **密码强度** → 手机号/用户名唯一性 → 创建用户。

老版本客户端不传 `password` → 返回 `2704 PASSWORD_REQUIRED`，提示升级。**这是期望行为**：不能再产生新的无密码账号。

### 4.2 登录 `POST /api/v1/auth/login`

`dto.LoginReq` 新增 `password`。分支：

```
1. 限流（沿用 allowAuthByPhone）
2. 校验口算 math_token + answer（**保留，见 §5.3**），失败 → 2101
3. 查用户
   ├─ 不存在        → 2702「手机号或密码错误」（统一模糊化，不再提示"请先注册"）
   ├─ password_hash 为空（老用户）
   │    ├─ 开关 reject_login_without_password = false → 放行（过渡期），
   │    │    并且【忽略请求里带的 password】——账号没有 hash，无从比对
   │    └─ 开关 = true → 2701「请在原设备上打开 App 设置登录密码」
   └─ password_hash 有值 → bcrypt 比对
        ├─ 请求未带 password → 2704 PASSWORD_REQUIRED（客户端过旧）
        ├─ 不匹配            → 2702「手机号或密码错误」
        └─ 匹配              → 签发 token（claims 带 tv）
```

`LoginResp` / `VerifySMSResp` 增加 `has_password bool`，省掉登录后为判断"要不要弹设置密码页"而多拉一次 profile 的往返。

**过渡期的体验说明**：新版客户端登录页密码框为必填，老用户不知道自己没密码，会随便输一个 → 后端忽略并放行 → 客户端读到 `has_password = false` → 弹强制设置密码页。略绕但可接受，且过渡期结束（开关打开）后不再出现。

### 4.3 设置/修改密码 `POST /api/v1/auth/password`（新增，需登录）

**不加入** `NonLoginPathsBackend`，走 `Prepare()` 鉴权。

请求：`{ "old_password": "", "new_password": "..." }`

```
1. 从 token 取 userID
2. 查用户当前 password_hash
   ├─ 为空（老用户首次设置）→ 忽略 old_password，直接设置
   └─ 非空（修改密码）      → old_password 必填且必须匹配，否则 2702
3. 校验 new_password 强度
4. 写入 password_hash + password_set_at，token_version++（同一条 UPDATE 里用 SQL 自增）
5. 失效 token_version 的 Redis 缓存
6. 签发新 token + refresh_token 返回（关键，见下）
```

**⚠️ `token_version++` 会连当前设备的 token 一起作废**，所以响应必须返回新的 `token` / `refresh_token`，客户端立即替换。否则用户设完密码就被踢下线。

`[决策]` **不做 WS 主动推送"密码已修改"事件**——其它设备下次请求自然会收到 `2201`，客户端据此提示重新登录即可。为此改 WebSocket hub 不划算。

响应：`{ "token": "...", "refresh_token": "...", "expires_in": 2592000 }`

### 4.4 `GET /api/v1/auth/profile`

`dto.UserProfileResp` 新增 `has_password bool`。客户端据此决定是否弹强制设置密码页。

### 4.5 `DELETE /api/v1/auth/account`

`[决策]` **本期不改。** 保持只验 `confirmation = "DELETE"` 的现状 `[代码引用: auth_controller.go:767]`。

（记录一下取舍：登录加了密码之后，能删号的人本来就已经是通过密码登录的合法用户，风险比改动前小得多。）

---

## 5. 密码规则与哈希

### 5.1 哈希

新建 `backend/utils/password.go`，封装 bcrypt：

- **cost = `bcrypt.DefaultCost`（10）** `[决策]` 约 60ms/次。cost 12 约 250ms，在小 VPS 上登录明显变慢，收益不值。
- `go.mod` 把 `golang.org/x/crypto` 从 indirect 提为直接依赖。

### 5.2 强度校验

| 规则 | 原因 |
|---|---|
| 长度 8–64 字符 | 下限防爆破 |
| **UTF-8 字节数 ≤ 72** | bcrypt 对超过 72 字节的输入**直接返回错误**（`x/crypto@v0.24.0` `bcrypt.go:95` 的 `ErrPasswordTooLong`，并非早期版本的静默截断）。提前拦是为了把库的英文 error 换成友好的中文提示。中文 3 字节/字，24 个汉字就到上限 |
| 不能是纯数字 | 弱密码 |
| 不能包含手机号（去掉区号后的数字串） | 弱密码 |

前后端各校验一遍，后端为准。

**⚠️ 实施陷阱**：`BaseController.ParseJson()` 只做 `json.Unmarshal`，**不执行 `valid` 标签校验** `[代码引用: base.go:131-137]`。dto 里现有的 `valid:"Required"` 标签全是装饰性的、不生效——所有校验必须在 controller 里手写。不要以为给 `password` 加个 `valid:"Required"` 就有必填校验了。

### 5.3 口算题：保留（已作废，见文首 2026-12-23 变更）

`[决策]` **登录和注册都继续要求口算题**，流程与现状完全一致，只是在原有校验之后多一道密码校验。

好处：口算题挡住了自动化脚本，密码爆破必须先解一道口算题，配合"10 次/分钟/手机号"限流 `[代码引用: ratelimit.go:14]` 和 bcrypt 慢哈希，三层叠加后在线爆破实际不可行。

**不额外做失败锁定机制** `[决策]`，复用现有限流即可，零新增代码。

**前端登录/注册流程保持现状不变**（先取题 → 再提交），只在提交那一步多带一个 `password` 字段。这也意味着前端改动比原计划更小。

---

## 6. token 作废机制（token_version）

### 6.1 签发

`utils/jwt_util.go` 的 Claims 新增 `tv int` 字段，`GenerateToken` / `GenerateRefreshToken` 签名加 `tokenVersion` 参数。

### 6.2 校验

`controllers/api/base.go` 的 `Prepare()`，插在黑名单检查之后 `[代码引用: base.go:79-83]`：

```
claims.TV != users.token_version → 2201 TOKEN_INVALID
```

**老用户零影响**：老 token 没有 `tv` 字段 → 反序列化为 0 → 与新列默认值 0 相等 → 全部照常有效。与上次做登出黑名单时相同的兼容思路。

**性能**：每请求多一次 users 查询。用 Redis 缓存 `user:tv:{userID}`（Redis 已接入，参考 `utils/token_blacklist.go` 的用法），改密码时删除该 key。

### 6.3 ⚠️ refresh-token 端点必须单独处理

`/api/v1/auth/refresh-token` 在 `NonLoginPathsBackend` 里 `[代码引用: conf/error_code.go:63]`，`Prepare()` 直接 return，**不会走 6.2 的校验**。必须在 `RefreshToken()` 方法内部（`auth_controller.go:380` 之后）补一次 `tv` 比对，否则改密码后旧 refresh token 仍能换出新 access token，踢下线形同虚设。

---

## 7. 老用户迁移

### 7.1 方案 `[决策]`

**凭现有有效 token 在 App 内设置密码。** token 本身就是"曾在这台设备成功登录过"的证明；老用户手机里的 token 还有 30/180 天有效期。

不采用"老方式登录一次后设密码"：那样攻击者知道手机号就能抢先设置密码，把风险从"临时冒充"升级成"永久夺号"。

### 7.2 覆盖不到的人（已接受）

已卸载 App / token 已过期 / 已换机的老用户，无法自助设置密码 → 走管理员重置（§8）。

### 7.3 上线顺序（搞错会把老用户锁在门外，或制造安全错觉）

**后端必须先于客户端上线。** 反过来的话，新版 App 注册/改密时传的 `password` 会被还没升级的老后端当成未知字段静默忽略 —— 用户在界面上设了密码、以为账号受保护，实际库里 `password_hash` 仍是空。这是最坏的一种失败：不报错、不可见，且用户会基于错误的安全假设行事。

但后端一上线，还没升级的老客户端就会撞上两个入口的强制密码校验，所以两个入口各配一个过渡期开关（`conf/app.conf`，**默认都是 `false`**）：

| 配置项 | 管的入口 | `false`（过渡期） | `true`（目标状态） |
|---|---|---|---|
| `reject_register_without_password` | 注册 `verify-sms` | 允许老客户端创建无密码账号 | 不带 `password` → `2704` |
| `reject_login_without_password` | 登录 `login` | 放行无密码老账号 | 无密码账号 → `2701` |

注册端也必须有开关：老客户端注册不带 `password`，若直接返回 `2704`，**注册通道整个中断**，而 iOS 审核 + 用户升级的窗口可能好几天。

上线顺序：

0. **步骤 0（必须最先做，早于发布新二进制）**：执行数据库迁移

   ```bash
   mysql -u<user> -p <dbname> < backend/database/migrations/018_add_password_to_users.sql
   ```

   然后 `DESC users;` **逐列确认** `password_hash` / `password_set_at` / `token_version` 三列都已存在，确认之后才可以发布新二进制。

   ⚠️ **顺序反了（先发二进制、后跑迁移）的后果**：Beego ORM 会把结构体上**全部已注册的列**展开进每一条 SQL（`Read` / `QueryTable().One()` / `Insert` 都是这样），新增的三列在库里不存在时，`GetUserByPhoneNumber`（登录）、`CreateUser`（注册）、`GetUserByID`（profile / 好友列表 / 群成员）会**全部报 `Error 1054: Unknown column`**。而鉴权中间件反而还能过（`ValidateTokenFully` 里查 `token_version` 失败是"保守放行"），所以症状是"**登录不上、已登录的人一片 500**"，而不是干脆利落的启动失败 —— 表现分散、更难定位。迁移脚本可重复执行（`ADD COLUMN IF NOT EXISTS`），先跑迁移没有任何副作用。
1. **再发后端**，两个开关都保持 `false`（老客户端注册/登录照常，新客户端的密码开始真正落库）
2. 再发客户端新版（注册页带密码框、登录后对 `has_password = false` 弹强制设置密码页）
3. 不带密码的注册归零后，把 `reject_register_without_password` 改为 `true`
4. 无密码账号数为 0 之后，才把 `reject_login_without_password` 改为 `true` —— 理由见下

### 7.4 强制策略：按账号，不按全局开关 `[决策]`

**强制密码的粒度是账号级的，不是开关级的。** 登录端的判断是：

```
password_hash 非空 → 必须验密码（与开关无关，开关只管 password_hash 为空的分支）
password_hash 为空 → 由 reject_login_without_password 决定放行还是拒绝
```

所以一旦用户升级到新版 App 并设置了密码，后端**立刻**对该账号强制验密码，开关是 `true` 还是 `false` 都一样。收敛是自然发生的，不需要某个时刻全局切换：

| 用户状态 | 后端行为 |
|---|---|
| 用老版 App、没设过密码 | 无密码登录，照常使用，完全不受影响 |
| 升级新版 App、设了密码 | 强制验密码，攻击者夺不走 |

**因此无密码账号数降到 0 之前，`reject_login_without_password` 一直保持 `false`**（与文首部署顺序第 4 步一致）。提前翻成 `true` 的唯一作用，是强制"剩余那些还没设密码的人"必须设密码才能登录——但这些人之所以没设，恰恰是因为还没升级 App，而旧版 App 里根本没有设置密码的入口。翻了等于把他们锁死，只能管理员改库恢复。

翻转的硬性前置条件是存量无密码账号已清零：

```sql
SELECT COUNT(*) FROM users
WHERE deleted_at IS NULL AND (password_hash IS NULL OR password_hash = '');
```

必须为 0。SQL 要同时判 `IS NULL` 和 `= ''`：Beego ORM 对 string 零值写入的是空字符串而非 NULL，两种值都可能存在。

**过渡期夺号风险的处置** `[决策]`：开关为 `false` 期间，攻击者知道手机号即可登录一个尚未设密码的账号，并因该账号 `password_hash` 为空而无需旧密码直接设上自己的密码、作废受害者所有 token，造成永久夺号。**接受这一风险**，理由：

1. 它不比改动前的现状更差 —— 现状下任何人知道手机号就能登入、冒充发消息，且能直接删号（删除账号只需填 `DELETE`），不可逆损害本来就已经可能
2. 用户一旦升级并设置密码，该账号立即免疫，风险随升级率单调收敛
3. 替代方案（要求 token 签发时间早于后端发布时间戳）无法区分"攻击者刚登录的新 token"与"老用户登出后重新登录的新 token"，会误伤真实用户

### 7.5 已知的边界情况

已设密码的用户若在另一台设备上用**旧版** App 登录，会失败并收到 `2702`「手机号或密码错误」—— 旧版客户端不发送 `password` 字段，而该账号已有 hash，后端按"密码错误"处理（统一成 `2702` 是为了防手机号枚举，见 §10）。用户看到的提示不能准确指向真实原因（需要升级 App）。App Store 只提供最新版，该场景仅出现在多设备且某台长期未更新的情况，可接受。

顺序反了的话：迁移后跑 → 登录/注册/profile 全线 `Unknown column` 500（见步骤 0）；客户端先上 → 密码被静默忽略（安全错觉）；开关先开 → 老用户既注册不了也登不进去，而旧版 App 里根本没有设置密码入口。

⚠️ 两个开关都必须写在 `app.conf` 的 default 段（任何 `[section]` 之前）。代码用 `web.AppConfig.DefaultBool` 读取，移进 section 会读不到且不报错，静默恒为 `false` —— 表现为"改成 true 重启了却没生效"。

⚠️ 过渡期放行的无密码注册走 `auth.CreateLegacyUserWithoutPassword`（`CreateUser` 仍然拒绝空 hash，防止无密码账号入口被误用）。开关打开后该函数应无调用方，可连同开关一起删除。

监控 SQL：

```sql
SELECT COUNT(*) AS total,
       SUM(password_hash IS NOT NULL) AS with_password
FROM users WHERE deleted_at IS NULL;
```

---

## 8. 管理员重置密码

`[决策]` **不提供任何对外的重置端点，也不做 CLI 工具**——运维直接改数据库。没有端点就没有攻击面。

按用户当前状态分两条路径：

### 路径 A：用户 App 还在登录态（优先用这条）

这是最常见的情况——忘记密码并不会让人掉登录态。把密码清空，用户就回到"未设密码"状态，可以在 App 内按老用户流程自助重设（凭 token，不需要旧密码）：

```sql
UPDATE users
SET password_hash = NULL,
    password_set_at = NULL,
    updated_at = NOW()
WHERE phone_number = '+8613800138000';
```

**不要**在这条路径下自增 `token_version`——那会把用户踢下线，反而失去自助重设的凭据。

### 路径 B：用户已登不进去（换机 / 卸载 / token 过期）

必须写入一个真实的 bcrypt hash。**SQL 本身生成不了 bcrypt**，用下面这段临时 Go 代码（放 `/tmp`，不进代码库）：

```go
// /tmp/genhash.go —— go run /tmp/genhash.go '临时密码'
package main

import (
	"fmt"
	"os"

	"golang.org/x/crypto/bcrypt"
)

func main() {
	h, err := bcrypt.GenerateFromPassword([]byte(os.Args[1]), bcrypt.DefaultCost)
	if err != nil {
		panic(err)
	}
	fmt.Println(string(h))
}
```

拿到输出后：

```sql
UPDATE users
SET password_hash = '$2a$10$......',
    password_set_at = NOW(),
    token_version = token_version + 1,
    updated_at = NOW()
WHERE phone_number = '+8613800138000';
```

这里**要**自增 `token_version`，作废该账号所有旧 token。把临时密码线下告知用户，用户登录后自行修改。

### 注意事项

- 必须用 `bcrypt.DefaultCost`，与后端一致（§5.1）
- `htpasswd` 之类工具生成的 `$2y$` 前缀 hash 能否被 Go 的 bcrypt 校验通过属于 `[推测]`，**没验证过，不要用**，就用上面这段代码
- 改完顺手确认影响行数为 1，避免手机号写错误伤他人
- 生产库操作前先备份

管理员把临时密码线下告知用户，用户登录后自行修改。

工具需读取与主程序相同的 `conf/app.conf` 数据库配置，复用 `services.InitMySQL()`。

---

## 9. 客户端改动（Flutter）

| 文件 | 改动 |
|---|---|
| `ui/screens/auth/login_screen.dart` | **只加密码输入框**（注册时加"确认密码"）。取口算题的流程完全不动 |
| `services/auth_service.dart` | `login()` / `verifySMS()` 加 `password` 参数；新增 `setPassword()`；设置密码成功后替换本地 token |
| `ui/screens/auth/set_password_screen.dart` **新增** | 强制设置密码页，不可跳过（只能登出）。明确文案："密码无法找回，忘记后需联系管理员" |
| 启动路由（`main.dart` / `auth_provider.dart`） | 已登录时拉 profile，`has_password == false` → 强制跳转设置密码页 |
| `ui/screens/profile/profile_screen.dart` | 加"修改密码"入口（旧密码 + 新密码 + 确认） |
| `models/user_profile.dart` | 加 `hasPassword` 字段 |
| `ui/i18n/app_text.dart` | 新增文案，**三语**（zh / en / ja） |

前端密码强度校验与 §5.2 保持一致（含 72 字节限制）。

---

## 10. 边界与错误清单

| 场景 | 期望行为 |
|---|---|
| 老版本客户端调登录（不带 password），账号已设密码 | `2704`，提示升级 App |
| 老版本客户端注册（不带 password） | `2704`，提示升级 App |
| 老用户 token 有效，进入 App | 强制设置密码页，设置后拿到新 token 继续用 |
| 老用户 token 已过期 / 已卸载 | 登录被 `2701` 拒（开关开启后），走管理员重置 |
| 改密码时旧密码错误 | `2702`，不改动任何数据 |
| 设置密码成功但客户端没保存新 token | 下次请求 `2201` → 客户端应引导重新登录（而非静默失败） |
| 改密码后其它设备发请求 | `2201`，客户端弹"密码已修改，请重新登录" |
| 改密码后旧 refresh token 换 token | 必须失败（见 §6.3） |
| 密码含 emoji / 中文 | 允许，但按 UTF-8 字节数计入 72 上限 |
| 密码前后有空格 | **不 trim**，原样处理（trim 会让用户下次输入不一致）；前端在输入框提示 |
| 并发改密码 | 事务内 `token_version = token_version + 1`，用 SQL 自增而非读改写 |
| 用户不存在 vs 密码错误 | 统一 `2702`，文案一致，避免枚举手机号 |

**安全红线**：密码相关端点**禁止**打印请求体。现有代码里有 `logs.Info("req=%s", jsonx.String(req))` 的写法 `[代码引用: auth_controller.go:583]`，密码路径上绝不能出现。

---

## 11. 后续独立一期（不在本 spec 范围）

**公钥变更告警。** 本 spec 只堵"怎么拿到 token"这一层。另有一层独立漏洞：拿到 token 后可以无声覆盖 identity 公钥——新设备本地无密钥 → 生成新 keypair `[代码引用: signal_protocol_service.dart:745]` → 上传 `[代码引用: signal_protocol_service.dart:93]` → `device_id` 全局固定为 `AppConfig.defaultDeviceId`，后端按 `(user_id, device_id)` 命中已有记录 → 归档旧的 → **直接 UPDATE 覆盖** `[代码引用: key_controller.go:79-95]`。结果是好友之后的新消息被加密给攻击者，而真身反而解不开。

密码不解决这一层（token 仍可能因明文存 Hive、设备备份泄露等途径外泄）。补法：

1. `GET /keys/status` 响应增加 `identity_key_fingerprint`
2. 客户端启动时自查：服务器指纹 ≠ 本地公钥指纹 → 强提示"你的账号在其它设备重置了加密身份"
3. 联系人指纹变更 → 会话内插入不可关闭的系统消息（`sessionsBox` 已有 `fp_` 槽位可复用）

信噪比极高：迁移方案是 keypair 整体搬走、公钥不变，所以正常换机不触发告警，任何告警都是真事件。

---

## 12. 测试计划

### 12.1 后端 curl（每个端点实际调用，不能只靠编译通过）

**前置**：登录/注册仍需口算题，每条 curl 前先调 `POST /api/v1/auth/math-challenge` 拿 `problem` + `math_token`，算出答案再提交。写个 shell 函数封装这一步，否则手工测很痛苦。

```bash
# 前置：本地起服务
cd backend && go run main.go

# 1. 注册（带密码）→ 期望 200 + token
# 2. 注册（不带密码）→ 期望 2704
# 3. 注册（密码 7 位）→ 期望 2703
# 4. 注册（密码 30 个中文 = 90 字节）→ 期望 2703
# 5. 登录（正确密码）→ 200
# 6. 登录（错误密码）→ 2702
# 7. 登录（不存在的手机号）→ 2702，且响应体与 6 完全一致
# 8. 改密码（旧密码正确）→ 200 + 新 token
# 9. 用步骤 8 之前的旧 token 请求 profile → 2201
# 10. 用步骤 8 之前的旧 refresh_token 换 token → 必须失败（§6.3）
# 11. 用步骤 8 返回的新 token 请求 profile → 200
# 12. 改密码（旧密码错误）→ 2702
# 13. 登录（口算答案正确，但不带 password 字段，模拟老客户端）→ 2704
#     ——不能因为口算过了就放行
# 14. 登录（密码正确，但口算答案错误）→ 2101
#     ——不能因为密码对了就跳过口算
```

### 12.2 老用户兼容（必测，最容易出事）

```sql
-- 造一个老用户：有 token、无密码
UPDATE users SET password_hash = NULL, token_version = 0 WHERE id = ?;
```

1. 用**改动前**签发的老 token（无 `tv` 字段）请求 profile → **必须 200**（零影响验证）
2. profile 返回 `has_password = false`
3. 开关 `false` 时，该账号按老方式登录 → 放行
4. 开关 `true` 时，该账号登录 → `2701`
5. 凭老 token 调 `/auth/password`（不传 old_password）→ 200 + 新 token
6. 设置后再用老 token → `2201`

### 12.3 前端（模拟器实机走流程，不能用 `flutter analyze` 替代）

1. 全新注册：填密码 → 进主页 → 杀进程重进 → 仍登录态
2. 登录：错密码 → 提示正确；对密码 → 进主页
3. 老用户模拟（手工把 DB 的 `password_hash` 置 NULL）：启动 App → 弹强制设置密码页 → 不可跳过 → 设置成功 → 继续正常用，且**不被踢下线**（验证新 token 已替换）
4. 修改密码：设置页改密码 → 另一台设备/模拟器被踢，提示"密码已修改"
5. 三语文案检查

### 12.4 管理员改库（§8 两条路径都要实测一遍）

1. **路径 A**：把某用户 `password_hash` 置 NULL → App 内应弹出强制设置密码页 → 设置成功 → 正常使用
2. **路径 B**：用 `/tmp/genhash.go` 生成 hash 写入 → 用该临时密码能登录成功
3. 路径 B 执行后，该用户改动前的 token 请求 profile → `2201`

---

## 13. 工作量（粗量级，单人有效开发时间）

| 子任务 | 量级 |
|---|---|
| 1. 后端·密码基础（迁移 + model + `utils/password.go` + 错误码 + i18n） | 0.5 天 |
| 2. 后端·端点（注册/登录/设置密码 + 上线开关） | 0.5 天 |
| 3. 后端·token_version（claims + `base.go` + refresh-token 补校验 + Redis 缓存） | 0.5 天 |
| 4. 前端·登录注册加密码框（口算流程不动） | 0.3 天 |
| 5. 前端·强制设置密码页 + 修改密码入口 + 三语文案 | 0.5 天 |
| 6. 联调验证（§12 全部） | 0.5 天 |
| **合计** | **约 2.8 天** |

拆解原因：改动跨前后端 10+ 文件，按项目规范（`.claude/CLAUDE.md` 规则 3）必须拆子任务逐步推进。子任务 1→2→3 有严格顺序依赖；4、5 依赖 2 的接口定型。

管理员重置不占工作量——直接改库，只需按 §8 记录操作步骤。
