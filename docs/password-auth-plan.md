# 登录密码 · 实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 给 App 加上注册/登录密码，堵住"知道手机号就能登录任意账号"的漏洞，并让老用户凭现有 token 平滑设置密码。

**Architecture:** 密码只做账号层认证，不参与 E2EE 密钥派生。`users.password_hash` 为 NULL 即表示"老用户未设密码"，是唯一的迁移状态标记。改密码通过自增 `users.token_version` 并在 JWT claims 里带 `tv` 来作废旧 token；老 token 没有 `tv` 字段会被解析为 0，与新列默认值 0 相等，因此对老用户零影响。

**Tech Stack:** Go + Beego v2 + Beego ORM + MySQL + Redis（后端），Flutter + Riverpod + Hive + Dio（前端），bcrypt（`golang.org/x/crypto/bcrypt`）。

设计依据：[password-auth-spec.md](password-auth-spec.md)。本计划中的 §N 引用均指该 spec。

## Global Constraints

- 密码规则：长度 8–64 字符，**且 UTF-8 字节数 ≤ 72**（bcrypt 会静默截断 72 字节以上输入），不能是纯数字，不能包含手机号。前后端各校验一遍，后端为准。
- bcrypt cost 固定用 `bcrypt.DefaultCost`（10）。
- `BaseController.ParseJson()` 只做 `json.Unmarshal`，**不执行 `valid` 标签校验**。所有参数校验必须在 controller 里手写。
- 密码相关端点**禁止**打印请求体（不得出现 `logs.Info("req=%s", jsonx.String(req))` 这类写法）。
- 口算题在登录和注册**都保留**，流程不变，只在原有校验之后多一道密码校验。
- 错误码用 2700 段（2300 段已被密钥占用）。
- 后端注释、日志、错误文案统一简体中文，与现有代码一致。
- 数据库 `SyncDB` 为 false，迁移脚本必须手工执行，不会自动建列。
- MySQL 占位符用 `?`，不用 `$1`。
- 本期**不做**：删号加密码校验、管理员重置 CLI、公钥变更告警、短信找回。

---

## Task 1: 后端·密码工具与数据模型

**Files:**
- Create: `backend/utils/password.go`
- Create: `backend/utils/password_test.go`
- Create: `backend/database/migrations/018_add_password_to_users.sql`
- Modify: `backend/models/auth/user.go`（`User` 结构体加 3 个字段）
- Modify: `backend/conf/error_code.go`（新增 2700 段）
- Modify: `backend/conf/locale_zh.ini`、`backend/conf/locale_en.ini`
- Modify: `backend/go.mod`（`golang.org/x/crypto` 提为直接依赖）

**Interfaces:**
- Produces:
  - `utils.ValidatePassword(password, phone string) error`
  - `utils.HashPassword(password string) (string, error)`
  - `utils.VerifyPassword(hash, password string) bool`
  - `conf.PASSWORD_NOT_SET/PASSWORD_INCORRECT/PASSWORD_WEAK/PASSWORD_REQUIRED`（`int64`，2701–2704）
  - `auth.User` 新增字段 `PasswordHash string`、`PasswordSetAt *time.Time`、`TokenVersion int`

- [ ] **Step 1: 写失败测试**

创建 `backend/utils/password_test.go`：

```go
package utils

import (
	"strings"
	"testing"
)

func TestValidatePassword(t *testing.T) {
	tests := []struct {
		name     string
		password string
		phone    string
		wantErr  bool
	}{
		{"正常密码", "abc12345", "", false},
		{"刚好 8 位", "a1234567", "", false},
		{"刚好 64 位", strings.Repeat("a", 59) + "12345", "", false},
		{"7 位太短", "a123456", "", true},
		{"65 位太长", strings.Repeat("a", 60) + "12345", "", true},
		{"纯数字", "12345678", "", true},
		{"包含手机号", "13800138000abc", "+8613800138000", true},
		{"中文密码 8 字 24 字节", "密码测试一二三四", "", false},
		{"中文密码 25 字 75 字节超 bcrypt 上限", "密码测试一二三四五六七八九十甲乙丙丁戊己庚辛壬癸子", "", true},
		{"空密码", "", "", true},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := ValidatePassword(tt.password, tt.phone)
			if (err != nil) != tt.wantErr {
				t.Errorf("ValidatePassword(%q, %q) error = %v, wantErr %v", tt.password, tt.phone, err, tt.wantErr)
			}
		})
	}
}

func TestHashAndVerifyPassword(t *testing.T) {
	const password = "abc12345"

	hash, err := HashPassword(password)
	if err != nil {
		t.Fatalf("HashPassword 失败: %v", err)
	}
	if hash == password {
		t.Fatal("hash 不能等于明文")
	}

	if !VerifyPassword(hash, password) {
		t.Error("正确密码应校验通过")
	}
	if VerifyPassword(hash, "wrongpass1") {
		t.Error("错误密码不应校验通过")
	}
	if VerifyPassword("", password) {
		t.Error("空 hash 不应校验通过")
	}
}

// 同一密码两次 hash 结果必须不同（bcrypt 自带随机 salt）
func TestHashPasswordUsesSalt(t *testing.T) {
	h1, _ := HashPassword("abc12345")
	h2, _ := HashPassword("abc12345")
	if h1 == h2 {
		t.Error("两次 hash 应因随机 salt 而不同")
	}
	if !VerifyPassword(h1, "abc12345") || !VerifyPassword(h2, "abc12345") {
		t.Error("两个 hash 都应能校验通过")
	}
}
```

- [ ] **Step 2: 运行测试确认失败**

```bash
cd backend && go test ./utils/ -run TestValidatePassword -v
```

预期：编译失败，`undefined: ValidatePassword`。

- [ ] **Step 3: 实现 password.go**

创建 `backend/utils/password.go`：

```go
package utils

import (
	"errors"
	"regexp"
	"strings"

	"golang.org/x/crypto/bcrypt"
)

const (
	// PasswordMinLen 密码最小长度（字符数）
	PasswordMinLen = 8
	// PasswordMaxLen 密码最大长度（字符数）
	PasswordMaxLen = 64
	// PasswordMaxBytes bcrypt 硬上限：超过 72 字节的部分会被静默截断，
	// 必须显式拒绝，否则中文密码会出现"后半截不生效"。
	PasswordMaxBytes = 72
)

var (
	ErrPasswordTooShort      = errors.New("密码长度不能少于 8 位")
	ErrPasswordTooLong       = errors.New("密码长度不能超过 64 位")
	ErrPasswordTooManyBytes  = errors.New("密码过长，请减少字符数（含中文时上限更低）")
	ErrPasswordAllDigits     = errors.New("密码不能是纯数字")
	ErrPasswordContainsPhone = errors.New("密码不能包含手机号")
)

var digitsOnlyPattern = regexp.MustCompile(`^\d+$`)

// ValidatePassword 校验密码强度。
// phone 传归一化后的手机号（形如 +8613800138000），为空则跳过手机号检查。
func ValidatePassword(password, phone string) error {
	runeLen := len([]rune(password))
	if runeLen < PasswordMinLen {
		return ErrPasswordTooShort
	}
	if runeLen > PasswordMaxLen {
		return ErrPasswordTooLong
	}
	if len(password) > PasswordMaxBytes {
		return ErrPasswordTooManyBytes
	}
	if digitsOnlyPattern.MatchString(password) {
		return ErrPasswordAllDigits
	}
	if phone != "" {
		localPhone := strings.TrimPrefix(phone, "+")
		if len(localPhone) >= 6 && strings.Contains(password, localPhone) {
			return ErrPasswordContainsPhone
		}
	}
	return nil
}

// HashPassword 生成 bcrypt hash（cost 固定为 DefaultCost=10，与管理员改库时保持一致）
func HashPassword(password string) (string, error) {
	hash, err := bcrypt.GenerateFromPassword([]byte(password), bcrypt.DefaultCost)
	if err != nil {
		return "", err
	}
	return string(hash), nil
}

// VerifyPassword 校验密码是否匹配 hash。hash 为空或密码不匹配均返回 false。
func VerifyPassword(hash, password string) bool {
	if hash == "" {
		return false
	}
	return bcrypt.CompareHashAndPassword([]byte(hash), []byte(password)) == nil
}
```

- [ ] **Step 4: 运行测试确认通过**

```bash
cd backend && go mod tidy && go test ./utils/ -run "TestValidatePassword|TestHashAndVerifyPassword|TestHashPasswordUsesSalt" -v
```

预期：3 个测试全部 PASS。`go mod tidy` 会把 `golang.org/x/crypto` 从 indirect 提为直接依赖。

