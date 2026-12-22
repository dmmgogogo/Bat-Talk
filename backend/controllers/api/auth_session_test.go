package api

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/auth"
	"secure-chat/models/key"
	"secure-chat/services/websocket"
	"secure-chat/utils"

	"std-library-slim/redis"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/server/web"
)

// 设备号与登录会话的接口级测试，环境要求同 key_controller_test.go。

const (
	sessionTestPhone = "+6590000101"
	sessionDeviceB   = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
)

func setupSessionTest(t *testing.T) (orm.Ormer, http.Handler) {
	t.Helper()
	o, _ := setupKeyAPITest(t)
	sessionExec(t, o, `UPDATE users SET phone_number = ? WHERE id = ?`, sessionTestPhone, keyTestUserID)
	clearCache := func() { _, _ = redis.RDB().Del("device_sv:990101:" + sessionDeviceB) }
	clearCache()
	t.Cleanup(clearCache)

	cfg := *web.BConfig
	cfg.CopyRequestBody = true
	h := web.NewControllerRegisterWithCfg(&cfg)
	for path, m := range map[string]string{
		"login": "post:Login", "verify-sms": "post:VerifySMS", "refresh-token": "post:RefreshToken",
		"logout": "post:Logout", "password": "post:SetPassword", "device-session": "post:DeviceSession",
	} {
		h.Add("/api/v1/auth/"+path, &AuthController{}, web.WithRouterMethods(&AuthController{}, m))
	}
	h.Add("/api/v1/devices/register", &DeviceController{}, web.WithRouterMethods(&DeviceController{}, "post:RegisterDevice"))
	h.Add("/api/v1/devices/:device_type/deactivate", &DeviceController{}, web.WithRouterMethods(&DeviceController{}, "post:DeactivateDevice"))
	return o, h
}

func sessionExec(t *testing.T, o orm.Ormer, query string, args ...interface{}) {
	t.Helper()
	if _, err := o.Raw(query, args...).Exec(); err != nil {
		t.Fatalf("执行 SQL 失败: %v", err)
	}
}

func post(t *testing.T, h http.Handler, path, token string, body map[string]interface{}) keyTestResp {
	t.Helper()
	b, err := json.Marshal(body)
	if err != nil {
		t.Fatal(err)
	}
	return doKeyTestRequest(t, h, httptest.NewRequest(http.MethodPost, "/api/v1"+path, strings.NewReader(string(b))), token)
}

func login(t *testing.T, h http.Handler, extra map[string]interface{}) keyTestResp {
	t.Helper()
	mathToken, err := utils.SignMathToken(7, sessionTestPhone)
	if err != nil {
		t.Fatal(err)
	}
	body := map[string]interface{}{"phone_number": sessionTestPhone, "answer": 7, "math_token": mathToken, "password": keyTestPassword}
	for k, v := range extra {
		body[k] = v
	}
	return post(t, h, "/auth/login", "", body)
}

func deviceBody(id string) map[string]interface{} {
	return map[string]interface{}{"device_id": id, "device_type": "ios", "device_name": "测试机"}
}

func tokenClaims(t *testing.T, r keyTestResp, field string) (string, *utils.Claims) {
	t.Helper()
	s, _ := r.Data[field].(string)
	claims, err := utils.ParseToken(s)
	if err != nil {
		t.Fatalf("%s 解析失败 (code=%d): %v", field, r.Code, err)
	}
	return s, claims
}

func signFor(t *testing.T, p utils.TokenParams) (string, string) {
	t.Helper()
	p.UserID = keyTestUserID
	access, err := utils.GenerateToken(p)
	if err != nil {
		t.Fatal(err)
	}
	refresh, err := utils.GenerateRefreshToken(p)
	if err != nil {
		t.Fatal(err)
	}
	// 同一秒内参数相同的 token 串也相同，清掉前面用例登出时留下的黑名单
	for _, token := range []string{access, refresh} {
		sum := sha256.Sum256([]byte(token))
		_, _ = redis.RDB().Del("jwt:blacklist:" + hex.EncodeToString(sum[:]))
	}
	return access, refresh
}

func seedServerKey(t *testing.T, o orm.Ormer) string {
	t.Helper()
	k := testKeyBase64(1)
	fp := key.ComputeKeyFingerprint(k)
	sessionExec(t, o, `INSERT INTO identity_keys (user_id, device_id, identity_key, key_fingerprint, created_at, updated_at) VALUES (?, 'default-device', ?, ?, NOW(), NOW())`,
		keyTestUserID, k, fp)
	return fp
}

