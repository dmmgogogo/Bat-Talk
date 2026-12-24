// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"mime/multipart"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"secure-chat/conf"
	"secure-chat/models/key"
	"secure-chat/services/ratelimit"
	"secure-chat/utils"

	"secure-chat/pkg/redis"

	"secure-chat/utils/testenv"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/server/web"
	"github.com/beego/i18n"
	_ "github.com/go-sql-driver/mysql"
)

// 接口级集成测试：身份公钥上传、取密钥包（需真实 MySQL 和 Redis，未设置环境变量则跳过）。
// 走完整的鉴权和路由；判断表的各种组合在 models/key 里测。

const (
	keyTestUserID   = int64(990101)
	keyTestPassword = "Test-pass-9527"
	keyTestDeviceID = "00112233445566778899aabbccddeeff"
)

type keyTestResp struct {
	Code int64                  `json:"code"`
	Msg  string                 `json:"msg"`
	Data map[string]interface{} `json:"data"`
}

func testKeyBase64(b byte) string {
	return base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{b}, 32))
}

func setupKeyAPITest(t *testing.T) (orm.Ormer, http.Handler) {
	t.Helper()
	dsn, addr := os.Getenv("TEST_MYSQL_DSN"), os.Getenv("TEST_REDIS_ADDR")
	if dsn == "" || addr == "" {
		t.Skip("未设置 TEST_MYSQL_DSN / TEST_REDIS_ADDR，跳过接口集成测试")
	}
	registerConvTestDB.Do(func() {
		if err := orm.RegisterDataBase("default", "mysql", dsn); err != nil {
			t.Fatalf("注册测试数据库失败: %v", err)
		}
	})
	initTokenValidatorDeps(t)
	redis.Init(&redis.Opt{AliasName: "default", Addrs: []string{addr}, DB: testenv.RedisDB(), PoolSize: 5})
	t.Cleanup(func() {
		_, _ = redis.RDB().Del("user:tv:990101")
		_, _ = redis.RDB().Del("device_sv:990101:" + keyTestDeviceID)
		// 还原成 initTokenValidatorDeps 的不可用 Redis，不影响同包其他用例
		redis.Init(&redis.Opt{
			AliasName: "default", Addrs: []string{"127.0.0.1:6379"}, PoolSize: 1,
			Dialer: func(ctx context.Context, network, addr string) (net.Conn, error) { return nil, errNoRedisInTest },
		})
	})
	for _, k := range []string{"user:tv:990101", "device_sv:990101:" + keyTestDeviceID} {
		if _, err := redis.RDB().Del(k); err != nil {
			t.Fatalf("Redis 不可用: %v", err)
		}
	}

	o := orm.NewOrm()
	exec := func(query string, args ...interface{}) {
		t.Helper()
		if _, err := o.Raw(query, args...).Exec(); err != nil {
			t.Fatalf("执行 SQL 失败: %v\nSQL: %s", err, query)
		}
	}
	// 按模型定义的列建表，ORM 读整行时才不会缺列
	for _, stmt := range []string{
		`DROP TABLE IF EXISTS users`,
		`CREATE TABLE users (
			id BIGINT PRIMARY KEY AUTO_INCREMENT, phone_number VARCHAR(20) NOT NULL, username VARCHAR(50) NOT NULL,
			nickname VARCHAR(100), emoji_status VARCHAR(32), avatar_url VARCHAR(500), public_key LONGTEXT,
			created_at DATETIME NOT NULL, updated_at DATETIME NOT NULL, last_login_at DATETIME, is_active TINYINT(1) NOT NULL DEFAULT 1,
			vip INT NOT NULL DEFAULT 0, support_total_amount DECIMAL(12,2) NOT NULL DEFAULT 0, support_level INT NOT NULL DEFAULT 0,
			notification_preview TINYINT(1) NOT NULL DEFAULT 1, deleted_at DATETIME,
			password_hash VARCHAR(255), password_set_at DATETIME, token_version INT NOT NULL DEFAULT 0,
			banned_at DATETIME, ban_base_tv INT, must_change_password TINYINT(1) NOT NULL DEFAULT 0, temp_password_expires_at DATETIME
		) ENGINE=InnoDB`,
		`DROP TABLE IF EXISTS devices`,
		`CREATE TABLE devices (
			id BIGINT PRIMARY KEY AUTO_INCREMENT, user_id BIGINT NOT NULL, device_id VARCHAR(100) NOT NULL,
			device_name VARCHAR(100), device_type VARCHAR(50), push_provider VARCHAR(20) NOT NULL DEFAULT 'auto',
			push_token VARCHAR(500), is_active TINYINT(1) NOT NULL DEFAULT 1, created_at DATETIME NOT NULL,
			updated_at DATETIME NOT NULL, last_seen_at DATETIME, install_id CHAR(32), session_version INT NOT NULL DEFAULT 0,
			identity_fp VARCHAR(16) NOT NULL DEFAULT '', voip_token VARCHAR(200) NOT NULL DEFAULT '',
			call_push TINYINT NOT NULL DEFAULT 0, KEY idx_devices_voip_token (voip_token), UNIQUE KEY uk_devices_user_install (user_id, install_id)
		) ENGINE=InnoDB`,
		`DROP TABLE IF EXISTS identity_keys`,
		`CREATE TABLE identity_keys (
			id BIGINT PRIMARY KEY AUTO_INCREMENT, user_id BIGINT NOT NULL, device_id VARCHAR(100) NOT NULL,
			registration_id INT NOT NULL DEFAULT 0, identity_key LONGTEXT NOT NULL, key_fingerprint VARCHAR(16) NOT NULL DEFAULT '',
			is_active TINYINT(1) NOT NULL DEFAULT 1, created_at DATETIME NOT NULL, updated_at DATETIME NOT NULL, deleted_at DATETIME
		) ENGINE=InnoDB`,
		`DROP TABLE IF EXISTS identity_key_history`,
		`CREATE TABLE identity_key_history (
			id BIGINT PRIMARY KEY AUTO_INCREMENT, user_id BIGINT NOT NULL, device_id VARCHAR(64) NOT NULL,
			identity_key LONGTEXT NOT NULL, key_fingerprint VARCHAR(16) NOT NULL, created_at DATETIME NOT NULL, replaced_at DATETIME NOT NULL
		) ENGINE=InnoDB`,
		`DROP TABLE IF EXISTS prekeys`,
		`CREATE TABLE prekeys (
			id BIGINT PRIMARY KEY AUTO_INCREMENT, user_id BIGINT NOT NULL, device_id VARCHAR(100) NOT NULL, prekey_id INT NOT NULL,
			prekey_data LONGTEXT NOT NULL, is_used TINYINT(1) NOT NULL DEFAULT 0, used_at DATETIME,
			used_for_conversation_with BIGINT, created_at DATETIME NOT NULL
		) ENGINE=InnoDB`,
		`DROP TABLE IF EXISTS identity_record_sync`,
		`CREATE TABLE identity_record_sync (
			user_id BIGINT NOT NULL PRIMARY KEY, version BIGINT NOT NULL, identity_fp VARCHAR(16) NOT NULL,
			` + "`blob`" + ` MEDIUMTEXT NOT NULL, updated_at DATETIME NOT NULL
		) ENGINE=InnoDB`,
		// models/social 的用例会留下这张表，它的外键会挡住下一句
		`DROP TABLE IF EXISTS tx_test_gek_blocker`,
		`DROP TABLE IF EXISTS group_encrypted_keys`,
		`CREATE TABLE group_encrypted_keys (
			id BIGINT PRIMARY KEY AUTO_INCREMENT, group_id BIGINT NOT NULL, user_id BIGINT NOT NULL, encrypted_key TEXT NOT NULL,
			distributor_user_id BIGINT NOT NULL, key_version INT NOT NULL DEFAULT 1, created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
			UNIQUE KEY uk_group_user_version (group_id, user_id, key_version), INDEX idx_gek_user_id (user_id)
		) ENGINE=InnoDB`,
		`DROP TABLE IF EXISTS signed_prekeys`,
		`CREATE TABLE signed_prekeys (
			id BIGINT PRIMARY KEY AUTO_INCREMENT, user_id BIGINT NOT NULL, device_id VARCHAR(100) NOT NULL, signed_prekey_id INT NOT NULL,
			signed_prekey_data LONGTEXT NOT NULL, signature LONGTEXT NOT NULL, is_active TINYINT(1) NOT NULL DEFAULT 1,
			created_at DATETIME NOT NULL, rotated_at DATETIME
		) ENGINE=InnoDB`,
	} {
		exec(stmt)
	}
	hash, err := utils.HashPassword(keyTestPassword)
	if err != nil {
		t.Fatal(err)
	}
	exec(`INSERT INTO users (id, phone_number, username, created_at, updated_at, password_hash) VALUES (?, '6590000101', 'u', NOW(), NOW(), ?)`,
		keyTestUserID, hash)
	exec(`INSERT INTO devices (user_id, device_id, install_id, device_type, created_at, updated_at) VALUES (?, ?, ?, 'ios', NOW(), NOW())`,
		keyTestUserID, keyTestDeviceID, keyTestDeviceID)
	// 登录限流在进程内累计，每个用例重建，避免互相影响
	resetAuthMinuteLimiters()
	authPhoneIPHourLimiter = ratelimit.New(authPhoneIPMaxPerHour, time.Hour)
	authPhoneHourLimiter = ratelimit.New(authPhoneMaxPerHour, time.Hour)
	registerIPLimiter = ratelimit.New(registerIPMaxPerHour, time.Hour)
	passwordlessLoginLimiter = ratelimit.New(passwordlessIPMaxPerHour, time.Hour)
	firstPasswordLimiter = ratelimit.New(passwordlessIPMaxPerHour, time.Hour)
	firstPasswordUserLimiter = ratelimit.New(firstPasswordUserMaxPerHour, time.Hour)
	firstPasswordIPLimiter = ratelimit.New(firstPasswordIPMaxPerHour, time.Hour)

	for _, lang := range []string{"zh", "en", "ja"} {
		if !i18n.IsExist(lang) {
			if err := i18n.SetMessage(lang, "../../conf/locale_"+lang+".ini"); err != nil {
				t.Fatal(err)
			}
		}
	}

	cfg := *web.BConfig
	cfg.CopyRequestBody = true
	handler := web.NewControllerRegisterWithCfg(&cfg)
	handler.Add("/keys/identity", &KeyController{}, web.WithRouterMethods(&KeyController{}, "post:UploadIdentityKey"))
	handler.Add("/keys/prekey-bundle/:contact_user_id", &KeyController{}, web.WithRouterMethods(&KeyController{}, "get:GetPreKeyBundle"))
	handler.Add("/messages/upload", &MessageController{}, web.WithRouterMethods(&MessageController{}, "post:UploadFile"))
	return o, handler
}