- [ ] **Step 5: 新增错误码**

修改 `backend/conf/error_code.go`，在 `CONTACT_REQUEST_PENDING int64 = 2603` 那一行之后、闭合的 `)` 之前插入：

```go

	// 密码相关 2700-2799
	PASSWORD_NOT_SET   int64 = 2701 // 账号未设置密码
	PASSWORD_INCORRECT int64 = 2702 // 手机号或密码错误
	PASSWORD_WEAK      int64 = 2703 // 密码强度不足
	PASSWORD_REQUIRED  int64 = 2704 // 未提供密码
```

- [ ] **Step 6: 补 i18n 文案**

`backend/conf/locale_zh.ini` 末尾追加：

```ini

; 密码相关
2701 = 该账号尚未设置登录密码，请在原设备上打开 App 设置
2702 = 手机号或密码错误
2703 = 密码强度不足
2704 = 请输入登录密码，或升级到最新版本
```

`backend/conf/locale_en.ini` 末尾追加：

```ini

; Password
2701 = This account has no login password yet. Please set it in the App on your original device.
2702 = Incorrect phone number or password
2703 = Password does not meet the requirements
2704 = Password required, or please update to the latest version
```

- [ ] **Step 7: 写迁移脚本**

创建 `backend/database/migrations/018_add_password_to_users.sql`：

```sql
-- 018: users 表新增登录密码相关字段
-- password_hash 为 NULL 表示老用户尚未设置密码，是迁移状态的唯一标记
-- token_version 在改密码时自增，用于作废该用户所有旧 token

ALTER TABLE users
  ADD COLUMN password_hash   VARCHAR(255) NULL DEFAULT NULL COMMENT 'bcrypt hash；NULL=未设置密码（老用户）',
  ADD COLUMN password_set_at DATETIME     NULL DEFAULT NULL COMMENT '密码最后设置时间',
  ADD COLUMN token_version   INT          NOT NULL DEFAULT 0 COMMENT '改密码后自增，用于作废旧 token';
```

- [ ] **Step 8: 执行迁移**

```bash
mysql -u root -p secure_chat < backend/database/migrations/018_add_password_to_users.sql
```

验证（三列都要出现，`token_version` 默认值为 0）：

```bash
mysql -u root -p secure_chat -e "DESC users;" | grep -E "password_hash|password_set_at|token_version"
```

- [ ] **Step 9: User 模型加字段**

修改 `backend/models/auth/user.go`，在 `User` 结构体的 `DeletedAt` 字段之后追加（**三个字段都必须 `json:"-"`，绝不能序列化给前端**）：

```go
	PasswordHash        string     `orm:"column(password_hash);size(255);null" json:"-"`
	PasswordSetAt       *time.Time `orm:"column(password_set_at);null;type(datetime)" json:"-"`
	TokenVersion        int        `orm:"column(token_version);default(0)" json:"-"`
```

- [ ] **Step 10: 编译验证**

```bash
cd backend && go build ./... && go vet ./utils/ ./models/... ./conf/
```

预期：无输出（成功）。

- [ ] **Step 11: 提交**

```bash
cd /Users/you/Documents/work/Github/private-chat-app
git add backend/utils/password.go backend/utils/password_test.go \
        backend/database/migrations/018_add_password_to_users.sql \
        backend/models/auth/user.go backend/conf/error_code.go \
        backend/conf/locale_zh.ini backend/conf/locale_en.ini \
        backend/go.mod backend/go.sum
git commit -m "feat(backend): 密码基础设施（bcrypt 工具 + users 表字段 + 错误码）"
```

---

## Task 2: 后端·token_version 作废机制

改密码后要能作废旧 token。本任务只铺机制，此时还没有任何地方自增 `token_version`，所有用户的值都是 0，**线上行为完全不变**——可以独立上线验证。

**Files:**
- Modify: `backend/utils/jwt_util.go`（`Claims` 加 `tv`，两个 Generate 函数加参数）
- Modify: `backend/utils/jwt_util_test.go`（补测试）
- Modify: `backend/models/auth/user.go`（加 `GetUserTokenVersion` / `InvalidateUserTokenVersionCache`）
- Modify: `backend/controllers/api/base.go:79-87`（`Prepare()` 插入校验）
- Modify: `backend/controllers/api/auth_controller.go:281-282, 349-350, 393`（调用点补参数）

**Interfaces:**
- Consumes: Task 1 的 `auth.User.TokenVersion`
- Produces:
  - `utils.GenerateToken(userID int64, deviceID string, tokenVersion int) (string, error)`
  - `utils.GenerateRefreshToken(userID int64, deviceID string, tokenVersion int) (string, error)`
  - `utils.Claims.TokenVersion int`（JSON 字段名 `tv`）
  - `auth.GetUserTokenVersion(userID int64) (int, error)`
  - `auth.InvalidateUserTokenVersionCache(userID int64)`

- [ ] **Step 1: 写失败测试**

在 `backend/utils/jwt_util_test.go` 末尾追加：

```go
// 老 token 没有 tv 字段，解析后必须是 0（与 users.token_version 默认值一致），
// 这是老用户零影响的关键保证。
func TestParseTokenWithoutTVDefaultsToZero(t *testing.T) {
	InitJWTSecretForTest(t)

	// 手工构造一个不含 tv 字段的 token，模拟改动前签发的老 token
	claims := jwt.MapClaims{
		"user_id":   float64(42),
		"device_id": "default-device",
		"exp":       time.Now().Add(time.Hour).Unix(),
		"iat":       time.Now().Unix(),
	}
	oldToken, err := jwt.NewWithClaims(jwt.SigningMethodHS256, claims).SignedString(jwtSecret)
	if err != nil {
		t.Fatalf("构造老 token 失败: %v", err)
	}

	parsed, err := ParseToken(oldToken)
	if err != nil {
		t.Fatalf("老 token 必须能正常解析: %v", err)
	}
	if parsed.TokenVersion != 0 {
		t.Errorf("老 token 的 TokenVersion 应为 0，实际 %d", parsed.TokenVersion)
	}
	if parsed.UserID != 42 {
		t.Errorf("UserID 应为 42，实际 %d", parsed.UserID)
	}
}

func TestGenerateTokenCarriesTokenVersion(t *testing.T) {
	InitJWTSecretForTest(t)

	token, err := GenerateToken(7, "default-device", 3)
	if err != nil {
		t.Fatalf("GenerateToken 失败: %v", err)
	}

	parsed, err := ParseToken(token)
	if err != nil {
		t.Fatalf("ParseToken 失败: %v", err)
	}
	if parsed.TokenVersion != 3 {
		t.Errorf("TokenVersion 应为 3，实际 %d", parsed.TokenVersion)
	}
}
```

先读 `jwt_util_test.go` 现有内容，确认它初始化 JWT secret 的方式。如果没有 `InitJWTSecretForTest` 这样的辅助函数，就在测试文件里加一个：

```go
func InitJWTSecretForTest(t *testing.T) {
	t.Helper()
	jwtSecret = []byte("test-secret-key-at-least-32-bytes-long!!")
}
```

并确保 import 了 `"time"` 和 `"github.com/golang-jwt/jwt/v4"`。

- [ ] **Step 2: 运行测试确认失败**

```bash
cd backend && go test ./utils/ -run "TestParseTokenWithoutTV|TestGenerateTokenCarriesTokenVersion" -v
```

预期：编译失败，`parsed.TokenVersion undefined` 及 `too many arguments in call to GenerateToken`。

- [ ] **Step 3: 改 Claims 与签发函数**

修改 `backend/utils/jwt_util.go`：

`Claims` 结构体改为：

```go
// Claims JWT 声明
// TokenVersion 对应 users.token_version，改密码后自增以作废旧 token。
// 改动前签发的老 token 没有 tv 字段，反序列化后为 0，与新列默认值 0 相等，因此不受影响。
type Claims struct {
	UserID       int64  `json:"user_id"`
	DeviceID     string `json:"device_id"`
	TokenVersion int    `json:"tv"`
	jwt.RegisteredClaims
}
```

`GenerateToken` 改为：

```go
// GenerateToken 生成 JWT token
func GenerateToken(userID int64, deviceID string, tokenVersion int) (string, error) {
	if len(jwtSecret) == 0 {
		return "", errors.New("jwt secret not initialized")
	}
	expirationTime := time.Now().Add(AccessTokenTTL)
	claims := &Claims{
		UserID:       userID,
		DeviceID:     deviceID,
		TokenVersion: tokenVersion,
		RegisteredClaims: jwt.RegisteredClaims{
			ExpiresAt: jwt.NewNumericDate(expirationTime),
			IssuedAt:  jwt.NewNumericDate(time.Now()),
		},
	}

	token := jwt.NewWithClaims(jwt.SigningMethodHS256, claims)
	return token.SignedString(jwtSecret)
}
```

