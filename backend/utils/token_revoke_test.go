// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package utils

import (
	"context"
	"errors"
	"net"
	"os"
	"testing"
	"time"

	"secure-chat/pkg/redis"

	"secure-chat/utils/testenv"

	"github.com/golang-jwt/jwt/v4"
)

// 登出作废凭据的测试。
//
// 这条链路的状态全在 Redis 里（黑名单 key），MySQL 一个字段都不碰，
// 所以这里不连 MariaDB；要跑真实 Redis 的用例需要 TEST_REDIS_ADDR：
//
//	TEST_REDIS_ADDR=127.0.0.1:6379 go test ./utils/ -run TestRevoke -v
//
// 未设置时这些用例跳过（CI 无 Redis 时不红）。"Redis 不可用"那组用例不需要
// 真实 Redis：用一个拨号永远失败的客户端模拟，所以任何环境都会跑。

// testRedisDB 测试专用的 Redis 逻辑库号。
// 线上 / 本地 app.conf 用的是 DB 0，这里刻意换一个库，避免测试写的 key
// 和本机正在跑的服务撞上。即便如此也只写/删本用例自己生成的 key，绝不 FLUSH。
var testRedisDB = testenv.RedisDB()

var errRedisDownInTest = errors.New("test: redis 不可用")

// useRealRedis 把 default 客户端指向真实 Redis。
// 每个用例开头都调一次，不依赖上一个用例留下的连接状态（有的用例会故意把它换成坏的）。
func useRealRedis(t *testing.T) {
	t.Helper()
	addr := os.Getenv("TEST_REDIS_ADDR")
	if addr == "" {
		t.Skip("未设置 TEST_REDIS_ADDR，跳过需要真实 Redis 的登出作废测试")
	}
	redis.Init(&redis.Opt{
		AliasName: "default",
		Addrs:     []string{addr},
		DB:        testRedisDB,
		PoolSize:  2,
	})
	if _, err := redis.RDB().Exists("probe:revoke-test"); err != nil {
		t.Skipf("TEST_REDIS_ADDR=%s 连不上，跳过: %v", addr, err)
	}
}

// useBrokenRedis 把 default 客户端换成拨号永远失败的客户端，模拟 Redis 挂掉。
// 不需要任何真实服务，与 controllers/api/token_validator_test.go 同一套做法。
func useBrokenRedis(t *testing.T) {
	t.Helper()
	redis.Init(&redis.Opt{
		AliasName: "default",
		Addrs:     []string{"127.0.0.1:6379"},
		PoolSize:  1,
		Dialer: func(ctx context.Context, network, addr string) (net.Conn, error) {
			return nil, errRedisDownInTest
		},
	})
}

// initTestJWTSecret 本包内直接给 jwtSecret 赋值即可，不走环境变量，避免并发用例互相干扰
func initTestJWTSecret(t *testing.T) {
	t.Helper()
	jwtSecret = []byte("test-secret-value-at-least-32-bytes-long!!")
}

// newRevokeTestTokens 签发一对 access / refresh token，并登记清理
func newRevokeTestTokens(t *testing.T, userID int64) (string, string) {
	t.Helper()
	initTestJWTSecret(t)

	access, err := GenerateToken(TokenParams{UserID: userID, DeviceID: "default-device", TokenVersion: 0})
	if err != nil {
		t.Fatalf("签发 access token 失败: %v", err)
	}
	refresh, err := GenerateRefreshToken(TokenParams{UserID: userID, DeviceID: "default-device", TokenVersion: 0})
	if err != nil {
		t.Fatalf("签发 refresh token 失败: %v", err)
	}
	cleanupBlacklistKeys(t, access, refresh)
	return access, refresh
}

// cleanupBlacklistKeys 只删本用例自己造出来的 key（sha256 不会和别的数据撞）
func cleanupBlacklistKeys(t *testing.T, tokens ...string) {
	t.Helper()
	t.Cleanup(func() {
		for _, tok := range tokens {
			if tok == "" {
				continue
			}
			_, _ = redis.RDB().Del(tokenBlacklistKey(tok))
		}
	})
}