func isDeviceActive(t *testing.T, o orm.Ormer, installID string) bool {
	t.Helper()
	var active bool
	if err := o.Raw(`SELECT is_active FROM devices WHERE user_id = ? AND install_id = ?`, keyTestUserID, installID).QueryRow(&active); err != nil {
		t.Fatal(err)
	}
	return active
}

func withRequireDeviceID(t *testing.T) {
	t.Helper()
	if err := web.AppConfig.Set("require_device_id", "true"); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = web.AppConfig.Set("require_device_id", "false") })
}

func TestLogin_AuthStateTable(t *testing.T) {
	for _, tc := range []struct {
		name      string
		deviceID  string
		serverKey bool
		deviceFP  string // "match" 表示写成服务器当前指纹
		wantState string
	}{
		{"旧版", "", true, "", dto.AuthStateFull},
		{"账号没有公钥", keyTestDeviceID, false, "", dto.AuthStateFull},
		{"账号没有公钥但设备行有旧指纹", keyTestDeviceID, false, "ffffffffffffffff", dto.AuthStateFull},
		{"指纹一致", keyTestDeviceID, true, "match", dto.AuthStateFull},
		{"设备行没有指纹", keyTestDeviceID, true, "", dto.AuthStatePending},
		{"设备行指纹过期", keyTestDeviceID, true, "ffffffffffffffff", dto.AuthStatePending},
		{"全新设备", sessionDeviceB, true, "", dto.AuthStatePending},
	} {
		t.Run(tc.name, func(t *testing.T) {
			o, h := setupSessionTest(t)
			if tc.serverKey {
				if fp := seedServerKey(t, o); tc.deviceFP == "match" {
					tc.deviceFP = fp
				}
			}
			sessionExec(t, o, `UPDATE devices SET identity_fp = ?, session_version = 3 WHERE install_id = ?`, tc.deviceFP, keyTestDeviceID)
			var extra map[string]interface{}
			wantDevice, wantDV := utils.DefaultDeviceID, 0
			if tc.deviceID != "" {
				extra, wantDevice = deviceBody(tc.deviceID), tc.deviceID
				if tc.deviceID == keyTestDeviceID {
					wantDV = 3
				}
			}
			r := login(t, h, extra)
			if r.Code != conf.SUCCESS || r.Data["auth_state"] != tc.wantState || r.Data["device_id"] != wantDevice {
				t.Fatalf("got code=%d state=%v device=%v", r.Code, r.Data["auth_state"], r.Data["device_id"])
			}
			for _, f := range []string{"token", "refresh_token"} {
				s, claims := tokenClaims(t, r, f)
				if claims.DeviceID != wantDevice || claims.DeviceVersion != wantDV || claims.IsPending() != (tc.wantState == dto.AuthStatePending) {
					t.Fatalf("%s 的声明不符: device=%s dv=%d st=%d", f, claims.DeviceID, claims.DeviceVersion, claims.State)
				}
				if _, err := ValidateTokenFully(s); err != nil {
					t.Fatalf("%s 应有效: %v", f, err)
				}
				if tc.deviceID == "" {
					payload, _ := base64.RawURLEncoding.DecodeString(strings.Split(s, ".")[1])
					var m map[string]interface{}
					if err := json.Unmarshal(payload, &m); err != nil || len(m) != 5 {
						t.Fatalf("旧版 token 的载荷应与原来一样只有 5 个字段, got %d 个 err=%v", len(m), err)
					}
				}
			}
		})
	}
}

func TestLogin_DeviceParams(t *testing.T) {
	o, h := setupSessionTest(t)
	for name, extra := range map[string]map[string]interface{}{
		"设备号大写": {"device_id": strings.ToUpper(sessionDeviceB), "device_type": "ios"},
		"设备号过短": {"device_id": "abc", "device_type": "ios"},
		"冒充旧版":  {"device_id": utils.DefaultDeviceID, "device_type": "ios"},
		"没有类型":  {"device_id": sessionDeviceB},
		"类型不认识": {"device_id": sessionDeviceB, "device_type": "web"},
	} {
		if r := login(t, h, extra); r.Code != conf.PARAMS_ERROR {
			t.Errorf("%s: code got %d, want %d", name, r.Code, conf.PARAMS_ERROR)
		}
	}
	// 指纹查不出来不能当成「没有公钥」
	sessionExec(t, o, `DROP TABLE identity_keys`)
	if r := login(t, h, deviceBody(sessionDeviceB)); r.Code != conf.SERVER_ERROR {
		t.Errorf("指纹查询失败时 code got %d, want %d", r.Code, conf.SERVER_ERROR)
	}
	if r := login(t, h, nil); r.Code != conf.SUCCESS {
		t.Errorf("旧版登录不依赖指纹查询, got %d", r.Code)
	}
}