`GenerateRefreshToken` 同样加 `tokenVersion int` 参数并设置 `TokenVersion: tokenVersion`，其余不变。

- [ ] **Step 4: 运行测试确认通过**

```bash
cd backend && go test ./utils/ -v
```

预期：全部 PASS（包含 Task 1 的密码测试和原有的 jwt/blacklist 测试）。

- [ ] **Step 5: Model 加 token_version 查询（带 Redis 缓存）**

在 `backend/models/auth/user.go` 末尾追加。缓存写法参照 `utils/token_blacklist.go` 的 Redis 用法：

```go
// ==================== token_version（改密码后作废旧 token）====================

const userTokenVersionCachePrefix = "user:tv:"
const userTokenVersionCacheTTL = 10 * time.Minute

func userTokenVersionCacheKey(userID int64) string {
	return fmt.Sprintf("%s%d", userTokenVersionCachePrefix, userID)
}

// GetUserTokenVersion 查用户当前 token_version，带 Redis 缓存（每请求都会调用）。
// 缓存未命中或 Redis 异常时回落到数据库查询。
func GetUserTokenVersion(userID int64) (int, error) {
	cacheKey := userTokenVersionCacheKey(userID)

	if cached, err := redis.RDB().Get(cacheKey); err == nil && cached != "" {
		if tv, convErr := strconv.Atoi(cached); convErr == nil {
			return tv, nil
		}
	}

	var tv int
	err := orm.NewOrm().Raw("SELECT token_version FROM users WHERE id = ?", userID).QueryRow(&tv)
	if err != nil {
		return 0, err
	}

	if setErr := redis.RDB().Set(cacheKey, strconv.Itoa(tv), userTokenVersionCacheTTL); setErr != nil {
		logs.Warn("[TokenVersion] 写缓存失败: userID=%d error=%v", userID, setErr)
	}
	return tv, nil
}

// InvalidateUserTokenVersionCache 删除缓存，必须在改密码后立即调用，
// 否则旧 token 在缓存 TTL 内仍能通过校验。
func InvalidateUserTokenVersionCache(userID int64) {
	if err := redis.RDB().Del(userTokenVersionCacheKey(userID)); err != nil {
		logs.Warn("[TokenVersion] 删除缓存失败: userID=%d error=%v", userID, err)
	}
}
```

需要在文件顶部 import 块补上 `"strconv"`、`"std-library-slim/redis"`、`"github.com/beego/beego/v2/core/logs"`（`fmt`、`time`、`orm` 已有）。

如果 `redis.RDB()` 的 `Get`/`Del` 方法签名与此不符，以 `utils/token_blacklist.go` 里的实际用法为准调整。

- [ ] **Step 6: 中间件插入校验**

修改 `backend/controllers/api/base.go`，在黑名单检查（第 79-83 行）之后、`c.UserId = claims.UserID` 之前插入：

```go
	// token_version 校验：改密码后作废该用户所有旧 token。
	// 老 token 没有 tv 字段 → 解析为 0，与 users.token_version 默认值 0 相等 → 不受影响。
	// Redis/DB 异常时保守放行，与黑名单策略一致，避免缓存故障误杀正常用户。
	currentTV, tvErr := auth.GetUserTokenVersion(claims.UserID)
	if tvErr != nil {
		logs.Warn("[BaseController] 查询 token_version 失败，保守放行: userID=%d error=%v", claims.UserID, tvErr)
	} else if claims.TokenVersion != currentTV {
		logs.Warn("[BaseController] token 已失效（密码已修改）: userID=%d", claims.UserID)
		c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		return
	}
```

在文件顶部 import 块补上 `"secure-chat/models/auth"`。

- [ ] **Step 7: 修所有调用点**

`backend/controllers/api/auth_controller.go` 三处：

第 281-282 行（`VerifySMS` 注册成功后），新用户 `token_version` 恒为 0：

```go
	token, _ := utils.GenerateToken(user.ID, "default-device", user.TokenVersion)
	refreshToken, _ := utils.GenerateRefreshToken(user.ID, "default-device", user.TokenVersion)
```

第 349-350 行（`Login` 成功后）改法完全相同。

第 393 行（`RefreshToken`），此处已经查到了 `user`：

```go
	token, err := utils.GenerateToken(claims.UserID, claims.DeviceID, user.TokenVersion)
```

- [ ] **Step 8: refresh-token 端点补 tv 校验（关键，别漏）**

`/api/v1/auth/refresh-token` 在 `conf.NonLoginPathsBackend` 白名单里，`Prepare()` 会直接 return，**不会走 Step 6 的校验**。不补这一处，改密码后旧 refresh token 仍能换出新 access token，踢下线就形同虚设。

在 `backend/controllers/api/auth_controller.go` 的 `RefreshToken()` 方法里，取到 `user` 之后、生成 token 之前插入：

```go
	// refresh-token 在免登录白名单里，不走 BaseController.Prepare() 的 token_version 校验，
	// 必须在此单独比对，否则改密码后旧 refresh token 仍能换出新 access token。
	if claims.TokenVersion != user.TokenVersion {
		logs.Warn("[RefreshToken] refresh token 已失效（密码已修改）: userID=%d", claims.UserID)
		c.Error(conf.TOKEN_INVALID, "登录已失效，请重新登录")
		return
	}
```

- [ ] **Step 9: 编译并跑全部测试**

```bash
cd backend && go build ./... && go test ./utils/ -v
```

预期：编译通过，测试全 PASS。

- [ ] **Step 10: 手工验证老 token 零影响**

```bash
cd backend && go run main.go
```

另开终端，用**改动前**签发的 token（从手机 App 或之前的测试里拿一个）请求：

```bash
curl -s http://localhost:8080/api/v1/auth/profile -H "Authorization: Bearer <改动前的老token>"
```

预期：`code == 200`，正常返回用户信息。**这一步失败说明兼容性被破坏，必须停下来排查，不能继续。**

- [ ] **Step 11: 提交**

```bash
cd /Users/you/Documents/work/Github/private-chat-app
git add backend/utils/jwt_util.go backend/utils/jwt_util_test.go \
        backend/models/auth/user.go backend/controllers/api/base.go \
        backend/controllers/api/auth_controller.go
git commit -m "feat(backend): token_version 机制，为改密码作废旧 token 铺路（老 token 零影响）"
```

---

## Task 3: 后端·注册与登录加密码

**Files:**
- Modify: `backend/dto/auth.go`（`VerifySMSReq`/`LoginReq` 加 `Password`；`VerifySMSResp`/`LoginResp` 加 `HasPassword`）
- Modify: `backend/controllers/api/auth_controller.go`（`VerifySMS` 约 203-290 行、`Login` 约 301-358 行）
- Modify: `backend/models/auth/user.go`（`CreateUser` 加 `passwordHash` 参数）
- Modify: `backend/conf/app.example.conf`（新增上线开关）

**Interfaces:**
- Consumes: Task 1 的 `utils.ValidatePassword/HashPassword/VerifyPassword` 与 `conf.PASSWORD_*`；Task 2 的三参数 `utils.GenerateToken`
- Produces:
  - `auth.CreateUser(phoneNumber, username, passwordHash string) (*User, error)`
  - 配置项 `reject_login_without_password`（bool，默认 false）

- [ ] **Step 1: DTO 加字段**

修改 `backend/dto/auth.go`：

`VerifySMSReq` 加一行（`valid` 标签只是装饰，实际校验在 controller 里手写）：

```go
	Password    string `json:"password"`
```

`LoginReq` 同样加：

```go
	Password    string `json:"password"`
```

`VerifySMSResp` 和 `LoginResp` 各加一行，省掉登录后为判断"要不要弹设置密码页"而多拉一次 profile：

```go
	HasPassword  bool   `json:"has_password"`
```

- [ ] **Step 2: CreateUser 支持写入密码**

修改 `backend/models/auth/user.go` 的 `CreateUser`：

```go
// CreateUser 创建用户。passwordHash 传空字符串表示不设密码（仅供历史逻辑使用，
// 新注册必须传入有效 hash）。
func CreateUser(phoneNumber, username, passwordHash string) (*User, error) {
	o := orm.NewOrm()

	now := time.Now()
	user := &User{
		PhoneNumber: phoneNumber,
		Username:    username,
		IsActive:    true,
		CreatedAt:   now,
		UpdatedAt:   now,
	}
	if passwordHash != "" {
		user.PasswordHash = passwordHash
		user.PasswordSetAt = &now
	}

	id, err := o.Insert(user)
	if err != nil {
		return nil, err
	}

	user.ID = id
	return user, nil
}
```