// TestRevokeSessionTokens_RevokesBothTokens 本次修复的主场景：
// 登出后 access token 和 refresh token 都不能再用。
//
// refresh token 这一条是关键——改动前只拉黑了 access token，而 refresh token
// 和 access token 签名/结构一致，既能直接当 Bearer token 鉴权，也能走
// /auth/refresh-token 换出全新的 access token（有效期 180 天），于是登出形同虚设。
func TestRevokeSessionTokens_RevokesBothTokens(t *testing.T) {
	useRealRedis(t)
	access, refresh := newRevokeTestTokens(t, 9001)

	if IsTokenBlacklisted(access) || IsTokenBlacklisted(refresh) {
		t.Fatal("前置条件不成立：新签发的 token 不该在黑名单里")
	}

	// 带 Bearer 前缀，与客户端真实请求头一致
	RevokeSessionTokens("Bearer "+access, refresh)

	if !IsTokenBlacklisted(access) {
		t.Fatal("登出后 access token 仍可用（鉴权链会放行）")
	}
	if !IsTokenBlacklisted(refresh) {
		t.Fatal("登出后 refresh token 仍可用：既能直接鉴权，也能换出新的 access token，登出等于没做")
	}
}

// TestRevokeSessionTokens_BlacklistTTLBoundedByTokenLife
// 黑名单 key 的 TTL 必须等于 token 的剩余有效期：短了会提前放行旧 token，
// 没有 TTL 则 key 永久堆积（30 天 / 180 天后 token 本身已失效，没必要再留）。
func TestRevokeSessionTokens_BlacklistTTLBoundedByTokenLife(t *testing.T) {
	useRealRedis(t)
	access, refresh := newRevokeTestTokens(t, 9002)

	RevokeSessionTokens("Bearer "+access, refresh)

	for _, c := range []struct {
		name  string
		token string
		want  time.Duration
	}{
		{"access", access, AccessTokenTTL},
		{"refresh", refresh, RefreshTokenTTL},
	} {
		ttl, err := redis.RDB().TTL(tokenBlacklistKey(c.token))
		if err != nil {
			t.Fatalf("%s token 查 TTL 失败: %v", c.name, err)
		}
		// 允许几秒误差（签发到入库之间有时间流逝）；上界是 token 自身有效期
		if ttl <= 0 || ttl > c.want {
			t.Fatalf("%s token 黑名单 TTL 应在 (0, %s] 内, got %s", c.name, c.want, ttl)
		}
		if c.want-ttl > time.Minute {
			t.Fatalf("%s token 黑名单 TTL 比 token 剩余有效期短太多（会提前放行旧 token）: ttl=%s want≈%s",
				c.name, ttl, c.want)
		}
	}
}

// TestRevokeSessionTokens_OtherDeviceUntouched 登出只影响发起登出的这台设备。
// 同一个用户在另一台设备上持有的是另一对 token 串（iat 不同），不能被牵连——
// 这正是这里不用 users.token_version 自增的原因：那会把该用户所有设备一起踢下线。
func TestRevokeSessionTokens_OtherDeviceUntouched(t *testing.T) {
	useRealRedis(t)
	const userID int64 = 9003

	phoneAccess, phoneRefresh := newRevokeTestTokens(t, userID)
	// JWT 的 iat/exp 只到秒，同一秒内签发的两个 token 字节完全相同。
	// 真实场景里两台设备不会同秒登录；这里等过一秒，确保拿到的是不同的 token 串。
	time.Sleep(1100 * time.Millisecond)
	padAccess, padRefresh := newRevokeTestTokens(t, userID)

	if phoneAccess == padAccess || phoneRefresh == padRefresh {
		t.Fatal("两台设备的 token 串应不同，否则本用例无意义")
	}

	RevokeSessionTokens("Bearer "+phoneAccess, phoneRefresh)

	if !IsTokenBlacklisted(phoneAccess) || !IsTokenBlacklisted(phoneRefresh) {
		t.Fatal("发起登出的设备的两个 token 都应失效")
	}
	if IsTokenBlacklisted(padAccess) {
		t.Fatal("另一台设备的 access token 被误作废了")
	}
	if IsTokenBlacklisted(padRefresh) {
		t.Fatal("另一台设备的 refresh token 被误作废了")
	}
}

