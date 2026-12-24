// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package adminauth

import (
	"net/netip"
	"os"
	"path/filepath"
	"testing"

	"secure-chat/utils"
	"secure-chat/utils/testenv"

	"secure-chat/pkg/redis"

	"github.com/beego/beego/v2/server/web"
)

const testPassword = "Admin-unit-pass-1"

// loadConfig 用真实的配置文件格式加载
func loadConfig(t *testing.T, allowed, hash string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "app.conf")
	if err := os.WriteFile(path, []byte("[admin]\nallowed_ips = \""+allowed+"\"\npassword_hash = \""+hash+"\"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	originalConfig, originalBConfig := web.AppConfig, *web.BConfig
	t.Cleanup(func() {
		web.AppConfig = originalConfig
		current.Store(nil)
	})
	err := web.LoadAppConfig("ini", path)
	*web.BConfig = originalBConfig
	if err != nil {
		t.Fatal(err)
	}
	Load()
}

func testHash(t *testing.T) string {
	t.Helper()
	hash, err := utils.HashPassword(testPassword)
	if err != nil {
		t.Fatal(err)
	}
	return hash
}

func TestAllowed(t *testing.T) {
	current.Store(nil)
	if Allowed(netip.MustParseAddr("203.0.113.7")) {
		t.Error("没有加载配置时应当关闭")
	}
	hash := testHash(t)
	list := "203.0.113.7, 198.51.100.0/24,2001:db8:1::/64, ::ffff:192.0.2.9, 坏的, 1.2.3.4/99, 0.0.0.0/0, ::/0,"
	loadConfig(t, list, hash)
	if n := len(current.Load().allowed); n != 4 {
		t.Errorf("有效的有 %d 项, want 4", n)
	}
	for ip, want := range map[string]bool{
		"203.0.113.7": true, "::ffff:203.0.113.7": true, "203.0.113.8": false, "198.51.100.255": true, "198.51.101.0": false,
		"2001:db8:1::ffff": true, "2001:db8:1:1::1": false, "192.0.2.9": true, "127.0.0.1": false, "::1": false,
	} {
		if got := Allowed(netip.MustParseAddr(ip)); got != want {
			t.Errorf("%s got %v, want %v", ip, got, want)
		}
	}
	for name, c := range map[string][2]string{"名单为空": {"", hash}, "没有密码": {list, ""}, "填了明文密码": {list, testPassword}} {
		loadConfig(t, c[0], c[1])
		if Allowed(netip.MustParseAddr("203.0.113.7")) {
			t.Errorf("%s时应当关闭", name)
		}
	}
}

func setupRedis(t *testing.T) {
	t.Helper()
	addr := os.Getenv("TEST_REDIS_ADDR")
	if addr == "" {
		t.Skip("未设置 TEST_REDIS_ADDR，跳过")
	}
	epochKey, failureKey = "admin:unit:epoch", "admin:unit:failures"
	redis.Init(&redis.Opt{AliasName: "default", Addrs: []string{addr}, DB: testenv.RedisDB(), PoolSize: 5})
	clear := func() { _, _ = redis.RDB().Del(failureKey); _, _ = redis.RDB().Del(epochKey) }
	clear()
	t.Cleanup(clear)
}

func TestCheckPassword_Lock(t *testing.T) {
	setupRedis(t)
	loadConfig(t, "203.0.113.7", testHash(t))
	check := func(password string, want PasswordResult) {
		t.Helper()
		if got, err := CheckPassword(password); err != nil || got != want {
			t.Errorf("got %v err=%v, want %v", got, err, want)
		}
	}
	for i := 0; i < maxFailures-1; i++ {
		check("wrong", PasswordWrong)
	}
	check(testPassword, PasswordOK) // 成功后清零
	for i := 0; i < maxFailures; i++ {
		check("wrong", PasswordWrong)
	}
	check(testPassword, PasswordLockedFirst)
	check(testPassword, PasswordLocked)
	if ttl, err := redis.RDB().TTL(failureKey); err != nil || ttl <= 0 || ttl > lockWindow {
		t.Errorf("锁定剩余 %v err=%v", ttl, err)
	}
}

func TestSession(t *testing.T) {
	setupRedis(t)
	hash := testHash(t)
	loadConfig(t, "203.0.113.7", hash)
	newSession := func() string {
		t.Helper()
		token, err := NewSession()
		if err != nil || !TouchSession(token) {
			t.Fatalf("新会话无效: %v", err)
		}
		return token
	}
	a, b := newSession(), newSession()
	if TouchSession("") || TouchSession(a+"x") {
		t.Error("乱写的令牌有效")
	}
	if err := EndSession(a); err != nil || TouchSession(a) || !TouchSession(b) {
		t.Errorf("登出应当只影响自己 err=%v", err)
	}
	if _, err := RevokeAllSessions(); err != nil || TouchSession(b) {
		t.Errorf("退出所有会话后仍有效 err=%v", err)
	}

	b = newSession()
	if _, err := redis.RDB().Del(epochKey); err != nil || TouchSession(b) {
		t.Errorf("批次号丢了应当全部失效 err=%v", err)
	}
	b = newSession()
	loadConfig(t, "203.0.113.7", testHash(t)) // 同一个密码重新生成的哈希也不同
	if TouchSession(b) {
		t.Error("换了密码哈希，旧会话应当失效")
	}
}