func TestRegister_WithDevice(t *testing.T) {
	o, h := setupSessionTest(t)
	const phone = "+6590000202"
	mathToken, err := utils.SignMathToken(3, phone)
	if err != nil {
		t.Fatal(err)
	}
	body := deviceBody(sessionDeviceB)
	for k, v := range map[string]interface{}{"phone_number": phone, "username": "newuser1", "answer": 3, "math_token": mathToken, "password": keyTestPassword} {
		body[k] = v
	}
	r := post(t, h, "/auth/verify-sms", "", body)
	if r.Code != conf.SUCCESS || r.Data["auth_state"] != dto.AuthStateFull || r.Data["device_id"] != sessionDeviceB {
		t.Fatalf("got %d %v", r.Code, r.Data["auth_state"])
	}
	_, claims := tokenClaims(t, r, "token")
	var n int
	if err := o.Raw(`SELECT COUNT(*) FROM devices WHERE user_id = ? AND install_id = ?`, claims.UserID, sessionDeviceB).QueryRow(&n); err != nil || n != 1 {
		t.Fatalf("应写入设备行, got %d %v", n, err)
	}
}

func TestRequireDeviceID(t *testing.T) {
	_, h := setupSessionTest(t)
	_, legacyRefresh := signFor(t, utils.TokenParams{DeviceID: utils.DefaultDeviceID})
	legacy := &utils.Claims{DeviceID: utils.DefaultDeviceID}
	if err := CheckDeviceIDRequired(legacy, "/api/v1/friends/list"); err != nil {
		t.Fatalf("开关关闭时应放行: %v", err)
	}

	withRequireDeviceID(t)
	if r := login(t, h, nil); r.Code != conf.CLIENT_UPGRADE_REQUIRED {
		t.Errorf("旧版登录 code got %d", r.Code)
	}
	if r := login(t, h, deviceBody(sessionDeviceB)); r.Code != conf.SUCCESS {
		t.Errorf("新版登录 code got %d", r.Code)
	}
	if r := post(t, h, "/auth/refresh-token", "", map[string]interface{}{"refresh_token": legacyRefresh}); r.Code != conf.CLIENT_UPGRADE_REQUIRED {
		t.Errorf("旧版刷新 code got %d", r.Code)
	}
	if err := CheckDeviceIDRequired(legacy, "/api/v1/friends/list"); !errors.Is(err, ErrDeviceIDRequired) {
		t.Errorf("err got %v", err)
	}
	for _, p := range []string{"/api/v1/auth/device-session", "/api/v1/auth/logout"} {
		if err := CheckDeviceIDRequired(legacy, p); err != nil {
			t.Errorf("%s 应放行: %v", p, err)
		}
	}
	if err := CheckDeviceIDRequired(&utils.Claims{DeviceID: sessionDeviceB}, "/api/v1/friends/list"); err != nil {
		t.Errorf("带设备号的 token 应放行: %v", err)
	}
}

func TestRefresh_KeepsDeviceClaims(t *testing.T) {
	o, h := setupSessionTest(t)
	sessionExec(t, o, `UPDATE devices SET session_version = 4 WHERE install_id = ?`, keyTestDeviceID)
	for _, st := range []int{0, utils.TokenStatePending} {
		_, refresh := signFor(t, utils.TokenParams{DeviceID: keyTestDeviceID, DeviceVersion: 4, State: st})
		r := post(t, h, "/auth/refresh-token", "", map[string]interface{}{"refresh_token": refresh})
		if _, c := tokenClaims(t, r, "token"); c.DeviceID != keyTestDeviceID || c.DeviceVersion != 4 || c.State != st {
			t.Fatalf("st=%d: 刷新后 device=%s dv=%d st=%d", st, c.DeviceID, c.DeviceVersion, c.State)
		}
	}
	// 被移除的设备不能靠刷新复活
	_, stale := signFor(t, utils.TokenParams{DeviceID: keyTestDeviceID, DeviceVersion: 3})
	if r := post(t, h, "/auth/refresh-token", "", map[string]interface{}{"refresh_token": stale}); r.Code != conf.TOKEN_INVALID {
		t.Fatalf("code got %d, want %d", r.Code, conf.TOKEN_INVALID)
	}
}