- [ ] **Step 3: 注册端点加密码校验**

修改 `backend/controllers/api/auth_controller.go` 的 `VerifySMS()`。在用户名长度校验之后（原第 240 行 `}` 之后）、检查手机号是否已注册之前，插入：

```go
	// 密码校验（口算题与用户名校验通过之后）
	if req.Password == "" {
		c.Error(conf.PASSWORD_REQUIRED, "请设置登录密码")
		return
	}
	if err := utils.ValidatePassword(req.Password, req.PhoneNumber); err != nil {
		c.Error(conf.PASSWORD_WEAK, err.Error())
		return
	}
	passwordHash, err := utils.HashPassword(req.Password)
	if err != nil {
		logs.Error("[VerifySMS] 密码加密失败: %v", err)
		c.Error(conf.SERVER_ERROR, "创建用户失败")
		return
	}
```

把创建用户那一行改为：

```go
	user, err := auth.CreateUser(req.PhoneNumber, req.Username, passwordHash)
```

把返回响应改为（`GenerateToken` 已在 Task 2 改为三参数）：

```go
	c.Success(dto.VerifySMSResp{
		UserID:       user.ID,
		Token:        token,
		RefreshToken: refreshToken,
		ExpiresIn:    utils.AccessTokenExpiresInSeconds(),
		HasPassword:  true,
	})
```

- [ ] **Step 4: 登录端点加密码校验**

修改同文件的 `Login()`。口算题校验保持原样不动，在查到 `user` 之后、更新最后登录时间之前，插入：

```go
	// 密码校验。password_hash 为空表示老用户尚未设置密码。
	if user.PasswordHash == "" {
		// 过渡期开关：为 false 时放行老用户（此时请求里带的 password 无从比对，直接忽略），
		// 客户端会读到 has_password=false 并弹出强制设置密码页。
		// 老用户设置率达标后把配置改为 true，开始拒绝无密码账号登录。
		if web.AppConfig.DefaultBool("reject_login_without_password", false) {
			c.Error(conf.PASSWORD_NOT_SET)
			return
		}
		logs.Info("[Login] 老用户无密码登录（过渡期放行）: userID=%d", user.ID)
	} else {
		if req.Password == "" {
			c.Error(conf.PASSWORD_REQUIRED)
			return
		}
		if !utils.VerifyPassword(user.PasswordHash, req.Password) {
			logs.Warn("[Login] 密码错误: phone=%s", maskPhone(req.PhoneNumber))
			c.Error(conf.PASSWORD_INCORRECT)
			return
		}
	}
```

把"用户不存在"分支改为与密码错误完全相同的响应，避免枚举手机号：

```go
	user, err := auth.GetUserByPhoneNumber(req.PhoneNumber)
	if err == orm.ErrNoRows {
		// 与密码错误返回完全相同的错误码和文案，避免通过响应差异枚举已注册手机号
		c.Error(conf.PASSWORD_INCORRECT)
		return
	}
```

响应加 `HasPassword`：

```go
	c.Success(dto.LoginResp{
		UserID:       user.ID,
		Token:        token,
		RefreshToken: refreshToken,
		ExpiresIn:    utils.AccessTokenExpiresInSeconds(),
		HasPassword:  user.PasswordHash != "",
	})
```

`web` 包（`github.com/beego/beego/v2/server/web`）该文件已 import，无需新增。

- [ ] **Step 5: 加配置开关**

`backend/conf/app.example.conf` 追加（默认 false，上线顺序见 spec §7.3）：

```ini
# 是否拒绝未设置密码的老账号登录。
# 上线顺序：先发带"强制设置密码页"的客户端并保持 false，
# 等老用户设置率达标后再改为 true。顺序反了会把还没升级的老用户锁在门外。
reject_login_without_password = false
```

同时在**部署机**的 `conf/app.conf` 里加同样一行（该文件不在仓库中）。

- [ ] **Step 6: 编译**

```bash
cd backend && go build ./...
```

预期：无输出。

- [ ] **Step 7: curl 验证注册**

起服务：

```bash
cd backend && go run main.go
```

登录/注册需要口算题，先封装一个辅助函数（新开终端执行）：

```bash
chal() {
  curl -s -X POST http://localhost:8080/api/v1/auth/math-challenge \
    -H "Content-Type: application/json" \
    -d "{\"phone_number\":\"$1\",\"scene\":\"$2\"}"
}
```

拿题、算答案，然后逐条验证。**每条都要核对返回的 `code`**：

```bash
# 取题（人工算出 problem 的答案，记下 math_token）
chal "+8613900000001" "register"

# 1. 注册带合法密码 → 期望 code 200，且 has_password 为 true
curl -s -X POST http://localhost:8080/api/v1/auth/verify-sms \
  -H "Content-Type: application/json" \
  -d '{"phone_number":"+8613900000001","username":"testuser01","answer":<答案>,"math_token":"<token>","password":"abc12345"}'

# 2. 注册不带 password（换新手机号，重新取题）→ 期望 2704
# 3. 注册密码 7 位 → 期望 2703
# 4. 注册密码 "12345678"（纯数字）→ 期望 2703
# 5. 注册 25 个中文密码（75 字节）→ 期望 2703
```

- [ ] **Step 8: curl 验证登录**

```bash
# 6. 登录正确密码 → 200，has_password=true
# 7. 登录错误密码 → 2702
# 8. 登录不存在的手机号 → 2702，且响应体与第 7 条完全一致（逐字比对）
# 9. 登录不带 password 字段（账号已设密码）→ 2704
# 10. 登录密码正确但口算答案错误 → 2101（不能因密码对就跳过口算）
```

第 8 条务必逐字比对两次响应，任何差异都会泄露"该手机号是否已注册"。

- [ ] **Step 9: curl 验证老用户过渡期**

```bash
# 造一个老用户：清掉密码
mysql -u root -p secure_chat -e \
  "UPDATE users SET password_hash=NULL, password_set_at=NULL WHERE phone_number='+8613900000001';"
```

```bash
# 11. 开关 false（默认）时登录该账号 → 期望 200，且 has_password=false
# 12. 把 conf/app.conf 改为 reject_login_without_password = true 并重启服务
# 13. 再登录该账号 → 期望 2701
# 14. 验证完把开关改回 false
```

- [ ] **Step 10: 提交**

```bash
cd /Users/you/Documents/work/Github/private-chat-app
git add backend/dto/auth.go backend/controllers/api/auth_controller.go \
        backend/models/auth/user.go backend/conf/app.example.conf
git commit -m "feat(backend): 注册必设密码、登录验密码，无密码账号由开关分阶段拒绝"
```

---

## Task 4: 后端·设置/修改密码端点

三合一端点：老用户首次设置、已有密码时修改。两者的区别只在于是否校验旧密码。

**Files:**
- Modify: `backend/dto/auth.go`（`SetPasswordReq`/`SetPasswordResp`；`UserProfileResp` 加 `HasPassword`）
- Modify: `backend/controllers/api/auth_controller.go`（新增 `SetPassword` 方法；`GetProfile`/`UpdateProfile` 返回 `has_password`）
- Modify: `backend/models/auth/user.go`（新增 `SetUserPassword`）
- Modify: `backend/routers/router.go`（注册 `/auth/password` 路由）

**Interfaces:**
- Consumes: Task 1 的密码工具、Task 2 的 `auth.GetUserTokenVersion`/`InvalidateUserTokenVersionCache` 与三参数 `GenerateToken`
- Produces:
  - `POST /api/v1/auth/password`
  - `auth.SetUserPassword(userID int64, passwordHash string) (newTokenVersion int, err error)`

- [ ] **Step 1: DTO**

`backend/dto/auth.go` 追加：

```go
// ============= 设置/修改密码 =============

// SetPasswordReq 设置或修改密码请求
// 账号尚未设置密码时（老用户首次设置）忽略 OldPassword；已有密码时 OldPassword 必填。
type SetPasswordReq struct {
	OldPassword string `json:"old_password"`
	NewPassword string `json:"new_password"`
}

// SetPasswordResp 设置密码响应
// 设置密码会自增 token_version 作废所有旧 token（含当前设备），
// 因此必须返回新 token，客户端要立即替换本地存储，否则会被踢下线。
type SetPasswordResp struct {
	Token        string `json:"token"`
	RefreshToken string `json:"refresh_token"`
	ExpiresIn    int64  `json:"expires_in"`
}
```

