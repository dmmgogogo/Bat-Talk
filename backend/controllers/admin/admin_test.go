// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package admin

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"secure-chat/controllers/api"
	"secure-chat/dto"
	"secure-chat/models/admin"
	"secure-chat/services/adminauth"
	"secure-chat/services/ratelimit"
	"secure-chat/utils"
	"secure-chat/utils/testenv"

	"secure-chat/pkg/redis"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/server/web"
	_ "github.com/go-sql-driver/mysql"
)

// 管理后台的接口级测试（需真实 MySQL 和 Redis，未设置环境变量则跳过）。

const (
	testPassword = "Admin-test-pass-1"
	testHost     = "chat.example.com"
	allowedIP    = "203.0.113.7"
)

var dbRegistered bool

func setup(t *testing.T, allowed string) (orm.Ormer, http.Handler) {
	t.Helper()
	dsn, addr := os.Getenv("TEST_MYSQL_DSN"), os.Getenv("TEST_REDIS_ADDR")
	if dsn == "" || addr == "" {
		t.Skip("未设置 TEST_MYSQL_DSN / TEST_REDIS_ADDR，跳过接口集成测试")
	}
	if !dbRegistered {
		if err := orm.RegisterDataBase("default", "mysql", dsn); err != nil {
			t.Fatal(err)
		}
		dbRegistered = true
	}
	redis.Init(&redis.Opt{AliasName: "default", Addrs: []string{addr}, DB: testenv.RedisDB(), PoolSize: 5})

	hash, err := utils.HashPassword(testPassword)
	if err != nil {
		t.Fatal(err)
	}
	// 用真实的配置文件格式，顺便验证哈希里的 $ 不会被当成变量
	path := filepath.Join(t.TempDir(), "app.conf")
	text := "jwt_secret = 0123456789abcdef0123456789abcdef\n[admin]\nallowed_ips = \"" + allowed + "\"\npassword_hash = \"" + hash + "\"\n" +
		"[upgrade]\nforce = false\nmin_ios_version = \"1.0.0+1\"\n"
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	originalConfig, originalBConfig := web.AppConfig, *web.BConfig
	t.Cleanup(func() {
		web.AppConfig = originalConfig
		adminauth.Load()
	})
	err = web.LoadAppConfig("ini", path)
	*web.BConfig = originalBConfig
	if err != nil {
		t.Fatal(err)
	}
	utils.InitJWTSecret()
	adminauth.Load()

	o := orm.NewOrm()
	stmts := []string{
		"DROP TABLE IF EXISTS users, devices, messages, group_messages, admin_upgrade_settings, admin_audit_logs",
		`CREATE TABLE users (
			id BIGINT PRIMARY KEY AUTO_INCREMENT, phone_number VARCHAR(20) NOT NULL, username VARCHAR(50) NOT NULL,
			nickname VARCHAR(100), emoji_status VARCHAR(32), avatar_url VARCHAR(500), public_key LONGTEXT,
			created_at DATETIME NOT NULL, updated_at DATETIME NOT NULL, last_login_at DATETIME, is_active TINYINT(1) NOT NULL DEFAULT 1,
			vip INT NOT NULL DEFAULT 0, support_total_amount DECIMAL(12,2) NOT NULL DEFAULT 0, support_level INT NOT NULL DEFAULT 0,
			notification_preview TINYINT(1) NOT NULL DEFAULT 1, deleted_at DATETIME,
			password_hash VARCHAR(255), password_set_at DATETIME, token_version INT NOT NULL DEFAULT 0,
			banned_at DATETIME, ban_base_tv INT, must_change_password TINYINT(1) NOT NULL DEFAULT 0, temp_password_expires_at DATETIME) ENGINE=InnoDB`,
		`CREATE TABLE devices (id BIGINT PRIMARY KEY AUTO_INCREMENT, user_id BIGINT NOT NULL, install_id CHAR(32), is_active TINYINT(1) NOT NULL DEFAULT 1,
			push_token VARCHAR(500), voip_token VARCHAR(200) NOT NULL DEFAULT '', call_push TINYINT NOT NULL DEFAULT 0, updated_at DATETIME) ENGINE=InnoDB`,
		`CREATE TABLE messages (id BIGINT PRIMARY KEY AUTO_INCREMENT, message_type VARCHAR(20) NOT NULL, created_at DATETIME NOT NULL) ENGINE=InnoDB`,
		`CREATE TABLE group_messages (id BIGINT PRIMARY KEY AUTO_INCREMENT, sent_at DATETIME NOT NULL) ENGINE=InnoDB`,
		`INSERT INTO users (id, phone_number, username, created_at, updated_at, password_hash) VALUES
			(1, '+6590000001', 'alice_1', NOW(), NOW(), 'x'), (2, '6590000002', 'aliceX2', NOW(), NOW(), NULL), (3, '+8613900000003', 'bob_333', NOW(), NOW(), 'x')`,
		`INSERT INTO users (id, phone_number, username, created_at, updated_at, deleted_at) VALUES (4, 'deleted_4', 'alice_gone', NOW(), NOW(), NOW())`,
		`INSERT INTO devices (user_id, push_token, voip_token, is_active) VALUES (1, 'SECRET-PUSH', 'SECRET-VOIP', 1), (1, '', '', 0)`,
		`INSERT INTO messages (message_type, created_at) VALUES ('1', NOW()), ('10', NOW()), ('1', NOW() - INTERVAL 2 DAY)`,
		`INSERT INTO group_messages (sent_at) VALUES (NOW()), (NOW() - INTERVAL 2 DAY)`,
	}
	// 后台自己的表直接用迁移脚本里的建表语句
	migration, err := os.ReadFile("../../database/migrations/025_admin_console.sql")
	if err != nil {
		t.Fatal(err)
	}
	creates := regexp.MustCompile(`(?s)CREATE TABLE IF NOT EXISTS.*?;`).FindAllString(string(migration), -1)
	if len(creates) != 2 {
		t.Fatalf("迁移里应有 2 张表，找到 %d", len(creates))
	}
	for _, s := range append(stmts, creates...) {
		if _, err := o.Raw(s).Exec(); err != nil {
			t.Fatalf("%v\nSQL: %s", err, s)
		}
	}
	if err := admin.LoadUpgradeSettings(); err != nil {
		t.Fatal(err)
	}
	loginLimiter = ratelimit.New(1000, time.Minute)
	limitedAudit = ratelimit.New(1, time.Minute)
	clearFailures := func() { _, _ = redis.RDB().Del("admin:failures") }
	clearFailures()
	t.Cleanup(clearFailures)

	cfg := *web.BConfig
	cfg.CopyRequestBody = true
	h := web.NewControllerRegisterWithCfg(&cfg)
	for path, r := range map[string]struct {
		c web.ControllerInterface
		m string
	}{
		"/admin": {&PageController{}, "get:Index"}, "/admin/app.js": {&PageController{}, "get:JS"},
		"/admin/api/login": {&AuthController{}, "post:Login"}, "/admin/api/logout": {&AuthController{}, "post:Logout"},
		"/admin/api/logout-all":    {&LogoutAllController{}, "post:LogoutAll"},
		"/admin/api/overview":      {&SystemController{}, "get:Overview"},
		"/admin/api/upgrade":       {&SystemController{}, "get:GetUpgrade;post:SaveUpgrade"},
		"/admin/api/audit":         {&SystemController{}, "get:AuditLogs"},
		"/admin/api/users":         {&UserController{}, "get:Search"},
		"/admin/api/users/:id":     {&UserController{}, "get:Detail"},
		"/admin/api/users/:id/ban": {&UserController{}, "post:Ban"}, "/admin/api/users/:id/unban": {&UserController{}, "post:Unban"},
		"/admin/api/users/:id/reset-password": {&UserController{}, "post:ResetPassword"},
		"/api/health":                         {&api.DefaultController{}, "get:Get"},
	} {
		h.Add(path, r.c, web.WithRouterMethods(r.c, r.m))
	}
	return o, h
}