func TestDeviceSession(t *testing.T) {
	o, h := setupSessionTest(t)
	fp := seedServerKey(t, o)
	legacy, _ := signFor(t, utils.TokenParams{DeviceID: utils.DefaultDeviceID})
	withDevice, _ := signFor(t, utils.TokenParams{DeviceID: keyTestDeviceID})
	legacyPending, _ := signFor(t, utils.TokenParams{DeviceID: utils.DefaultDeviceID, State: utils.TokenStatePending})

	for name, tc := range map[string]struct {
		token string
		body  map[string]interface{}
	}{
		"已有设备号": {withDevice, deviceBody(sessionDeviceB)},
		"待授权":   {legacyPending, deviceBody(sessionDeviceB)},
		"没有设备号": {legacy, map[string]interface{}{"device_type": "ios"}},
		"设备号不对": {legacy, deviceBody("xyz")},
	} {
		if r := post(t, h, "/auth/device-session", tc.token, tc.body); r.Code != conf.PARAMS_ERROR {
			t.Errorf("%s: code got %d, want %d", name, r.Code, conf.PARAMS_ERROR)
		}
	}

	for i := 0; i < 2; i++ {
		r := post(t, h, "/auth/device-session", legacy, deviceBody(sessionDeviceB))
		if r.Code != conf.SUCCESS || r.Data["auth_state"] != dto.AuthStateFull {
			t.Fatalf("第 %d 次: got %d", i+1, r.Code)
		}
		for _, f := range []string{"token", "refresh_token"} {
			s, c := tokenClaims(t, r, f)
			if _, err := ValidateTokenFully(s); err != nil || c.DeviceID != sessionDeviceB || c.IsPending() {
				t.Fatalf("第 %d 次 %s 不符: err=%v", i+1, f, err)
			}
		}
		var n int
		if err := o.Raw(`SELECT COUNT(*) FROM devices WHERE install_id = ? AND identity_fp = ?`, sessionDeviceB, fp).QueryRow(&n); err != nil || n != 1 {
			t.Fatalf("第 %d 次: 应只有一行且指纹为当前指纹, got %d %v", i+1, n, err)
		}
	}
	if _, err := ValidateTokenFully(legacy); err != nil {
		t.Fatalf("旧 token 不应被作废: %v", err)
	}
}

func TestSetPassword_KeepsDeviceClaims(t *testing.T) {
	const newPassword = "New-pass-8642"
	o, h := setupSessionTest(t)
	sessionExec(t, o, `UPDATE devices SET session_version = 2 WHERE install_id = ?`, keyTestDeviceID)
	pending := utils.TokenParams{DeviceID: keyTestDeviceID, DeviceVersion: 2, State: utils.TokenStatePending}

	token, _ := signFor(t, pending)
	if r := post(t, h, "/auth/password", token, map[string]interface{}{"old_password": keyTestPassword, "new_password": newPassword}); r.Code != conf.DEVICE_NOT_AUTHORIZED {
		t.Fatalf("已有密码时待授权 token 应被拒, got %d", r.Code)
	}

	check := func(name string, r keyTestResp, device string, dv, st int) {
		t.Helper()
		for _, f := range []string{"token", "refresh_token"} {
			s, c := tokenClaims(t, r, f)
			if c.DeviceID != device || c.DeviceVersion != dv || c.State != st {
				t.Fatalf("%s %s: device=%s dv=%d st=%d", name, f, c.DeviceID, c.DeviceVersion, c.State)
			}
			if _, err := ValidateTokenFully(s); err != nil {
				t.Fatalf("%s %s 应有效: %v", name, f, err)
			}
		}
	}
	token, _ = signFor(t, utils.TokenParams{DeviceID: keyTestDeviceID, DeviceVersion: 2})
	check("正式", post(t, h, "/auth/password", token, map[string]interface{}{"old_password": keyTestPassword, "new_password": newPassword}), keyTestDeviceID, 2, 0)

	sessionExec(t, o, `UPDATE users SET password_hash = NULL WHERE id = ?`, keyTestUserID)
	pending.TokenVersion = 1
	token, _ = signFor(t, pending)
	check("待授权", post(t, h, "/auth/password", token, map[string]interface{}{"new_password": newPassword}), keyTestDeviceID, 2, utils.TokenStatePending)

	token, _ = signFor(t, utils.TokenParams{DeviceID: utils.DefaultDeviceID, TokenVersion: 2})
	check("旧版", post(t, h, "/auth/password", token, map[string]interface{}{"old_password": newPassword, "new_password": keyTestPassword}), utils.DefaultDeviceID, 0, 0)
}