func newKeyTestToken(t *testing.T, tokenVersion int) string {
	t.Helper()
	token, err := utils.GenerateToken(utils.TokenParams{UserID: keyTestUserID, DeviceID: keyTestDeviceID, TokenVersion: tokenVersion})
	if err != nil {
		t.Fatal(err)
	}
	return token
}

func doKeyTestRequest(t *testing.T, h http.Handler, req *http.Request, token string) keyTestResp {
	t.Helper()
	req.Header.Set("Authorization", "Bearer "+token)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	var resp keyTestResp
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("响应不是 JSON: status=%d", rec.Code)
	}
	return resp
}

func postIdentity(t *testing.T, h http.Handler, token, body string) keyTestResp {
	t.Helper()
	req := httptest.NewRequest(http.MethodPost, "/keys/identity", strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	return doKeyTestRequest(t, h, req, token)
}

func assertCurrentKey(t *testing.T, o orm.Ormer, want string) {
	t.Helper()
	got, err := key.GetActiveIdentityKeyFingerprint(keyTestUserID, key.DefaultDeviceID)
	if err != nil {
		t.Fatal(err)
	}
	if got != key.ComputeKeyFingerprint(want) {
		t.Fatalf("当前公钥指纹 got %q, want %q", got, key.ComputeKeyFingerprint(want))
	}
}

func TestUploadIdentityKeyAPI_ResetRequiresPassword(t *testing.T) {
	o, h := setupKeyAPITest(t)
	keyA, keyB := testKeyBase64(1), testKeyBase64(2)
	fpA := key.ComputeKeyFingerprint(keyA)
	token := newKeyTestToken(t, 0)

	if r := postIdentity(t, h, token, `{"registration_id":1,"identity_key":"`+keyA+`","expected_fingerprint":""}`); r.Code != conf.SUCCESS {
		t.Fatalf("首次上传应成功, got %d %s", r.Code, r.Msg)
	}

	reset := `{"registration_id":1,"identity_key":"` + keyB + `","expected_fingerprint":"` + fpA + `","reset_identity":true`
	for name, tc := range map[string]struct {
		body string
		want int64
	}{
		"没带密码":  {reset + `}`, conf.PASSWORD_REQUIRED},
		"空密码":   {reset + `,"password":""}`, conf.PASSWORD_REQUIRED},
		"密码错":   {reset + `,"password":"Wrong-pass-1"}`, conf.PASSWORD_INCORRECT},
		"公钥长度错": {`{"identity_key":"AAAA","reset_identity":true}`, conf.PARAMS_ERROR},
	} {
		if r := postIdentity(t, h, token, tc.body); r.Code != tc.want {
			t.Fatalf("%s: code got %d, want %d", name, r.Code, tc.want)
		}
		assertCurrentKey(t, o, keyA)
	}

	r := postIdentity(t, h, token, reset+`,"password":"`+keyTestPassword+`"}`)
	if r.Code != conf.SUCCESS {
		t.Fatalf("密码正确应重置成功, got %d %s", r.Code, r.Msg)
	}
	assertCurrentKey(t, o, keyB)

	// 新 token 沿用 claims 里的设备号，旧 token 立即失效
	for _, field := range []string{"token", "refresh_token"} {
		s, _ := r.Data[field].(string)
		claims, err := ValidateTokenFully(s)
		if err != nil {
			t.Fatalf("%s 应可用, got %v", field, err)
		}
		if claims.DeviceID != keyTestDeviceID || claims.UserID != keyTestUserID {
			t.Fatalf("%s 的用户或设备号不符", field)
		}
	}
	if r := postIdentity(t, h, token, `{"identity_key":"`+keyB+`"}`); r.Code != conf.TOKEN_INVALID {
		t.Fatalf("旧 token 应失效, got %d", r.Code)
	}
}

func TestUploadIdentityKeyAPI_ResetPasswordNotSet(t *testing.T) {
	o, h := setupKeyAPITest(t)
	keyA := testKeyBase64(1)
	token := newKeyTestToken(t, 0)
	postIdentity(t, h, token, `{"identity_key":"`+keyA+`"}`)
	if _, err := o.Raw(`UPDATE users SET password_hash = NULL WHERE id = ?`, keyTestUserID).Exec(); err != nil {
		t.Fatal(err)
	}
	r := postIdentity(t, h, token, `{"identity_key":"`+testKeyBase64(2)+`","expected_fingerprint":"`+key.ComputeKeyFingerprint(keyA)+`","reset_identity":true,"password":"whatever-1"}`)
	if r.Code != conf.PASSWORD_NOT_SET {
		t.Fatalf("code got %d, want %d", r.Code, conf.PASSWORD_NOT_SET)
	}
	assertCurrentKey(t, o, keyA)
}

// 重置后 token_version 缓存被并发请求写回旧值：旧 token 能通过入口校验，但不能覆盖公钥。
func TestUploadIdentityKeyAPI_StaleTokenVersionCache(t *testing.T) {
	o, h := setupKeyAPITest(t)
	keyA, keyB := testKeyBase64(1), testKeyBase64(2)
	oldToken := newKeyTestToken(t, 0)
	postIdentity(t, h, oldToken, `{"identity_key":"`+keyA+`"}`)
	r := postIdentity(t, h, oldToken, `{"identity_key":"`+keyB+`","expected_fingerprint":"`+key.ComputeKeyFingerprint(keyA)+`","reset_identity":true,"password":"`+keyTestPassword+`"}`)
	if r.Code != conf.SUCCESS {
		t.Fatalf("重置应成功, got %d", r.Code)
	}

	if err := redis.RDB().Set("user:tv:990101", "0", time.Minute); err != nil {
		t.Fatal(err)
	}
	if _, err := ValidateTokenFully(oldToken); err != nil {
		t.Fatalf("前提不成立：缓存为旧值时旧 token 应能通过入口校验, got %v", err)
	}
	r = postIdentity(t, h, oldToken, `{"identity_key":"`+testKeyBase64(3)+`"}`)
	assertCurrentKey(t, o, keyB)
	if r.Code != conf.TOKEN_INVALID {
		t.Fatalf("code got %d, want %d", r.Code, conf.TOKEN_INVALID)
	}

	// 与入口校验失败的响应完全一致
	if _, err := redis.RDB().Del("user:tv:990101"); err != nil {
		t.Fatal(err)
	}
	if entry := postIdentity(t, h, oldToken, `{}`); entry.Code != r.Code || entry.Msg != r.Msg {
		t.Fatalf("响应应与入口一致: %d %q, %d %q", entry.Code, entry.Msg, r.Code, r.Msg)
	}
}

// 连续猜密码要被限流，限流后即使密码正确也不放行。
func TestUploadIdentityKeyAPI_ResetRateLimited(t *testing.T) {
	o, h := setupKeyAPITest(t)
	keyA := testKeyBase64(1)
	token := newKeyTestToken(t, 0)
	postIdentity(t, h, token, `{"identity_key":"`+keyA+`"}`)
	body := `{"identity_key":"` + testKeyBase64(2) + `","expected_fingerprint":"` + key.ComputeKeyFingerprint(keyA) + `","reset_identity":true,"password":"`
	for i := 0; i < authPhoneIPMaxPerMin; i++ {
		if r := postIdentity(t, h, token, body+`Wrong-pass-1"}`); r.Code != conf.PASSWORD_INCORRECT {
			t.Fatalf("第 %d 次应为密码错误, got %d", i+1, r.Code)
		}
	}
	if r := postIdentity(t, h, token, body+keyTestPassword+`"}`); r.Code != conf.SMS_SEND_TOO_FREQUENT {
		t.Fatalf("应被限流, got %d", r.Code)
	}
	assertCurrentKey(t, o, keyA)
}

// 冲突、旧版覆盖、开关；以及 JSON 层「没传」「null」「空串」的区分。
func TestUploadIdentityKeyAPI_ConflictAndLegacy(t *testing.T) {
	o, h := setupKeyAPITest(t)
	keyA, keyB, keyC := testKeyBase64(1), testKeyBase64(2), testKeyBase64(3)
	token := newKeyTestToken(t, 0)
	postIdentity(t, h, token, `{"identity_key":"`+keyA+`"}`)

	req := httptest.NewRequest(http.MethodPost, "/keys/identity", strings.NewReader(`{"identity_key":"`+keyB+`","expected_fingerprint":""}`))
	req.Header.Set("Accept-Language", "en-US")
	r := doKeyTestRequest(t, h, req, token)
	if r.Code != conf.IDENTITY_KEY_CONFLICT || r.Data != nil {
		t.Fatalf("空串应为冲突且不带数据, got %d %v", r.Code, r.Data)
	}
	if !strings.HasPrefix(r.Msg, "Your identity key") {
		t.Fatalf("应返回英文文案, got %q", r.Msg)
	}
	assertCurrentKey(t, o, keyA)

	// 没传：默认要求升级
	if r = postIdentity(t, h, token, `{"identity_key":"`+keyC+`"}`); r.Code != conf.CLIENT_UPGRADE_REQUIRED {
		t.Fatalf("默认应要求升级, got %d", r.Code)
	}
	assertCurrentKey(t, o, keyA)

	// 显式关掉：旧版覆盖，不作废 token、不返回新 token
	switchOff(t, "reject_identity_overwrite")
	r = postIdentity(t, h, token, `{"identity_key":"`+keyB+`"}`)
	if r.Code != conf.SUCCESS || r.Data["token"] != nil {
		t.Fatalf("旧版覆盖应成功且不带 token, got %d", r.Code)
	}
	assertCurrentKey(t, o, keyB)
	// 显式 null 等同没传
	if r = postIdentity(t, h, token, `{"identity_key":"`+keyA+`","expected_fingerprint":null}`); r.Code != conf.SUCCESS {
		t.Fatalf("null 应按旧版处理, got %d", r.Code)
	}
	assertCurrentKey(t, o, keyA)

}

// 传其他 device_id 时仍落到 default-device，不能借此绕过冲突判断另插一行。
func TestUploadIdentityKeyAPI_IgnoresDeviceID(t *testing.T) {
	o, h := setupKeyAPITest(t)
	keyA := testKeyBase64(1)
	token := newKeyTestToken(t, 0)
	if r := postIdentity(t, h, token, `{"device_id":"other","identity_key":"`+keyA+`","expected_fingerprint":""}`); r.Code != conf.SUCCESS {
		t.Fatalf("首次上传应成功, got %d", r.Code)
	}
	assertCurrentKey(t, o, keyA)
	if r := postIdentity(t, h, token, `{"device_id":"another","identity_key":"`+testKeyBase64(2)+`","expected_fingerprint":""}`); r.Code != conf.IDENTITY_KEY_CONFLICT {
		t.Fatalf("换 device_id 也应冲突, got %d", r.Code)
	}
	var n int
	if err := o.Raw(`SELECT COUNT(*) FROM identity_keys`).QueryRow(&n); err != nil || n != 1 {
		t.Fatalf("identity_keys 应只有 1 行, got %d err=%v", n, err)
	}
}

func TestGetPreKeyBundleAPI_SignedPreKeyOptional(t *testing.T) {
	o, h := setupKeyAPITest(t)
	keyA := testKeyBase64(1)
	token := newKeyTestToken(t, 0)
	postIdentity(t, h, token, `{"identity_key":"`+keyA+`"}`)

	get := func() keyTestResp {
		return doKeyTestRequest(t, h, httptest.NewRequest(http.MethodGet, "/keys/prekey-bundle/990101", nil), token)
	}
	r := get()
	if r.Code != conf.SUCCESS || r.Data["identity_key"] != keyA {
		t.Fatalf("没有签名 PreKey 也应返回身份公钥, got %d %s", r.Code, r.Msg)
	}
	if _, ok := r.Data["signed_prekey"]; ok {
		t.Fatal("没有签名 PreKey 时不应返回该字段")
	}

	if _, err := o.Raw(`INSERT INTO signed_prekeys (user_id, device_id, signed_prekey_id, signed_prekey_data, signature, created_at) VALUES (?, 'default-device', 9, 'pub', 'sig', NOW())`, keyTestUserID).Exec(); err != nil {
		t.Fatal(err)
	}
	signed, _ := get().Data["signed_prekey"].(map[string]interface{})
	if signed["signed_prekey_id"] != float64(9) || signed["public_key"] != "pub" || signed["signature"] != "sig" {
		t.Fatalf("签名 PreKey 不符: %v", signed)
	}
}

func TestUploadFileAPI_Bin(t *testing.T) {
	_, h := setupKeyAPITest(t)
	token := newKeyTestToken(t, 0)
	t.Chdir(t.TempDir()) // 上传目录是相对路径，不写进仓库

	upload := func(name string, size int) keyTestResp {
		var buf bytes.Buffer
		w := multipart.NewWriter(&buf)
		part, err := w.CreateFormFile("file", name)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = part.Write(make([]byte, size))
		_ = w.Close()
		req := httptest.NewRequest(http.MethodPost, "/messages/upload", &buf)
		req.Header.Set("Content-Type", w.FormDataContentType())
		return doKeyTestRequest(t, h, req, token)
	}
	const limit = 50 * 1024 * 1024
	r := upload("a.bin", limit)
	url, _ := r.Data["url"].(string)
	if r.Code != conf.SUCCESS || !strings.HasSuffix(url, ".bin") || r.Data["name"] != "a.bin" {
		t.Fatalf("50MB 的 .bin 应成功, got %d %s", r.Code, r.Msg)
	}
	if r := upload("a.bin", limit+1); r.Code != conf.PARAMS_ERROR {
		t.Fatalf("超过 50MB 应拒绝, got %d", r.Code)
	}
	if r := upload("a.exe", 10); r.Code != conf.PARAMS_ERROR {
		t.Fatalf("白名单外的格式应拒绝, got %d", r.Code)
	}
}