`UserProfileResp` 追加一行：

```go
	HasPassword         bool    `json:"has_password"`
```

- [ ] **Step 2: Model 方法**

`backend/models/auth/user.go` 追加（用 SQL 自增而非读改写，避免并发丢更新）：

```go
// SetUserPassword 写入密码并自增 token_version（作废该用户所有旧 token）。
// 返回自增后的 token_version，调用方需用它签发新 token。
func SetUserPassword(userID int64, passwordHash string) (int, error) {
	o := orm.NewOrm()
	now := time.Now()

	// token_version 用 SQL 自增，避免"读-改-写"在并发下丢更新
	_, err := o.Raw(`UPDATE users
		SET password_hash = ?, password_set_at = ?, token_version = token_version + 1, updated_at = ?
		WHERE id = ?`, passwordHash, now, now, userID).Exec()
	if err != nil {
		return 0, err
	}

	var newTV int
	if err := o.Raw("SELECT token_version FROM users WHERE id = ?", userID).QueryRow(&newTV); err != nil {
		return 0, err
	}

	// 必须在返回前失效缓存，否则旧 token 在 TTL 内仍能通过 Prepare() 校验
	InvalidateUserTokenVersionCache(userID)
	return newTV, nil
}
```

- [ ] **Step 3: 实现端点**

`backend/controllers/api/auth_controller.go` 追加。**注意：绝不能打印 `req`**：

```go
// SetPassword 设置或修改登录密码
// @Title 设置/修改密码
// @Description 账号未设密码时（老用户）凭 token 直接设置；已有密码时必须校验旧密码
// @Param body body dto.SetPasswordReq true "请求参数"
// @Success 200 {object} dto.SetPasswordResp "设置成功，返回新 token"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @Failure 2702 {object} map[string]interface{} "旧密码错误"
// @Failure 2703 {object} map[string]interface{} "新密码强度不足"
// @router /api/v1/auth/password [post]
func (c *AuthController) SetPassword() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// ⚠️ 请求体含明文密码，禁止打印 req
	var req dto.SetPasswordReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	user, err := auth.GetUserByID(userID)
	if err != nil {
		logs.Error("[SetPassword] 获取用户失败: userID=%d error=%v", userID, err)
		c.Error(conf.SERVER_ERROR, "获取用户信息失败")
		return
	}

	// 已有密码 → 必须校验旧密码；未设密码（老用户首次设置）→ 凭 token 直接设置
	if user.PasswordHash != "" {
		if req.OldPassword == "" {
			c.Error(conf.PASSWORD_REQUIRED, "请输入当前密码")
			return
		}
		if !utils.VerifyPassword(user.PasswordHash, req.OldPassword) {
			logs.Warn("[SetPassword] 旧密码错误: userID=%d", userID)
			c.Error(conf.PASSWORD_INCORRECT, "当前密码错误")
			return
		}
	}

	if req.NewPassword == "" {
		c.Error(conf.PASSWORD_REQUIRED, "请输入新密码")
		return
	}
	if err := utils.ValidatePassword(req.NewPassword, user.PhoneNumber); err != nil {
		c.Error(conf.PASSWORD_WEAK, err.Error())
		return
	}

	newHash, err := utils.HashPassword(req.NewPassword)
	if err != nil {
		logs.Error("[SetPassword] 密码加密失败: userID=%d error=%v", userID, err)
		c.Error(conf.SERVER_ERROR, "设置密码失败")
		return
	}

	newTV, err := auth.SetUserPassword(userID, newHash)
	if err != nil {
		logs.Error("[SetPassword] 写入密码失败: userID=%d error=%v", userID, err)
		c.Error(conf.SERVER_ERROR, "设置密码失败")
		return
	}

	// token_version 已自增，当前设备的 token 也失效了，必须签发并返回新 token
	token, err := utils.GenerateToken(userID, "default-device", newTV)
	if err != nil {
		logs.Error("[SetPassword] 生成 token 失败: userID=%d error=%v", userID, err)
		c.Error(conf.SERVER_ERROR, "设置密码失败")
		return
	}
	refreshToken, err := utils.GenerateRefreshToken(userID, "default-device", newTV)
	if err != nil {
		logs.Error("[SetPassword] 生成 refresh token 失败: userID=%d error=%v", userID, err)
		c.Error(conf.SERVER_ERROR, "设置密码失败")
		return
	}

	logs.Info("[SetPassword] 密码设置成功: userID=%d tokenVersion=%d", userID, newTV)
	c.Success(dto.SetPasswordResp{
		Token:        token,
		RefreshToken: refreshToken,
		ExpiresIn:    utils.AccessTokenExpiresInSeconds(),
	})
}
```

- [ ] **Step 4: profile 返回 has_password**

同文件 `GetProfile()` 和 `UpdateProfile()` 的 `dto.UserProfileResp{...}` 里各加一行：

```go
		HasPassword:         user.PasswordHash != "",
```

- [ ] **Step 5: 注册路由**

`backend/routers/router.go`，在 `/auth` 命名空间里 `logout` 那一行之后加：

```go
			web.NSRouter("/password", &api.AuthController{}, "post:SetPassword"),
```

**不要**把它加进 `conf.NonLoginPathsBackend`——这个端点必须要求登录。

- [ ] **Step 6: 编译**

```bash
cd backend && go build ./...
```

- [ ] **Step 7: curl 验证完整闭环**

```bash
cd backend && go run main.go
```

```bash
# 前置：注册一个新账号，记下 TOKEN 和 REFRESH
TOKEN="<注册返回的 token>"
REFRESH="<注册返回的 refresh_token>"

# 1. 改密码但旧密码错误 → 期望 2702
curl -s -X POST http://localhost:8080/api/v1/auth/password \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"old_password":"wrongpass1","new_password":"newpass12345"}'

# 2. 改密码旧密码正确 → 期望 200，返回新 token
curl -s -X POST http://localhost:8080/api/v1/auth/password \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"old_password":"abc12345","new_password":"newpass12345"}'
NEW_TOKEN="<上一步返回的 token>"

# 3. 用旧 TOKEN 请求 profile → 期望 2201（已被作废）
curl -s http://localhost:8080/api/v1/auth/profile -H "Authorization: Bearer $TOKEN"

# 4. 用旧 REFRESH 换 token → 期望失败（这是最容易漏的一处）
curl -s -X POST http://localhost:8080/api/v1/auth/refresh-token \
  -H "Content-Type: application/json" -d "{\"refresh_token\":\"$REFRESH\"}"

# 5. 用 NEW_TOKEN 请求 profile → 期望 200，has_password=true
curl -s http://localhost:8080/api/v1/auth/profile -H "Authorization: Bearer $NEW_TOKEN"

# 6. 用新密码登录 → 期望 200；用旧密码登录 → 期望 2702

# 7. 老用户首次设置（凭 token，不传 old_password）：
mysql -u root -p secure_chat -e \
  "UPDATE users SET password_hash=NULL WHERE phone_number='<该账号手机号>';"
# 用第 5 步的 NEW_TOKEN 调用（清密码没有动 token_version，所以它仍有效）
curl -s -X POST http://localhost:8080/api/v1/auth/password \
  -H "Authorization: Bearer $NEW_TOKEN" -H "Content-Type: application/json" \
  -d '{"new_password":"legacy12345"}'
# → 期望 200，返回新 token
```

- [ ] **Step 8: 确认日志没泄露密码**

```bash
grep -rn "jsonx.String(req)\|%+v\", req\|String(req)" backend/controllers/api/auth_controller.go
```

预期：命中的行只能出现在 `VerifyIOSSupportPurchase` 里（那是内购收据，与密码无关）。**任何密码路径上的命中都必须删掉。**

- [ ] **Step 9: 提交**

```bash
cd /Users/you/Documents/work/Github/private-chat-app
git add backend/dto/auth.go backend/controllers/api/auth_controller.go \
        backend/models/auth/user.go backend/routers/router.go
git commit -m "feat(backend): 设置/修改密码端点（老用户凭 token 设置，改密码需验旧密码）"
```

---

## Task 5: 前端·登录注册加密码框

口算题流程完全不动，只在提交那一步多带 `password`。

**Files:**
- Modify: `frontend/lib/services/auth_service.dart`（`login`/`verifySMS` 加参数，新增 `setPassword`，新增 `hasPassword` 本地读写）
- Modify: `frontend/lib/ui/screens/auth/login_screen.dart`（加密码输入框）
- Modify: `frontend/lib/ui/i18n/app_text.dart`（三语文案）