func TestLogout_DeactivatesOnlyOwnFormalDevice(t *testing.T) {
	for _, tc := range []struct {
		name        string
		params      utils.TokenParams
		refreshOnly bool
		wantActive  bool
	}{
		{"正式", utils.TokenParams{DeviceID: keyTestDeviceID}, false, false},
		{"正式_只剩refresh", utils.TokenParams{DeviceID: keyTestDeviceID}, true, false},
		{"待授权", utils.TokenParams{DeviceID: keyTestDeviceID, State: utils.TokenStatePending}, false, true},
		{"旧版", utils.TokenParams{DeviceID: utils.DefaultDeviceID}, false, true},
		{"已被移除的会话", utils.TokenParams{DeviceID: keyTestDeviceID, DeviceVersion: 9}, false, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			o, h := setupSessionTest(t)
			sessionExec(t, o, `INSERT INTO devices (user_id, device_id, install_id, device_type, created_at, updated_at) VALUES (?, ?, ?, 'ios', NOW(), NOW())`,
				keyTestUserID, sessionDeviceB, sessionDeviceB)
			sessionExec(t, o, `INSERT INTO devices (user_id, device_id, device_type, created_at, updated_at) VALUES (?, 'default-device', 'ios', NOW(), NOW())`, keyTestUserID)
			access, refresh := signFor(t, tc.params)
			other, _ := signFor(t, utils.TokenParams{DeviceID: sessionDeviceB})
			header := access
			if tc.refreshOnly {
				header = "expired"
			}
			if r := post(t, h, "/auth/logout", header, map[string]interface{}{"refresh_token": refresh}); r.Code != conf.SUCCESS {
				t.Fatalf("登出应成功, got %d", r.Code)
			}
			if got := isDeviceActive(t, o, keyTestDeviceID); got != tc.wantActive {
				t.Fatalf("is_active got %v, want %v", got, tc.wantActive)
			}
			if _, err := ValidateTokenFully(refresh); err == nil {
				t.Fatal("refresh token 应已作废")
			}
			if _, err := ValidateTokenFully(other); err != nil || !isDeviceActive(t, o, sessionDeviceB) {
				t.Fatalf("另一台不应受影响: %v", err)
			}
			var legacyActive bool
			if err := o.Raw(`SELECT is_active FROM devices WHERE user_id = ? AND install_id IS NULL`, keyTestUserID).QueryRow(&legacyActive); err != nil || !legacyActive {
				t.Fatalf("旧版行不应被停用: %v", err)
			}
			if tc.name == "正式" {
				// 重新登录后，迟到的重复登出不能再停用
				sessionExec(t, o, `UPDATE devices SET is_active = 1 WHERE install_id = ?`, keyTestDeviceID)
				post(t, h, "/auth/logout", access, map[string]interface{}{"refresh_token": refresh})
				if !isDeviceActive(t, o, keyTestDeviceID) {
					t.Fatal("已作废的 token 不应停用重新登录后的设备")
				}
			}
		})
	}
}

func TestDeviceAPI_LegacyAndInstall(t *testing.T) {
	o, h := setupSessionTest(t)
	legacy, _ := signFor(t, utils.TokenParams{DeviceID: utils.DefaultDeviceID})
	install, _ := signFor(t, utils.TokenParams{DeviceID: keyTestDeviceID})
	reg := func(deviceType, pushToken string) map[string]interface{} {
		return map[string]interface{}{"device_id": "from-body", "device_type": deviceType, "push_token": pushToken}
	}
	if r := post(t, h, "/devices/register", legacy, reg("ios", "tk-old")); r.Code != conf.SUCCESS || r.Data["device_id"] != "from-body" {
		t.Fatalf("旧版注册 got %d %v", r.Code, r.Data["device_id"])
	}
	if r := post(t, h, "/devices/register", legacy, reg("macos", "")); r.Code != conf.PARAMS_ERROR {
		t.Fatalf("旧版不支持 macos, got %d", r.Code)
	}
	if r := post(t, h, "/devices/register", install, reg("ios", "tk-new")); r.Code != conf.SUCCESS || r.Data["device_id"] != keyTestDeviceID {
		t.Fatalf("新版应按 token 里的设备号, got %d %v", r.Code, r.Data["device_id"])
	}
	if r := post(t, h, "/devices/ios/deactivate", legacy, nil); r.Code != conf.SUCCESS {
		t.Fatalf("旧版停用 got %d", r.Code)
	}
	if !isDeviceActive(t, o, keyTestDeviceID) {
		t.Fatal("旧版停用不应影响新版行")
	}
	if r := post(t, h, "/devices/ios/deactivate", install, nil); r.Code != conf.SUCCESS || isDeviceActive(t, o, keyTestDeviceID) {
		t.Fatalf("新版应停用自己那一行, got %d", r.Code)
	}
}