type request struct {
	method, path, body, cookie string
	peer                       string            // 默认来自本机的 nginx
	headers                    map[string]string // 覆盖默认值，空串表示不带
}

// do 默认模拟 nginx 转来的、名单内的同源请求
func do(h http.Handler, q request) *httptest.ResponseRecorder {
	r := httptest.NewRequest(q.method, q.path, strings.NewReader(q.body))
	r.Host, r.RemoteAddr = testHost, "127.0.0.1:5555"
	if q.peer != "" {
		r.RemoteAddr = q.peer
	}
	headers := map[string]string{"X-Real-IP": allowedIP, "X-Forwarded-For": allowedIP}
	if q.method != http.MethodGet {
		headers["Origin"], headers[csrfHeader] = "https://"+testHost, "1"
	}
	for k, v := range q.headers {
		headers[k] = v
	}
	for k, v := range headers {
		if v != "" {
			r.Header.Set(k, v)
		}
	}
	if q.cookie != "" {
		r.AddCookie(&http.Cookie{Name: sessionCookie, Value: q.cookie})
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

func want(t *testing.T, name string, w *httptest.ResponseRecorder, status int, code int64) map[string]interface{} {
	t.Helper()
	var resp struct {
		Code int64                  `json:"code"`
		Data map[string]interface{} `json:"data"`
	}
	_ = json.Unmarshal(w.Body.Bytes(), &resp)
	if w.Code != status || resp.Code != code {
		t.Errorf("%s: HTTP %d 业务码 %d, want %d %d; body=%s", name, w.Code, resp.Code, status, code, w.Body.String())
	}
	return resp.Data
}

func mustLogin(t *testing.T, h http.Handler) string {
	t.Helper()
	w := do(h, request{method: "POST", path: "/admin/api/login", body: `{"password":"` + testPassword + `"}`})
	want(t, "登录", w, 200, 200)
	for _, c := range w.Result().Cookies() {
		if c.Name == sessionCookie {
			if !c.HttpOnly || !c.Secure || c.SameSite != http.SameSiteStrictMode || c.Path != "/admin" {
				t.Errorf("Cookie 属性不对: %+v", c)
			}
			return c.Value
		}
	}
	t.Fatal("没有会话 Cookie")
	return ""
}

// TestAccessList 名单外的来源看到的必须与不存在的路径完全一样
func TestAccessList(t *testing.T) {
	_, h := setup(t, allowedIP+", 127.0.0.1, 2001:db8:1::/64, 198.51.100.0/24, 坏的, 0.0.0.0/0, ::/0")
	xff := func(real, forwarded string) map[string]string {
		return map[string]string{"X-Real-IP": real, "X-Forwarded-For": forwarded}
	}
	for _, c := range []struct {
		name    string
		peer    string
		headers map[string]string
		ok      bool
	}{
		{"名单内", "", nil, true},
		{"网段内 IPv4", "", xff("198.51.100.200", "198.51.100.200"), true},
		{"网段内 IPv6", "", xff("2001:db8:1::abcd", "2001:db8:1::abcd"), true},
		{"IPv4 映射的 IPv6 写法", "", xff("::ffff:"+allowedIP, "::ffff:"+allowedIP), true},
		{"客户端自带的头在前面，最后一段在名单内", "", xff(allowedIP, "9.9.9.9, "+allowedIP), true},
		{"直接连到后端、地址在名单内", allowedIP + ":4000", xff("", ""), true},
		{"名单外", "", xff("9.9.9.9", "9.9.9.9"), false},
		{"网段外 IPv6", "", xff("2001:db8:2::1", "2001:db8:2::1"), false},
		{"伪造 X-Forwarded-For", "", xff("9.9.9.9", allowedIP+", 9.9.9.9"), false},
		{"伪造 X-Real-IP", "", xff(allowedIP, "9.9.9.9"), false},
		{"请求头乱写", "", xff("", "abc"), false},
		{"直接连到后端并伪造请求头", "9.9.9.9:4000", nil, false},
		{"没有请求头", "", xff("", ""), false},
		{"只有 X-Real-IP", "", xff(allowedIP, ""), false},
		{"只有 X-Forwarded-For", "", xff("", allowedIP), false},
		{"X-Forwarded-For 最后一段是空的", "", xff(allowedIP, allowedIP+","), false},
	} {
		for _, p := range [][2]string{{"GET", "/admin"}, {"GET", "/admin/app.js"}, {"GET", "/admin/api/overview"}, {"POST", "/admin/api/login"}, {"POST", "/admin"}, {"PUT", "/admin/api/users"}} {
			got := do(h, request{method: p[0], path: p[1], peer: c.peer, headers: c.headers})
			missing := do(h, request{method: p[0], path: "/no-such-path", peer: c.peer, headers: c.headers})
			same := got.Code == missing.Code && got.Body.String() == missing.Body.String() && len(got.Header()) == len(missing.Header())
			for k := range missing.Header() {
				same = same && got.Header().Get(k) == missing.Header().Get(k)
			}
			if missing.Code != 404 {
				t.Fatalf("不存在的路径返回 %d", missing.Code)
			}
			if !c.ok && !same {
				t.Errorf("%s %v: 与不存在的路径不同, HTTP %d %v", c.name, p, got.Code, got.Header())
			}
			if c.ok && p[0] == "GET" && got.Code == 404 {
				t.Errorf("%s %v: 应当放行", c.name, p)
			}
		}
	}
}

func TestAccessList_EmptyClosesConsole(t *testing.T) {
	_, h := setup(t, "")
	if w := do(h, request{method: "GET", path: "/admin"}); w.Code != 404 {
		t.Errorf("名单为空时 HTTP %d, want 404", w.Code)
	}
}

func TestSessionAndCSRF(t *testing.T) {
	o, h := setup(t, allowedIP)
	want(t, "没有会话", do(h, request{method: "GET", path: "/admin/api/overview"}), 401, 401)
	want(t, "乱写的会话", do(h, request{method: "GET", path: "/admin/api/overview", cookie: "abc"}), 401, 401)

	userToken, err := utils.GenerateToken(utils.TokenParams{UserID: 1, DeviceID: utils.DefaultDeviceID})
	if err != nil {
		t.Fatal(err)
	}
	want(t, "用户 token 放在请求头", do(h, request{method: "GET", path: "/admin/api/overview", headers: map[string]string{"Authorization": "Bearer " + userToken}}), 401, 401)
	want(t, "用户 token 放在 Cookie", do(h, request{method: "GET", path: "/admin/api/overview", cookie: userToken}), 401, 401)

	cookie := mustLogin(t, h)
	data := want(t, "概况", do(h, request{method: "GET", path: "/admin/api/overview", cookie: cookie}), 200, 200)
	if data["total_users"] != 3.0 || data["messages_today"] != 2.0 || data["calls_today"] != 1.0 {
		t.Errorf("概况数量不对: %v", data)
	}
	if _, err := utils.ParseToken(cookie); err == nil {
		t.Error("后台会话不能当用户 token 用")
	}

	for name, headers := range map[string]map[string]string{
		"别的网站":               {"Origin": "https://evil.example"},
		"没有 Origin":          {"Origin": ""},
		"协议不同":               {"Origin": "http://" + testHost},
		"nginx 传来的协议是 http":  {"X-Forwarded-Proto": "http"},
		"端口不同":               {"Origin": "https://" + testHost + ":8443"},
		"Origin 为 null":      {"Origin": "null"},
		"没有自定义请求头":           {csrfHeader: ""},
		"Sec-Fetch-Site 不同源": {"Sec-Fetch-Site": "same-site"},
	} {
		for _, path := range []string{"/admin/api/users/1/unban", "/admin/api/login", "/admin/api/upgrade", "/admin/api/logout", "/admin/api/logout-all"} {
			want(t, name+" "+path, do(h, request{method: "POST", path: path, body: `{"confirm":true}`, cookie: cookie, headers: headers}), 403, 403)
		}
	}

	// 空闲过期和最长时间
	keys, err := redis.RDB().Keys("admin:session:*")
	if err != nil || len(keys) == 0 {
		t.Fatalf("Redis 里没有会话: %v", err)
	}
	for _, k := range keys {
		if strings.Contains(k, cookie) {
			t.Error("Redis 里不应存令牌原文")
		}
		if ttl, _ := redis.RDB().TTL(k); ttl <= 0 || ttl > adminauth.SessionIdle {
			t.Errorf("会话剩余时间 %v", ttl)
		}
		v, _ := redis.RDB().Get(k)
		_, rest, _ := strings.Cut(v, ":")
		old := time.Now().Add(-adminauth.SessionMax - time.Second).Unix()
		if err := redis.RDB().Set(k, jsonInt(old)+":"+rest, time.Minute); err != nil {
			t.Fatal(err)
		}
	}
	want(t, "超过 12 小时", do(h, request{method: "GET", path: "/admin/api/overview", cookie: cookie}), 401, 401)

	cookie = mustLogin(t, h)
	want(t, "退出", do(h, request{method: "POST", path: "/admin/api/logout", cookie: cookie}), 200, 200)
	want(t, "退出后", do(h, request{method: "GET", path: "/admin/api/overview", cookie: cookie}), 401, 401)

	var n int
	if err := o.Raw(`SELECT COUNT(*) FROM admin_audit_logs WHERE action IN ('login_success','logout')`).QueryRow(&n); err != nil || n != 3 {
		t.Errorf("登录和退出的记录有 %d 条, want 3, err=%v", n, err)
	}
}

func jsonInt(n int64) string { b, _ := json.Marshal(n); return string(b) }

func TestLoginLockout(t *testing.T) {
	o, h := setup(t, allowedIP)
	cookie := mustLogin(t, h)
	// 登录和高危操作的确认合并计数
	for i := 0; i < 3; i++ {
		want(t, "密码错误", do(h, request{method: "POST", path: "/admin/api/login", body: `{"password":"wrong"}`}), 401, 2702)
	}
	for i := 0; i < 2; i++ {
		want(t, "确认时密码错误", do(h, request{method: "POST", path: "/admin/api/users/1/ban", body: `{"confirm":true,"admin_password":"wrong"}`, cookie: cookie}), 403, 2702)
	}
	want(t, "锁定后密码正确也不行", do(h, request{method: "POST", path: "/admin/api/login", body: `{"password":"` + testPassword + `"}`}), 429, 2105)
	want(t, "锁定后不能封禁", do(h, request{method: "POST", path: "/admin/api/users/1/ban", body: `{"confirm":true,"admin_password":"` + testPassword + `"}`, cookie: cookie}), 429, 2105)
	var n int
	if err := o.Raw(`SELECT COUNT(*) FROM admin_audit_logs WHERE action IN ('login_failed','confirm_failed')`).QueryRow(&n); err != nil || n != 6 {
		t.Errorf("失败记录 %d 条, want 6（锁定期间只记第一条）, err=%v", n, err)
	}
}

func TestUsers(t *testing.T) {
	o, h := setup(t, allowedIP)
	cookie := mustLogin(t, h)
	get := func(path string) *httptest.ResponseRecorder {
		return do(h, request{method: "GET", path: path, cookie: cookie})
	}
	post := func(path, body string) *httptest.ResponseRecorder {
		return do(h, request{method: "POST", path: path, body: body, cookie: cookie})
	}
	for q, n := range map[string]int{
		"alice": 2, "alice_": 1, "%25": 0, "bob_333": 1, "%2B659000": 2, "65+9000+0002": 1, "139": 0, "86139": 1, "deleted": 0, "'%20OR%201=1": 0,
	} {
		data := want(t, "查找 "+q, get("/admin/api/users?q="+q), 200, 200)
		if users, _ := data["users"].([]interface{}); len(users) != n {
			t.Errorf("查找 %s 得到 %d 个, want %d", q, len(users), n)
		}
	}
	want(t, "空关键词", get("/admin/api/users?q="), 400, 400)
	list, detail := get("/admin/api/users?q=alice_").Body.String(), get("/admin/api/users/1").Body.String()
	if strings.Contains(list, "6590000001") || !strings.Contains(detail, "+6590000001") {
		t.Errorf("列表要打码、详情要完整\n%s\n%s", list, detail)
	}
	if strings.Contains(list+detail, "SECRET") || strings.Contains(list+detail, "hash") {
		t.Error("响应里有敏感字段")
	}
	want(t, "已注销", get("/admin/api/users/4"), 404, 2001)
	want(t, "编号不对", get("/admin/api/users/abc"), 400, 400)

	ok := `{"confirm":true,"admin_password":"` + testPassword + `"}`
	want(t, "没有确认", post("/admin/api/users/1/ban", `{"admin_password":"`+testPassword+`"}`), 400, 400)
	want(t, "没有填密码", post("/admin/api/users/1/ban", `{"confirm":true}`), 400, 400)
	want(t, "封禁不存在的用户", post("/admin/api/users/99/ban", ok), 404, 2001)
	want(t, "封禁", post("/admin/api/users/1/ban", ok), 200, 200)
	want(t, "解封没有填密码", post("/admin/api/users/1/unban", `{"confirm":true}`), 400, 400)
	want(t, "重复封禁", post("/admin/api/users/1/ban", ok), 409, 400)
	var tv, tokens int
	if err := o.Raw(`SELECT token_version, (SELECT COUNT(*) FROM devices WHERE push_token <> '' OR voip_token <> '') FROM users WHERE id = 1`).QueryRow(&tv, &tokens); err != nil || tv != 1 || tokens != 0 {
		t.Errorf("token_version=%d 推送凭据=%d err=%v", tv, tokens, err)
	}
	want(t, "解封", post("/admin/api/users/1/unban", ok), 200, 200)

	data := want(t, "重置密码", post("/admin/api/users/1/reset-password", ok), 200, 200)
	password, _ := data["temp_password"].(string)
	var hash string
	if err := o.Raw(`SELECT password_hash FROM users WHERE id = 1 AND must_change_password = 1 AND temp_password_expires_at > NOW() + INTERVAL 71 HOUR`).QueryRow(&hash); err != nil {
		t.Fatal(err)
	}
	if len(password) != tempPasswordLen || strings.ContainsAny(password, "0Oo1lIi") || !utils.VerifyPassword(hash, password) {
		t.Errorf("一次性密码不对，长度 %d", len(password))
	}

	// 记录写不进去时操作不能生效
	if _, err := o.Raw(`RENAME TABLE admin_audit_logs TO admin_audit_logs_off`).Exec(); err != nil {
		t.Fatal(err)
	}
	want(t, "记录失败", post("/admin/api/users/3/unban", ok), 409, 400)
	want(t, "记录失败时重置密码", post("/admin/api/users/3/reset-password", ok), 500, 500)
	if _, err := o.Raw(`RENAME TABLE admin_audit_logs_off TO admin_audit_logs`).Exec(); err != nil {
		t.Fatal(err)
	}
	var n int
	if err := o.Raw(`SELECT COUNT(*) FROM users WHERE id = 3 AND password_hash = 'x' AND token_version = 0`).QueryRow(&n); err != nil || n != 1 {
		t.Errorf("记录写不进去，密码却改了 err=%v", err)
	}

	logs := get("/admin/api/audit").Body.String()
	for _, s := range []string{password, testPassword, hash, "$2a$", "6590000001"} {
		if strings.Contains(logs, s) {
			t.Error("操作记录里有密码、哈希或手机号")
		}
	}
	for _, s := range []string{"ban_user", "unban_user", "reset_password", "user:1 alice_1", allowedIP} {
		if !strings.Contains(logs, s) {
			t.Errorf("操作记录里没有 %s", s)
		}
	}
}

func TestRevokeAllSessions(t *testing.T) {
	_, h := setup(t, allowedIP)
	alive := func(cookie string) bool {
		return do(h, request{method: "GET", path: "/admin/api/overview", cookie: cookie}).Code == 200
	}
	a, b := mustLogin(t, h), mustLogin(t, h)
	if !alive(a) || !alive(b) {
		t.Fatal("普通登录不应影响已有会话")
	}
	want(t, "没有登录时退出所有会话", do(h, request{method: "POST", path: "/admin/api/logout-all"}), 401, 401)
	want(t, "退出所有会话", do(h, request{method: "POST", path: "/admin/api/logout-all", cookie: a}), 200, 200)
	if alive(a) || alive(b) {
		t.Error("退出所有会话之后仍有会话有效")
	}
	a = mustLogin(t, h)
	w := do(h, request{method: "POST", path: "/admin/api/login", body: `{"password":"` + testPassword + `","revoke_others":true}`})
	want(t, "登录并作废旧会话", w, 200, 200)
	if alive(a) || !alive(w.Result().Cookies()[0].Value) {
		t.Error("应当只剩新会话有效")
	}
	// 密码不对时不能作废别人的会话
	a = mustLogin(t, h)
	want(t, "密码错误", do(h, request{method: "POST", path: "/admin/api/login", body: `{"password":"x","revoke_others":true}`}), 401, 2702)
	if !alive(a) {
		t.Error("密码错误却作废了会话")
	}
}

func TestLoginRateLimited_AuditOnce(t *testing.T) {
	o, h := setup(t, allowedIP)
	loginLimiter = ratelimit.New(1, time.Minute)
	mustLogin(t, h)
	for i := 0; i < 5; i++ {
		want(t, "限流", do(h, request{method: "POST", path: "/admin/api/login", body: `{"password":"x"}`}), 429, 2105)
	}
	var n int
	if err := o.Raw(`SELECT COUNT(*) FROM admin_audit_logs WHERE after_value LIKE '%rate_limited%'`).QueryRow(&n); err != nil || n != 1 {
		t.Errorf("限流记录 %d 条, want 1, err=%v", n, err)
	}
}

func TestUpgrade(t *testing.T) {
	_, h := setup(t, allowedIP)
	cookie := mustLogin(t, h)
	health := func() map[string]interface{} {
		return want(t, "升级检查", do(h, request{method: "GET", path: "/api/health"}), 200, 200)["upgrade"].(map[string]interface{})
	}
	minIOS := func(v string) {
		t.Helper()
		if got := health()["min_ios_version"]; got != v {
			t.Errorf("iPhone 最低版本 %v, want %s", got, v)
		}
	}
	minIOS("1.0.0+1") // 没有设置时用配置文件的值
	valid := func() dto.AdminUpgradeReq {
		return dto.AdminUpgradeReq{
			UpgradeSettings:  dto.UpgradeSettings{Force: true, MinIOSVersion: "2.0.0+5", AppStoreURL: "https://example.com/a", Message: "请升级"},
			ReleasedVersions: dto.ReleasedVersions{IOS: "2.0.0+5"}, Confirm: true, AdminPassword: testPassword,
		}
	}
	save := func(change func(*dto.AdminUpgradeReq)) *httptest.ResponseRecorder {
		s := valid()
		change(&s)
		b, _ := json.Marshal(s)
		return do(h, request{method: "POST", path: "/admin/api/upgrade", body: string(b), cookie: cookie})
	}
	for name, change := range map[string]func(*dto.AdminUpgradeReq){
		"版本格式":      func(s *dto.AdminUpgradeReq) { s.MinIOSVersion = "2.0" },
		"已发布版本格式":   func(s *dto.AdminUpgradeReq) { s.IOS = "2" },
		"http 链接":   func(s *dto.AdminUpgradeReq) { s.AppStoreURL = "http://example.com" },
		"脚本链接":      func(s *dto.AdminUpgradeReq) { s.PlayStoreURL = "javascript:alert(1)" },
		"没有域名":      func(s *dto.AdminUpgradeReq) { s.PlayStoreURL = "https:///a" },
		"链接带账号":     func(s *dto.AdminUpgradeReq) { s.PlayStoreURL = "https://a@example.com" },
		"文字太长":      func(s *dto.AdminUpgradeReq) { s.Message = strings.Repeat("字", 501) },
		"强制但没填版本号":  func(s *dto.AdminUpgradeReq) { s.MinIOSVersion = "" },
		"没有确认":      func(s *dto.AdminUpgradeReq) { s.Confirm = false },
		"没有填密码":     func(s *dto.AdminUpgradeReq) { s.AdminPassword = "" },
		"高于已发布版本":   func(s *dto.AdminUpgradeReq) { s.IOS = "2.0.0+4" },
		"没有填已发布版本":  func(s *dto.AdminUpgradeReq) { s.IOS = "" },
		"只提高版本也要密码": func(s *dto.AdminUpgradeReq) { s.Force, s.AdminPassword = false, "" },
	} {
		want(t, name, save(change), 400, 400)
	}
	want(t, "密码错误", save(func(s *dto.AdminUpgradeReq) { s.AdminPassword = "x" }), 403, 2702)
	minIOS("1.0.0+1")

	want(t, "保存", save(func(*dto.AdminUpgradeReq) {}), 200, 200)
	minIOS("2.0.0+5")
	if u := health(); len(u) != 7 {
		t.Errorf("已发布版本不应下发: %v", u)
	}
	want(t, "没有收紧时不用密码", save(func(s *dto.AdminUpgradeReq) { s.AdminPassword, s.Message = "", "改文字" }), 200, 200)
	want(t, "明确确认后可以高于已发布版本", save(func(s *dto.AdminUpgradeReq) { s.MinIOSVersion, s.ConfirmAboveReleased = "2.0.1+6", true }), 200, 200)
	// 模拟重启
	if err := admin.LoadUpgradeSettings(); err != nil {
		t.Fatal(err)
	}
	minIOS("2.0.1+6")
	want(t, "关掉强制、降低版本不用密码", save(func(s *dto.AdminUpgradeReq) { s.Force, s.MinIOSVersion, s.AdminPassword = false, "1.0.0", "" }), 200, 200)
	want(t, "重新打开强制要密码", save(func(s *dto.AdminUpgradeReq) { s.MinIOSVersion, s.AdminPassword = "1.0.0", "" }), 400, 400)

	logs := do(h, request{method: "GET", path: "/admin/api/audit", cookie: cookie}).Body.String()
	for _, v := range []string{"2.0.0+5", "1.0.0+1", "confirm_failed"} {
		if !strings.Contains(logs, v) {
			t.Errorf("操作记录里没有 %s", v)
		}
	}
	if strings.Contains(logs, testPassword) || strings.Contains(logs, "admin_password") {
		t.Error("操作记录里有密码")
	}
}

func TestCompareVersion(t *testing.T) {
	for _, c := range []struct {
		a, b string
		want int
	}{
		{"1.10.0", "1.9.9+99", 1}, {"1.10.0+20", "1.10.0+19", 1}, {"1.10.0+1", "1.10.0", 1}, {"1.10.0+0", "1.10.0", 0},
		{"", "1.0.0", -1}, {"0.0.0", "", 1}, {"", "", 0}, {"乱写", "", 0},
	} {
		if got := compareVersion(c.a, c.b); got != c.want {
			t.Errorf("compareVersion(%q, %q) = %d, want %d", c.a, c.b, got, c.want)
		}
	}
}