// TestRevokeSessionTokens_Idempotent 同一个 token 重复登出：不报错、不 panic，
// 仍在黑名单里。客户端连点登出、或重试请求都会走到这里。
func TestRevokeSessionTokens_Idempotent(t *testing.T) {
	useRealRedis(t)
	access, refresh := newRevokeTestTokens(t, 9004)

	RevokeSessionTokens("Bearer "+access, refresh)
	first, err := redis.RDB().TTL(tokenBlacklistKey(access))
	if err != nil {
		t.Fatalf("查 TTL 失败: %v", err)
	}

	RevokeSessionTokens("Bearer "+access, refresh)

	if !IsTokenBlacklisted(access) || !IsTokenBlacklisted(refresh) {
		t.Fatal("重复登出后 token 仍应在黑名单里")
	}
	second, err := redis.RDB().TTL(tokenBlacklistKey(access))
	if err != nil {
		t.Fatalf("查 TTL 失败: %v", err)
	}
	// 重写同一个 key 时 TTL 按剩余有效期重算，只会相等或略小，绝不能被清成永不过期
	if second <= 0 || second > first {
		t.Fatalf("重复登出不该让 TTL 变长或清零: first=%s second=%s", first, second)
	}
}

// TestRevokeSessionTokens_ExpiredAccessStillRevokesRefresh
// access token 过期（30 天）但 refresh token 还活着（180 天）时，必须仍能作废 refresh token。
// 这是最该堵的场景：此时 refresh token 是唯一还有效的凭据。
// 也是 /auth/logout 不放进鉴权链的原因——否则 Prepare() 会先用过期的 access token 判 2201，
// 请求根本到不了 Logout()，refresh token 永远作废不掉。
func TestRevokeSessionTokens_ExpiredAccessStillRevokesRefresh(t *testing.T) {
	useRealRedis(t)
	initTestJWTSecret(t)

	expiredAccess := signTokenWithLifetime(t, 9005, -time.Hour) // 1 小时前就过期了
	refresh, err := GenerateRefreshToken(TokenParams{UserID: 9005, DeviceID: "default-device", TokenVersion: 0})
	if err != nil {
		t.Fatalf("签发 refresh token 失败: %v", err)
	}
	cleanupBlacklistKeys(t, expiredAccess, refresh)

	RevokeSessionTokens("Bearer "+expiredAccess, refresh)

	if !IsTokenBlacklisted(refresh) {
		t.Fatal("access token 过期时也必须能作废 refresh token，否则登出后仍能换出新 token")
	}
	// 过期的 access token 不该写进黑名单：它本来就过不了鉴权，白占一条 key
	if IsTokenBlacklisted(expiredAccess) {
		t.Fatal("已过期的 access token 不该写进黑名单")
	}
}

// TestRevokeSessionTokens_StaleRefreshFromOtherAccountAlsoRevoked
// 客户端送上来的 refresh token 属于另一个账号时（换账号后本地残留上一个账号的 token），
// 一样要作废，不能留一个仍然有效的凭据在那台设备上。
//
// 这里刻意不做"两个 token 必须同账号"的校验：登出端点不鉴权，省掉 Authorization 头
// 就能绕过那种校验，它挡不住任何人；而它会漏作废这种真正该作废的残留凭据。
func TestRevokeSessionTokens_StaleRefreshFromOtherAccountAlsoRevoked(t *testing.T) {
	useRealRedis(t)
	initTestJWTSecret(t)

	myAccess, err := GenerateToken(TokenParams{UserID: 9006, DeviceID: "default-device", TokenVersion: 0})
	if err != nil {
		t.Fatalf("签发 access token 失败: %v", err)
	}
	staleRefresh, err := GenerateRefreshToken(TokenParams{UserID: 9007, DeviceID: "default-device", TokenVersion: 0})
	if err != nil {
		t.Fatalf("签发残留 refresh token 失败: %v", err)
	}
	cleanupBlacklistKeys(t, myAccess, staleRefresh)

	RevokeSessionTokens("Bearer "+myAccess, staleRefresh)

	if !IsTokenBlacklisted(myAccess) {
		t.Fatal("自己的 access token 应被作废")
	}
	if !IsTokenBlacklisted(staleRefresh) {
		t.Fatal("残留的 refresh token 也应被作废，否则那台设备上留着一个 180 天有效的凭据")
	}
}