func TestValidateTokenFully_DeviceSession(t *testing.T) {
	initTokenValidatorDeps(t)
	stubTokenVersion(t, func(int64) (int, error) { return 0, nil })
	original := getDeviceSessionVersion
	t.Cleanup(func() { getDeviceSessionVersion = original })

	for _, tc := range []struct {
		name     string
		deviceID string
		dv       int
		current  int
		queryErr error
		wantErr  error
	}{
		{"一致", keyTestDeviceID, 2, 2, nil, nil},
		{"设备已被移除", keyTestDeviceID, 2, 3, nil, ErrDeviceSessionInvalid},
		{"设备行不存在", keyTestDeviceID, 0, 0, auth.ErrDeviceNotFound, ErrDeviceSessionInvalid},
		{"查询出错放行", keyTestDeviceID, 2, 0, errors.New("模拟抖动"), nil},
		{"旧版不检查", utils.DefaultDeviceID, 0, 9, nil, nil},
	} {
		getDeviceSessionVersion = func(int64, string) (int, error) { return tc.current, tc.queryErr }
		token, _ := signFor(t, utils.TokenParams{DeviceID: tc.deviceID, DeviceVersion: tc.dv})
		if _, err := ValidateTokenFully(token); !errors.Is(err, tc.wantErr) {
			t.Errorf("%s: err got %v, want %v", tc.name, err, tc.wantErr)
		}
	}
}

// 留给后续任务的空实现必须明确报错，不能看起来成功。实现之后从这里删掉对应的行。
func TestPlaceholdersReportNotImplemented(t *testing.T) {
	setupSessionTest(t)
	token, _ := signFor(t, utils.TokenParams{DeviceID: utils.DefaultDeviceID})
	cfg := *web.BConfig
	h := web.NewControllerRegisterWithCfg(&cfg)
	for _, r := range []struct {
		path, method string
		c            web.ControllerInterface
	}{
		{"/activate/challenge", "post:Challenge", &AuthActivateController{}},
		{"/activate", "post:Activate", &AuthActivateController{}},
		{"/devices/remove", "post:RemoveDevice", &DeviceController{}},
		{"/sync/events", "get:GetEvents", &SyncController{}},
		{"/record-sync", "get:GetRecordSync;put:PutRecordSync", &RecordSyncController{}},
		{"/lookup", "post:LookupIdentityKeys", &KeyLookupController{}},
		{"/pairing", "post:CreateSession;get:GetSession", &PairingController{}},
		{"/pairing/received", "post:MarkReceived", &PairingController{}},
		{"/pairing/complete", "post:Complete", &PairingController{}},
		{"/pairing/peer", "get:GetPeer", &PairingController{}},
		{"/pairing/payload", "post:SubmitPayload", &PairingController{}},
		{"/pairing/cancel", "post:Cancel", &PairingController{}},
	} {
		h.Add(r.path, r.c, web.WithRouterMethods(r.c, r.method))
		for _, m := range strings.Split(r.method, ";") {
			verb := strings.ToUpper(strings.Split(m, ":")[0])
			if got := doKeyTestRequest(t, h, httptest.NewRequest(verb, r.path, nil), token); got.Code != conf.NOT_IMPLEMENTED {
				t.Errorf("%s %s: code got %d", verb, r.path, got.Code)
			}
		}
	}

	hub := &websocket.Hub{}
	_, err1 := hub.SendToUserExcept(1, "", nil)
	_, err2 := hub.DisconnectDevice(1, "x")
	_, err3 := hub.OnlineDeviceIDs(1)
	for _, err := range []error{err1, err2, err3} {
		if !errors.Is(err, websocket.ErrHubNotImplemented) {
			t.Errorf("err got %v", err)
		}
	}
}