**Interfaces:**
- Consumes: Task 3 的 `/auth/login`、`/auth/verify-sms`（含 `password` 入参与 `has_password` 出参）；Task 4 的 `/auth/password`
- Produces:
  - `AuthService.login(String phoneNumber, int answer, String mathToken, String password)`
  - `AuthService.verifySMS(String phoneNumber, int answer, String mathToken, String username, String password)`
  - `AuthService.setPassword({String? oldPassword, required String newPassword})`
  - `AuthService.hasPassword()` → `bool?`（null 表示未知，需拉 profile）
  - `AuthService.refreshHasPassword()` → `Future<bool>`
  - `static AuthService.validatePasswordKey(String password, String phone)` → `String?`（返回 i18n key，null 表示合法）

- [ ] **Step 1: 加三语文案**

`frontend/lib/ui/i18n/app_text.dart`，往 `_en`、`_zh`、`_ja` 三个 map 里各加一组（放在 `login_username_label` 附近，保持分组）：

`_en`：

```dart
    'login_password_label': 'Password',
    'login_password_hint': '8-64 characters, not all digits',
    'login_password_confirm_label': 'Confirm Password',
    'login_password_required': 'Please enter your password',
    'login_password_mismatch': 'The two passwords do not match',
    'login_password_too_short': 'Password must be at least 8 characters',
    'login_password_too_long': 'Password must be at most 64 characters',
    'login_password_too_many_bytes': 'Password is too long, please use fewer characters',
    'login_password_all_digits': 'Password cannot be all digits',
    'login_password_contains_phone': 'Password cannot contain your phone number',
    'set_password_title': 'Set a Login Password',
    'set_password_desc': 'To protect your account, please set a login password.',
    'set_password_warning': 'The password cannot be recovered. If you forget it, contact the administrator.',
    'set_password_old_label': 'Current Password',
    'set_password_new_label': 'New Password',
    'set_password_submit': 'Confirm',
    'set_password_success': 'Password set successfully',
    'change_password_title': 'Change Password',
    'password_changed_relogin': 'Password changed. Please sign in again.',
```

`_zh`：

```dart
    'login_password_label': '密码',
    'login_password_hint': '8-64 位，不能是纯数字',
    'login_password_confirm_label': '确认密码',
    'login_password_required': '请输入密码',
    'login_password_mismatch': '两次输入的密码不一致',
    'login_password_too_short': '密码长度不能少于 8 位',
    'login_password_too_long': '密码长度不能超过 64 位',
    'login_password_too_many_bytes': '密码过长，请减少字符数',
    'login_password_all_digits': '密码不能是纯数字',
    'login_password_contains_phone': '密码不能包含手机号',
    'set_password_title': '设置登录密码',
    'set_password_desc': '为保护账号安全，请设置登录密码。',
    'set_password_warning': '密码无法找回，忘记后需联系管理员处理。',
    'set_password_old_label': '当前密码',
    'set_password_new_label': '新密码',
    'set_password_submit': '确定',
    'set_password_success': '密码设置成功',
    'change_password_title': '修改密码',
    'password_changed_relogin': '密码已修改，请重新登录',
```

`_ja`：

```dart
    'login_password_label': 'パスワード',
    'login_password_hint': '8〜64文字、数字のみは不可',
    'login_password_confirm_label': 'パスワード（確認）',
    'login_password_required': 'パスワードを入力してください',
    'login_password_mismatch': 'パスワードが一致しません',
    'login_password_too_short': 'パスワードは8文字以上にしてください',
    'login_password_too_long': 'パスワードは64文字以内にしてください',
    'login_password_too_many_bytes': 'パスワードが長すぎます。文字数を減らしてください',
    'login_password_all_digits': 'パスワードを数字のみにすることはできません',
    'login_password_contains_phone': 'パスワードに電話番号を含めることはできません',
    'set_password_title': 'ログインパスワードの設定',
    'set_password_desc': 'アカウント保護のため、ログインパスワードを設定してください。',
    'set_password_warning': 'パスワードは復元できません。忘れた場合は管理者にご連絡ください。',
    'set_password_old_label': '現在のパスワード',
    'set_password_new_label': '新しいパスワード',
    'set_password_submit': '確定',
    'set_password_success': 'パスワードを設定しました',
    'change_password_title': 'パスワードの変更',
    'password_changed_relogin': 'パスワードが変更されました。再度ログインしてください。',
```

- [ ] **Step 2: AuthService 加密码能力**

修改 `frontend/lib/services/auth_service.dart`。

`verifySMS` 签名与请求体加 `password`，并存 `has_password`：

```dart
  Future<User> verifySMS(String phoneNumber, int answer, String mathToken,
      String username, String password) async {
    try {
      final response = await _apiService.post(
        '/auth/verify-sms',
        data: {
          'phone_number': phoneNumber,
          'username': username,
          'answer': answer,
          'math_token': mathToken,
          'password': password,
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];

        final box = Hive.box(AppConfig.userBox);
        await box.put('token', data['token']);
        await box.put('refresh_token', data['refresh_token']);
        await box.put('user_id', data['user_id']);
        await box.put('expires_in', data['expires_in']);
        await box.put('has_password', data['has_password'] ?? true);

        return User(
          id: data['user_id'],
          phoneNumber: phoneNumber,
          username: username,
        );
      } else {
        throw Exception(response.data['msg'] ?? '验证失败');
      }
    } on DioException catch (e) {
      _logger.e('验证失败', error: e);
      throw Exception(_handleError(e));
    }
  }
```

`login` 同样加 `String password` 参数、请求体加 `'password': password`、成功分支加 `await box.put('has_password', data['has_password'] ?? true);`。

在 `getToken()` 之后追加三个方法：

```dart
  /// 本地缓存的"是否已设置密码"。null 表示未知（老用户升级后首次启动），需拉 profile 确认。
  bool? hasPassword() {
    final box = Hive.box(AppConfig.userBox);
    final raw = box.get('has_password');
    if (raw is bool) return raw;
    return null;
  }

  /// 从服务器刷新 has_password 并写入本地缓存
  Future<bool> refreshHasPassword() async {
    final response = await _apiService.get('/auth/profile');
    if (response.data['code'] != 200) {
      throw Exception(response.data['msg'] ?? '获取用户信息失败');
    }
    final has = response.data['data']['has_password'] as bool? ?? true;
    await Hive.box(AppConfig.userBox).put('has_password', has);
    return has;
  }

  /// 设置或修改密码。
  /// 老用户首次设置时 oldPassword 传 null；已有密码时必填。
  /// 服务端会作废所有旧 token，因此必须用返回的新 token 覆盖本地存储，否则会被踢下线。
  Future<void> setPassword({String? oldPassword, required String newPassword}) async {
    try {
      final response = await _apiService.post(
        '/auth/password',
        data: {
          if (oldPassword != null) 'old_password': oldPassword,
          'new_password': newPassword,
        },
      );

      if (response.data['code'] != 200) {
        throw Exception(response.data['msg'] ?? '设置密码失败');
      }

      final data = response.data['data'];
      final box = Hive.box(AppConfig.userBox);
      await box.put('token', data['token']);
      await box.put('refresh_token', data['refresh_token']);
      await box.put('expires_in', data['expires_in']);
      await box.put('has_password', true);
      _logger.i('密码设置成功，本地 token 已更新');
    } on DioException catch (e) {
      _logger.e('设置密码失败', error: e);
      throw Exception(_handleError(e));
    }
  }
```

如果 `_apiService` 没有 `get` 方法，改用它实际提供的 GET 方法名。

- [ ] **Step 3: 加密码校验工具**

同文件追加静态方法（规则与后端 `utils.ValidatePassword` 一一对应，含 72 字节限制）：

```dart
  /// 密码强度校验。返回 null 表示合法，否则返回 i18n key。
  /// 规则必须与后端 utils.ValidatePassword 保持一致。
  static String? validatePasswordKey(String password, String phone) {
    final runeLen = password.runes.length;
    if (runeLen < 8) return 'login_password_too_short';
    if (runeLen > 64) return 'login_password_too_long';
    // bcrypt 静默截断 72 字节以上的输入，中文 3 字节/字，必须显式拦
    if (utf8.encode(password).length > 72) return 'login_password_too_many_bytes';
    if (RegExp(r'^\d+$').hasMatch(password)) return 'login_password_all_digits';
    final localPhone = phone.startsWith('+') ? phone.substring(1) : phone;
    if (localPhone.length >= 6 && password.contains(localPhone)) {
      return 'login_password_contains_phone';
    }
    return null;
  }
```

文件顶部补 `import 'dart:convert';`（若已有则跳过）。

- [ ] **Step 4: 登录页加密码框**