// TestRevokeSessionTokens_OldClientWithoutRefreshToken 老客户端兼容：
// App Store 历史版本 / Shorebird 热更旧包不带 refresh_token（后端收到空串），
// 此时只作废 access token，不能报错、不能 panic。
func TestRevokeSessionTokens_OldClientWithoutRefreshToken(t *testing.T) {
	useRealRedis(t)
	access, _ := newRevokeTestTokens(t, 9008)

	RevokeSessionTokens("Bearer "+access, "")

	if !IsTokenBlacklisted(access) {
		t.Fatal("不带 refresh_token 时 access token 仍应被作废")
	}
}

// TestRevokeToken_NoopsWithoutTouchingRedis 这几类入参属于"无需作废"：
// token 本身就过不了鉴权，拉黑没有意义，线上也不该为它白跑一次 Redis 往返。
// 用一个拨号必败的客户端跑，顺带盖住"Redis 不可用时不 panic"。
func TestRevokeToken_NoopsWithoutTouchingRedis(t *testing.T) {
	useBrokenRedis(t)
	initTestJWTSecret(t)

	valid, err := GenerateToken(TokenParams{UserID: 9009, DeviceID: "default-device", TokenVersion: 0})
	if err != nil {
		t.Fatalf("签发 token 失败: %v", err)
	}

	for _, c := range []struct {
		name  string
		token string
	}{
		{"空串（老客户端不带 refresh_token）", ""},
		{"纯空白", "   "},
		{"签名非法", "aaa.bbb.ccc"},
		{"已过期", signTokenWithLifetime(t, 9009, -time.Minute)},
	} {
		RevokeToken("test", c.token) // 不该 panic，也不该把它写进黑名单
		if IsTokenBlacklisted(c.token) {
			t.Errorf("%s：不该进黑名单", c.name)
		}
	}

	// 合法 token 走到了 Redis 那一步：写失败只打日志，不 panic
	RevokeToken("test", valid)
}

// TestRevokeSessionTokens_RedisDownDoesNotFail Redis 不可用时的降级行为：
// 作废写不进去，但函数必须正常返回、不 panic，登出流程继续走完。
//
// RevokeSessionTokens 没有返回值，Logout() 里也就没有失败分支——"登出不会失败"
// 是结构上的保证，不靠调用方判断返回值。代价是旧 token 会一直有效到自然过期，
// 所以 RevokeToken 在这种情况下打 Error 日志便于告警。
func TestRevokeSessionTokens_RedisDownDoesNotFail(t *testing.T) {
	useBrokenRedis(t)
	initTestJWTSecret(t)

	access, err := GenerateToken(TokenParams{UserID: 9010, DeviceID: "default-device", TokenVersion: 0})
	if err != nil {
		t.Fatalf("签发 access token 失败: %v", err)
	}
	refresh, err := GenerateRefreshToken(TokenParams{UserID: 9010, DeviceID: "default-device", TokenVersion: 0})
	if err != nil {
		t.Fatalf("签发 refresh token 失败: %v", err)
	}

	defer func() {
		if r := recover(); r != nil {
			t.Fatalf("Redis 不可用时 panic 了，登出会变成 500: %v", r)
		}
	}()
	RevokeSessionTokens("Bearer "+access, refresh)

	// 查询侧同样保守：Redis 故障时放行，不能把正常已登录用户全挡在门外
	if IsTokenBlacklisted(access) {
		t.Fatal("Redis 故障时黑名单查询应保守放行")
	}
}

// signTokenWithLifetime 签发一个相对现在 offset 有效期的 access token。
// offset 为负即已过期，用于构造"过期 token"场景（GenerateToken 固定 30 天，造不出来）。
func signTokenWithLifetime(t *testing.T, userID int64, offset time.Duration) string {
	t.Helper()
	initTestJWTSecret(t)

	claims := &Claims{
		UserID:   userID,
		DeviceID: "default-device",
		RegisteredClaims: jwt.RegisteredClaims{
			ExpiresAt: jwt.NewNumericDate(time.Now().Add(offset)),
			IssuedAt:  jwt.NewNumericDate(time.Now().Add(offset - time.Hour)),
		},
	}
	token, err := jwt.NewWithClaims(jwt.SigningMethodHS256, claims).SignedString(jwtSecret)
	if err != nil {
		t.Fatalf("签发自定义有效期 token 失败: %v", err)
	}
	return token
}