修改 `frontend/lib/ui/screens/auth/login_screen.dart`。

加两个 controller（在 `_usernameController` 之后）：

```dart
  final _passwordController = TextEditingController();
  final _passwordConfirmController = TextEditingController();
```

在 `dispose()` 里释放：

```dart
    _passwordController.dispose();
    _passwordConfirmController.dispose();
```

加显隐状态（与 `_isLoading` 等并列）：

```dart
  bool _obscurePassword = true;
```

在用户名输入框那个 `if (_challengeShown && _isRegister) ...[ ]` 块的**后面**，插入密码输入区（登录和注册都要显示）：

```dart
                    // 密码输入（登录与注册都需要）
                    if (_challengeShown) ...[
                      TextField(
                        controller: _passwordController,
                        obscureText: _obscurePassword,
                        decoration: InputDecoration(
                          labelText: text.t('login_password_label'),
                          hintText: _isRegister ? text.t('login_password_hint') : null,
                          prefixIcon: const Icon(Icons.lock),
                          suffixIcon: IconButton(
                            icon: Icon(_obscurePassword
                                ? Icons.visibility_off
                                : Icons.visibility),
                            onPressed: () => setState(
                                () => _obscurePassword = !_obscurePassword),
                          ),
                          border: const OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],

                    // 确认密码（仅注册）
                    if (_challengeShown && _isRegister) ...[
                      TextField(
                        controller: _passwordConfirmController,
                        obscureText: _obscurePassword,
                        decoration: InputDecoration(
                          labelText: text.t('login_password_confirm_label'),
                          prefixIcon: const Icon(Icons.lock_outline),
                          border: const OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
```

在切换注册/登录的 `TextButton` 的 `onPressed` 里，补上清空密码框：

```dart
                            _passwordController.clear();
                            _passwordConfirmController.clear();
```

- [ ] **Step 5: 提交逻辑加密码校验**

同文件 `_submit()`，在 EULA 校验之后、`setState(() { _isLoading = true; ...})` 之前插入：

```dart
    final password = _passwordController.text;
    if (password.isEmpty) {
      setState(() => _errorMessage = _text.t('login_password_required'));
      return;
    }

    if (_isRegister) {
      if (password != _passwordConfirmController.text) {
        setState(() => _errorMessage = _text.t('login_password_mismatch'));
        return;
      }
      final errKey =
          AuthService.validatePasswordKey(password, _buildFullPhoneNumber());
      if (errKey != null) {
        setState(() => _errorMessage = _text.t(errKey));
        return;
      }
    }
```

注册时才做强度校验；登录时不校验强度，直接提交让后端判断——否则改过规则的老密码会在本地被拦住，用户永远登不进去。

把两处调用改为：

```dart
      if (_isRegister) {
        user = await _authService.verifySMS(
          phone,
          answer,
          _mathToken,
          _usernameController.text.trim(),
          password,
        );
      } else {
        user = await _authService.login(phone, answer, _mathToken, password);
      }
```

- [ ] **Step 6: 静态检查**

```bash
cd frontend && flutter analyze lib/services/auth_service.dart lib/ui/screens/auth/login_screen.dart lib/ui/i18n/app_text.dart
```

预期：无 error（既有的 info/warning 可忽略）。

- [ ] **Step 7: 模拟器实测**

```bash
cd frontend && flutter run
```

1. 注册新账号：填手机号 → 取题 → 填答案 + 用户名 + 密码 + 确认密码 → 勾 EULA → 注册成功进主页
2. 两次密码不一致 → 提示"两次输入的密码不一致"
3. 密码填 `12345678` → 提示"密码不能是纯数字"
4. 杀进程重进 → 仍是登录态
5. 登出后用刚注册的账号登录：正确密码 → 进主页；错误密码 → 提示"手机号或密码错误"

**`flutter analyze` 通过不等于功能正确，第 1–5 步必须在模拟器里真的走一遍。**

- [ ] **Step 8: 提交**

```bash
cd /Users/you/Documents/work/Github/private-chat-app
git add frontend/lib/services/auth_service.dart \
        frontend/lib/ui/screens/auth/login_screen.dart \
        frontend/lib/ui/i18n/app_text.dart
git commit -m "feat(frontend): 登录注册加密码输入（口算流程不变）"
```

---

## Task 6: 前端·强制设置密码页与修改密码入口

**Files:**
- Create: `frontend/lib/ui/screens/auth/set_password_screen.dart`
- Modify: `frontend/lib/main.dart`（`_initializeApp` 阶段 2 加检查；路由表注册新页面）
- Modify: `frontend/lib/ui/screens/profile/profile_screen.dart`（加"修改密码"入口）

**Interfaces:**
- Consumes: Task 5 的 `AuthService.setPassword/hasPassword/refreshHasPassword/validatePasswordKey`
- Produces: `SetPasswordScreen({required bool isForced})`，路由名 `/set-password`

- [ ] **Step 1: 新建设置密码页**

创建 `frontend/lib/ui/screens/auth/set_password_screen.dart`：

```dart
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../services/auth_service.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';

/// 设置 / 修改登录密码
///
/// isForced=true：老用户强制设置，不显示旧密码框，不可返回（只能登出）
/// isForced=false：主动修改密码，显示旧密码框，可返回
class SetPasswordScreen extends ConsumerStatefulWidget {
  final bool isForced;

  const SetPasswordScreen({super.key, required this.isForced});

  @override
  ConsumerState<SetPasswordScreen> createState() => _SetPasswordScreenState();
}

class _SetPasswordScreenState extends ConsumerState<SetPasswordScreen> {
  final _oldPasswordController = TextEditingController();
  final _newPasswordController = TextEditingController();
  final _confirmController = TextEditingController();
  final AuthService _authService = AuthService();

  bool _isLoading = false;
  bool _obscure = true;
  String? _errorMessage;

  AppText get _text => AppText(ref.read(appLanguageProvider));

  @override
  void dispose() {
    _oldPasswordController.dispose();
    _newPasswordController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final newPassword = _newPasswordController.text;

    if (!widget.isForced && _oldPasswordController.text.isEmpty) {
      setState(() => _errorMessage = _text.t('login_password_required'));
      return;
    }
    if (newPassword.isEmpty) {
      setState(() => _errorMessage = _text.t('login_password_required'));
      return;
    }
    if (newPassword != _confirmController.text) {
      setState(() => _errorMessage = _text.t('login_password_mismatch'));
      return;
    }
    final errKey = AuthService.validatePasswordKey(newPassword, '');
    if (errKey != null) {
      setState(() => _errorMessage = _text.t(errKey));
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      await _authService.setPassword(
        oldPassword: widget.isForced ? null : _oldPasswordController.text,
        newPassword: newPassword,
      );

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(_text.t('set_password_success'))),
      );

      if (widget.isForced) {
        Navigator.of(context).pushReplacementNamed('/home');
      } else {
        Navigator.of(context).pop();
      }
    } catch (e) {
      setState(() =>
          _errorMessage = e.toString().replaceAll('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _logout() async {
    await _authService.logout();
    if (!mounted) return;
    Navigator.of(context).pushNamedAndRemoveUntil('/login', (route) => false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));

    return PopScope(
      // 强制设置时禁止返回，避免绕过
      canPop: !widget.isForced,
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.isForced
              ? text.t('set_password_title')
              : text.t('change_password_title')),
          automaticallyImplyLeading: !widget.isForced,
          actions: [
            if (widget.isForced)
              TextButton(
                onPressed: _isLoading ? null : _logout,
                child: Text(text.t('logout')),
              ),
          ],
        ),
        body: AppSkin.background(
          child: SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 460),
                  padding: const EdgeInsets.all(22),
                  decoration: AppSkin.panelDecoration(context),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (widget.isForced) ...[
                        Text(text.t('set_password_desc'),
                            style: theme.textTheme.bodyMedium),
                        const SizedBox(height: 12),
                      ],
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.errorContainer,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          text.t('set_password_warning'),
                          style: TextStyle(
                              color: theme.colorScheme.onErrorContainer),
                        ),
                      ),
                      const SizedBox(height: 20),

                      if (!widget.isForced) ...[
                        TextField(
                          controller: _oldPasswordController,
                          obscureText: _obscure,
                          decoration: InputDecoration(
                            labelText: text.t('set_password_old_label'),
                            prefixIcon: const Icon(Icons.lock_outline),
                            border: const OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],

                      TextField(
                        controller: _newPasswordController,
                        obscureText: _obscure,
                        decoration: InputDecoration(
                          labelText: text.t('set_password_new_label'),
                          hintText: text.t('login_password_hint'),
                          prefixIcon: const Icon(Icons.lock),
                          suffixIcon: IconButton(
                            icon: Icon(_obscure
                                ? Icons.visibility_off
                                : Icons.visibility),
                            onPressed: () =>
                                setState(() => _obscure = !_obscure),
                          ),
                          border: const OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),

                      TextField(
                        controller: _confirmController,
                        obscureText: _obscure,
                        decoration: InputDecoration(
                          labelText: text.t('login_password_confirm_label'),
                          prefixIcon: const Icon(Icons.lock_outline),
                          border: const OutlineInputBorder(),
                        ),
                      ),

                      if (_errorMessage != null) ...[
                        const SizedBox(height: 16),
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.errorContainer,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            _errorMessage!,
                            style: TextStyle(
                                color: theme.colorScheme.onErrorContainer),
                          ),
                        ),
                      ],

                      const SizedBox(height: 24),
                      ElevatedButton(
                        onPressed: _isLoading ? null : _submit,
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                        ),
                        child: _isLoading
                            ? const SizedBox(
                                height: 20,
                                width: 20,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              )
                            : Text(text.t('set_password_submit')),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
```

如果 `app_text.dart` 里没有 `logout` 这个 key，改用已存在的登出文案 key（在 `app_text.dart` 里搜 `logout` 确认）。

- [ ] **Step 2: 注册路由**

`frontend/lib/main.dart` 的 `routes` 表（约第 304 行）加一行：

```dart
        '/set-password': (context) => const SetPasswordScreen(isForced: true),
```

文件顶部补 import：

```dart
import 'ui/screens/auth/set_password_screen.dart';
```

- [ ] **Step 3: 启动时检查并跳转**

`frontend/lib/main.dart` 的 `_initializeApp()`，在阶段 2（约第 407 行 `if (isLoggedIn) {` 那个 `addPostFrameCallback` 块）之后追加：

```dart
    // 老用户密码迁移检查：不阻塞启动，UI 渲染后再拉 profile 判断
    if (isLoggedIn) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _checkPasswordSetup(logger);
      });
    }
```

并在 `_initializeNetworkServices` 附近新增方法：

```dart
  /// 检查是否需要强制设置密码（老用户迁移）。
  /// 本地缓存已知有密码就直接跳过；未知时拉一次 profile 确认。
  /// 拉取失败不打扰用户，下次启动再试。
  Future<void> _checkPasswordSetup(Logger logger) async {
    final authService = AuthService();
    final cached = authService.hasPassword();
    if (cached == true) return;

    bool hasPassword;
    if (cached == false) {
      hasPassword = false;
    } else {
      try {
        hasPassword = await authService.refreshHasPassword();
      } catch (e) {
        logger.w('检查密码设置状态失败，跳过本次: $e');
        return;
      }
    }

    if (hasPassword) return;

    logger.i('该账号尚未设置登录密码，跳转强制设置页');
    navigatorKey.currentState?.pushNamedAndRemoveUntil(
      '/set-password',
      (route) => false,
    );
  }
```

- [ ] **Step 4: 个人中心加修改密码入口**

修改 `frontend/lib/ui/screens/profile/profile_screen.dart`。先读该文件，找到既有的设置项列表（`ListTile` 集合），照现有写法加一项：

```dart
          ListTile(
            leading: const Icon(Icons.lock),
            title: Text(text.t('change_password_title')),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => const SetPasswordScreen(isForced: false),
              ),
            ),
          ),
```

顶部补 import：

```dart
import '../auth/set_password_screen.dart';
```

图标、间距、分隔线的写法必须跟该文件里相邻的 `ListTile` 保持一致。

- [ ] **Step 5: 静态检查**

```bash
cd frontend && flutter analyze lib/ui/screens/auth/set_password_screen.dart lib/main.dart lib/ui/screens/profile/profile_screen.dart
```

预期：无 error。

- [ ] **Step 6: 模拟器实测老用户流程**

```bash
cd frontend && flutter run
```

1. 正常登录一个账号，确认进主页
2. 停在主页，去数据库清掉该账号的密码，**注意不要动 token_version**：

```bash
mysql -u root -p secure_chat -e \
  "UPDATE users SET password_hash=NULL, password_set_at=NULL WHERE phone_number='<手机号>';"
```

3. 同时清掉 App 本地的 `has_password` 缓存（模拟老用户升级后首次启动）：在模拟器里登出再登录一次即可，或直接卸载重装后登录
4. 杀进程重启 App → **应弹出强制设置密码页**
5. 在该页面按系统返回键 / 侧滑 → **不能退出**（`canPop: false`）
6. 设置新密码 → 提示成功 → 进主页 → **不被踢下线**（验证新 token 已替换）
7. 主页正常收发消息、拉会话列表（确认新 token 生效）
8. 个人中心 → 修改密码 → 旧密码错误提示"当前密码错误"；旧密码正确则修改成功
9. 切三种语言各看一遍设置密码页，文案不能出现 key 原文（如 `set_password_title`）

- [ ] **Step 7: 提交**

```bash
cd /Users/you/Documents/work/Github/private-chat-app
git add frontend/lib/ui/screens/auth/set_password_screen.dart \
        frontend/lib/main.dart \
        frontend/lib/ui/screens/profile/profile_screen.dart
git commit -m "feat(frontend): 强制设置密码页 + 修改密码入口"
```

---

## Task 7: 端到端验证与上线准备

**Files:**
- Modify: `docs/password-auth-spec.md`（勾掉验证项 / 记录实测结果，如有偏差同步修正）
- Modify: `API.md`（补新端点与变更）

- [ ] **Step 1: 后端回归测试**

```bash
cd backend && go build ./... && go test ./... 2>&1 | grep -v "no test files"
```

预期：全部 PASS。

- [ ] **Step 2: 老 token 兼容性终检（最容易出事的一项）**

```bash
mysql -u root -p secure_chat -e \
  "SELECT id, phone_number, token_version FROM users WHERE token_version != 0 LIMIT 5;"
```

对一个 `token_version = 0` 且**改动前就已签发过 token** 的账号，用那个老 token 请求：

```bash
curl -s http://localhost:8080/api/v1/auth/profile -H "Authorization: Bearer <老token>"
```

预期：`code == 200`。**失败则说明老用户会被集体踢下线，禁止上线。**

- [ ] **Step 3: 跑完 spec §12 的全部用例**

按 [password-auth-spec.md](password-auth-spec.md) §12.1（curl 14 条）、§12.2（老用户兼容 6 条）、§12.3（前端 5 条）、§12.4（管理员改库 3 条）逐条执行，记录实际结果。

任何一条与预期不符，先修再继续——不要"记下来待办"。

- [ ] **Step 4: 确认上线开关是关的**

```bash
grep -n "reject_login_without_password" backend/conf/app.example.conf
```

预期：值为 `false`。部署机的 `conf/app.conf` 也必须是 `false`。

**这是本次上线最关键的一条**：先发客户端让老用户设置密码，等设置率达标后再改成 `true`。反了会把没升级的老用户锁在门外。

- [ ] **Step 5: 更新 API 文档**

`API.md` 补充：

- `POST /api/v1/auth/verify-sms` 新增必填 `password`
- `POST /api/v1/auth/login` 新增 `password`，响应新增 `has_password`
- `POST /api/v1/auth/password` 新端点（需 token，三合一：设置/修改）
- `GET /api/v1/auth/profile` 响应新增 `has_password`
- 错误码 2701–2704

格式跟 `API.md` 现有条目保持一致。

- [ ] **Step 6: 记录老用户设置率监控 SQL**

在 `docs/password-auth-spec.md` §7.3 已有该 SQL，上线后定期执行：

```sql
SELECT COUNT(*) AS total,
       SUM(password_hash IS NOT NULL) AS with_password
FROM users WHERE deleted_at IS NULL;
```

- [ ] **Step 7: 提交**

```bash
cd /Users/you/Documents/work/Github/private-chat-app
git add API.md docs/password-auth-spec.md
git commit -m "docs: 补登录密码相关 API 文档与实测记录"
```

- [ ] **Step 8: 业务逻辑 Code Review**

本次改动涉及认证与数据处理，按项目规范必须走 review：调用 `superpowers:requesting-code-review` skill，重点看：

- 老 token 兼容性（`tv` 缺失 → 0）
- 密码是否会出现在任何日志里
- `token_version` 缓存失效时机（`SetUserPassword` 里是否一定调用了 `InvalidateUserTokenVersionCache`）
- 登录失败路径是否泄露"手机号是否已注册"
- refresh-token 端点的 `tv` 校验是否真的加上了

修完 Critical / Important 问题再收尾。
