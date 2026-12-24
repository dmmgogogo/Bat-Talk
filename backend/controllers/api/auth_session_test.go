// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/auth"
	"secure-chat/models/key"
	"secure-chat/utils"

	"secure-chat/pkg/redis"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/server/web"

	"github.com/golang-jwt/jwt/v4"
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
		"login": "post:Login", "verify-sms": "post:VerifySMS", "math-challenge": "post:MathChallenge", "refresh-token": "post:RefreshToken",
		"logout": "post:Logout", "password": "post:SetPassword", "device-session": "post:DeviceSession",
	} {
		h.Add("/api/v1/auth/"+path, &AuthController{}, web.WithRouterMethods(&AuthController{}, m))
	}
	h.Add("/api/v1/devices/register", &DeviceController{}, web.WithRouterMethods(&DeviceController{}, "post:RegisterDevice"))
	h.Add("/api/v1/devices/remove", &DeviceController{}, web.WithRouterMethods(&DeviceController{}, "post:RemoveDevice"))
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
	body := map[string]interface{}{"phone_number": sessionTestPhone, "password": keyTestPassword}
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

// switchOff 把默认打开的开关显式关掉，用例结束后还原（空串等于没写，回到默认值）。
func switchOff(t *testing.T, key string) {
	t.Helper()
	original, _ := web.AppConfig.String(key)
	if err := web.AppConfig.Set(key, "false"); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = web.AppConfig.Set(key, original) })
}

// allowLegacyDevice 显式关掉 require_device_id：没有设备号的旧版还能用
func allowLegacyDevice(t *testing.T) {
	t.Helper()
	switchOff(t, "require_device_id")
}

func TestLogin_AuthStateTable(t *testing.T) {
	allowLegacyDevice(t) // 表里有旧版的行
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
					if err := json.Unmarshal(payload, &m); err != nil || len(m) != 6 {
						t.Fatalf("旧版 token 的载荷应是原来的 5 个字段加 typ, got %d 个 err=%v", len(m), err)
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
	allowLegacyDevice(t)
	if r := login(t, h, nil); r.Code != conf.SUCCESS {
		t.Errorf("旧版登录不依赖指纹查询, got %d", r.Code)
	}
}

func TestRegister_WithDevice(t *testing.T) {
	o, h := setupSessionTest(t)
	const phone = "+6590000202"
	body := deviceBody(sessionDeviceB)
	for k, v := range map[string]interface{}{"phone_number": phone, "username": "newuser1", "password": keyTestPassword} {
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

// TestRegister_UsernameRule 用户名只能是 4 到 50 位字母或数字，前后空格不算；全局唯一，不分大小写。
func TestRegister_UsernameRule(t *testing.T) {
	_, h := setupSessionTest(t)
	for i, tc := range []struct {
		name string
		want int64
	}{
		{"abc", conf.PARAMS_ERROR}, {" abc ", conf.PARAMS_ERROR}, {"王小明明", conf.PARAMS_ERROR}, {"ab_cd", conf.PARAMS_ERROR},
		{"ａｂｃｄ", conf.PARAMS_ERROR}, {strings.Repeat("a", 51), conf.PARAMS_ERROR},
		{"Ab12", conf.SUCCESS}, {strings.Repeat("a", 50), conf.SUCCESS}, {"aB12", conf.USERNAME_TAKEN},
	} {
		body := asNewClient(map[string]interface{}{"phone_number": fmt.Sprintf("+65900003%02d", 10+i), "username": tc.name, "password": keyTestPassword})
		if r := post(t, h, "/auth/verify-sms", "", body); r.Code != tc.want {
			t.Errorf("%q code got %d, want %d", tc.name, r.Code, tc.want)
		}
	}
}

func TestRequireDeviceID(t *testing.T) {
	_, h := setupSessionTest(t)
	_, legacyRefresh := signFor(t, utils.TokenParams{DeviceID: utils.DefaultDeviceID})
	legacy := &utils.Claims{DeviceID: utils.DefaultDeviceID}
	t.Run("显式关掉", func(t *testing.T) {
		allowLegacyDevice(t)
		if err := CheckDeviceIDRequired(legacy, "/api/v1/friends/list"); err != nil {
			t.Fatalf("应放行: %v", err)
		}
	})

	// 不写配置就是新规则
	if r := login(t, h, nil); r.Code != conf.CLIENT_UPGRADE_REQUIRED {
		t.Errorf("旧版登录 code got %d", r.Code)
	}
	if r := login(t, h, deviceBody(sessionDeviceB)); r.Code != conf.SUCCESS {
		t.Errorf("新版登录 code got %d", r.Code)
	}
	if r := post(t, h, "/auth/refresh-token", "", map[string]interface{}{"refresh_token": legacyRefresh}); r.Code != conf.SUCCESS {
		t.Errorf("旧版刷新应放行，否则升级后换不了证, code got %d", r.Code)
	} else if _, c := tokenClaims(t, r, "token"); !c.IsLegacyDevice() {
		t.Errorf("刷新不能换出带设备号的 token, got %s", c.DeviceID)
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
	seedServerKey(t, o)
	legacy, _ := signFor(t, utils.TokenParams{DeviceID: utils.DefaultDeviceID})
	withDevice, _ := signFor(t, utils.TokenParams{DeviceID: keyTestDeviceID})
	legacyPending, _ := signFor(t, utils.TokenParams{DeviceID: utils.DefaultDeviceID, State: utils.TokenStatePending})

	for name, tc := range map[string]struct {
		token string
		body  map[string]interface{}
		want  int64
	}{
		"已有设备号": {withDevice, deviceBody(sessionDeviceB), conf.PARAMS_ERROR},
		"待授权":   {legacyPending, deviceBody(sessionDeviceB), conf.DEVICE_NOT_AUTHORIZED},
		"没有设备号": {legacy, map[string]interface{}{"device_type": "ios"}, conf.PARAMS_ERROR},
		"设备号不对": {legacy, deviceBody("xyz"), conf.PARAMS_ERROR},
	} {
		if r := post(t, h, "/auth/device-session", tc.token, tc.body); r.Code != tc.want {
			t.Errorf("%s: code got %d, want %d", name, r.Code, tc.want)
		}
	}

	for i := 0; i < 2; i++ {
		r := post(t, h, "/auth/device-session", legacy, deviceBody(sessionDeviceB))
		if r.Code != conf.SUCCESS || r.Data["auth_state"] != dto.AuthStatePending {
			t.Fatalf("第 %d 次: got %d %v", i+1, r.Code, r.Data["auth_state"])
		}
		for _, f := range []string{"token", "refresh_token"} {
			s, c := tokenClaims(t, r, f)
			if _, err := ValidateTokenFully(s); err != nil || c.DeviceID != sessionDeviceB || !c.IsPending() {
				t.Fatalf("第 %d 次 %s 不符: err=%v", i+1, f, err)
			}
		}
		var n int
		if err := o.Raw(`SELECT COUNT(*) FROM devices WHERE install_id = ? AND identity_fp = ''`, sessionDeviceB).QueryRow(&n); err != nil || n != 1 {
			t.Fatalf("第 %d 次: 应只有一行且不记指纹, got %d %v", i+1, n, err)
		}
	}
	if _, err := ValidateTokenFully(legacy); err != nil {
		t.Fatalf("旧 token 不应被作废: %v", err)
	}

	// 这台以前证明过，用旧 token 再换也要重新证明：设备号不是秘密
	sessionExec(t, o, `UPDATE devices SET identity_fp = (SELECT key_fingerprint FROM identity_keys WHERE user_id = ? LIMIT 1) WHERE install_id = ?`, keyTestUserID, sessionDeviceB)
	if r := post(t, h, "/auth/device-session", legacy, deviceBody(sessionDeviceB)); r.Data["auth_state"] != dto.AuthStatePending {
		t.Errorf("已有指纹的设备行 got %v", r.Data["auth_state"])
	}
	// 账号从没登记过公钥：没有东西可证明，直接正式，才能首次上传
	sessionExec(t, o, `DELETE FROM identity_keys`)
	if r := post(t, h, "/auth/device-session", legacy, deviceBody(sessionDeviceB)); r.Data["auth_state"] != dto.AuthStateFull {
		t.Errorf("没有公钥 got %v", r.Data["auth_state"])
	}
	// 查不出来不能当成没有公钥
	sessionExec(t, o, `DROP TABLE identity_keys`)
	if r := post(t, h, "/auth/device-session", legacy, deviceBody(sessionDeviceB)); r.Code != conf.SERVER_ERROR {
		t.Errorf("公钥查询失败 got %d", r.Code)
	}
}

func TestSetPassword_KeepsDeviceClaims(t *testing.T) {
	allowLegacyDevice(t) // 最后一段是旧版 token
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
	allowLegacyDevice(t)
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
	if r := post(t, h, "/devices/ios/deactivate", install, nil); r.Code != conf.SUCCESS || !isDeviceActive(t, o, keyTestDeviceID) {
		t.Fatalf("新版只清推送 token，不应停用, got %d", r.Code)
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

// legacyUpgradeMessages 旧版登录页、各页面原样显示的文案
var legacyUpgradeMessages = map[string]string{"zh-CN": "升级", "en-US": "update the App", "ja-JP": "更新"}

// TestDefaults_LegacyClientToldToUpgrade 不写任何开关：1.9.0 走到的每个入口都明确提示升级。
// 请求体与 1.9.0 发的一致（main 分支 auth_service.dart、key_service.dart）。
func TestDefaults_LegacyClientToldToUpgrade(t *testing.T) {
	o, h := setupSessionTest(t)
	token, _ := signFor(t, utils.TokenParams{DeviceID: utils.DefaultDeviceID})
	phone := "+6590000611"
	for name, tc := range map[string]struct {
		path, token string
		body        map[string]interface{}
	}{
		"登录":     {"/auth/login", "", map[string]interface{}{"phone_number": sessionTestPhone, "answer": 1, "math_token": "x", "password": keyTestPassword}},
		"没填密码登录": {"/auth/login", "", map[string]interface{}{"phone_number": sessionTestPhone, "answer": 1, "math_token": "x", "password": ""}},
		"注册":     {"/auth/verify-sms", "", map[string]interface{}{"phone_number": phone, "username": "legacyuser", "answer": 1, "math_token": "x", "password": keyTestPassword}},
		"无密码注册":  {"/auth/verify-sms", "", map[string]interface{}{"phone_number": phone, "username": "legacyuser", "answer": 1, "math_token": "x"}},
		"改密码":    {"/auth/password", token, map[string]interface{}{"old_password": keyTestPassword, "new_password": "New-pass-8642"}},
		"上报设备":   {"/devices/register", token, map[string]interface{}{"device_id": "x", "device_type": "ios", "push_token": "tk"}},
	} {
		for lang, want := range legacyUpgradeMessages {
			b, err := json.Marshal(tc.body)
			if err != nil {
				t.Fatal(err)
			}
			req := httptest.NewRequest(http.MethodPost, "/api/v1"+tc.path, strings.NewReader(string(b)))
			req.Header.Set("Accept-Language", lang)
			r := doKeyTestRequest(t, h, req, tc.token)
			if r.Code != conf.CLIENT_UPGRADE_REQUIRED || !strings.Contains(r.Msg, want) {
				t.Errorf("%s %s: got %d %q", name, lang, r.Code, r.Msg)
			}
		}
	}
	var n int
	if err := o.Raw(`SELECT COUNT(*) FROM users`).QueryRow(&n); err != nil || n != 1 {
		t.Errorf("被拒的注册不应建账号, got %d err=%v", n, err)
	}
}

// TestDefaults_PasswordlessAccount 不写任何开关时，没有密码的账号：登录、注册都被拒；
// 还在登录状态的升级后可以换证、设密码，再用密码登录。
func TestDefaults_PasswordlessAccount(t *testing.T) {
	o, h := setupSessionTest(t)
	sessionExec(t, o, `UPDATE users SET password_hash = NULL WHERE id = ?`, keyTestUserID)
	if r := login(t, h, deviceBody(sessionDeviceB)); r.Code != conf.PASSWORD_NOT_SET {
		t.Errorf("登录 code got %d", r.Code)
	}
	reg := deviceBody(sessionDeviceB)
	reg["phone_number"], reg["username"] = "+6590000612", "nopassword"
	if r := post(t, h, "/auth/verify-sms", "", reg); r.Code != conf.PASSWORD_REQUIRED {
		t.Errorf("注册 code got %d", r.Code)
	}

	// access token 已过期，只剩 refresh token：先续期，再换证
	_, legacyRefresh := signFor(t, utils.TokenParams{DeviceID: utils.DefaultDeviceID})
	r := post(t, h, "/auth/refresh-token", "", map[string]interface{}{"refresh_token": legacyRefresh})
	legacy, _ := tokenClaims(t, r, "token")
	r = post(t, h, "/auth/device-session", legacy, deviceBody(sessionDeviceB))
	token, _ := tokenClaims(t, r, "token")
	if r = post(t, h, "/auth/password", token, map[string]interface{}{"new_password": keyTestPassword}); r.Code != conf.SUCCESS {
		t.Fatalf("设密码 code got %d", r.Code)
	}
	if r = login(t, h, deviceBody(sessionDeviceB)); r.Code != conf.SUCCESS {
		t.Errorf("设完密码登录 code got %d", r.Code)
	}

	t.Run("显式关掉", func(t *testing.T) {
		switchOff(t, "reject_login_without_password")
		switchOff(t, "reject_register_without_password")
		sessionExec(t, o, `UPDATE users SET password_hash = NULL WHERE id = ?`, keyTestUserID)
		if r := login(t, h, deviceBody(sessionDeviceB)); r.Code != conf.SUCCESS || r.Data["has_password"] != false {
			t.Errorf("登录 code got %d", r.Code)
		}
		if r := post(t, h, "/auth/verify-sms", "", reg); r.Code != conf.SUCCESS || r.Data["has_password"] != false {
			t.Errorf("注册 code got %d", r.Code)
		}
	})
}

// signUntyped 签一个没有 typ 字段的 token，和 2026-12 之前签发的一样
func signUntyped(t *testing.T, ttl time.Duration) string {
	t.Helper()
	now := time.Now()
	s, err := jwt.NewWithClaims(jwt.SigningMethodHS256, jwt.MapClaims{
		"user_id": keyTestUserID, "device_id": utils.DefaultDeviceID, "tv": 0, "exp": now.Add(ttl).Unix(), "iat": now.Unix(),
	}).SignedString([]byte(os.Getenv("JWT_SECRET")))
	if err != nil {
		t.Fatal(err)
	}
	return s
}

// TestRefresh_OnlyRefreshToken access token 不能当 refresh token 用，有没有类型字段都一样
func TestRefresh_OnlyRefreshToken(t *testing.T) {
	_, h := setupSessionTest(t)
	for name, p := range map[string]utils.TokenParams{
		"旧设备号": {DeviceID: utils.DefaultDeviceID}, "新设备号": {DeviceID: keyTestDeviceID},
	} {
		access, refresh := signFor(t, p)
		if r := refreshWith(t, h, access); r.Code != conf.TOKEN_INVALID {
			t.Errorf("%s access token got %d", name, r.Code)
		}
		r := refreshWith(t, h, refresh)
		renewed, _ := tokenClaims(t, r, "token")
		if r = refreshWith(t, h, renewed); r.Code != conf.TOKEN_INVALID {
			t.Errorf("%s 续期得到的 token 不能再续期, got %d", name, r.Code)
		}
	}
	if r := refreshWith(t, h, signUntyped(t, utils.AccessTokenTTL)); r.Code != conf.TOKEN_INVALID {
		t.Errorf("没有类型的 access token got %d", r.Code)
	}
	for _, ttl := range []time.Duration{utils.RefreshTokenTTL, utils.AccessTokenTTL + 24*time.Hour} {
		if r := refreshWith(t, h, signUntyped(t, ttl)); r.Code != conf.SUCCESS {
			t.Errorf("没有类型、有效期 %s 的 refresh token got %d", ttl, r.Code)
		}
	}
}

func refreshWith(t *testing.T, h http.Handler, token string) keyTestResp {
	t.Helper()
	return post(t, h, "/auth/refresh-token", "", map[string]interface{}{"refresh_token": token})
}

// TestLegacyTokenUntil 过了截止日，旧 token 换证、续期一律 2201，带设备号的不受影响
func TestLegacyTokenUntil(t *testing.T) {
	_, h := setupSessionTest(t)
	legacy, legacyRefresh := signFor(t, utils.TokenParams{DeviceID: utils.DefaultDeviceID})
	current, _ := signFor(t, utils.TokenParams{DeviceID: keyTestDeviceID})
	t.Cleanup(func() { _ = web.AppConfig.Set("legacy_token_until", "") })
	day := func(offset int) string { return time.Now().AddDate(0, 0, offset).Format(time.DateOnly) }
	for _, tc := range []struct {
		until string
		want  int64
	}{{"", conf.SUCCESS}, {day(1), conf.SUCCESS}, {day(0), conf.SUCCESS}, {"写错了", conf.SUCCESS}, {day(-1), conf.TOKEN_INVALID}} {
		if err := web.AppConfig.Set("legacy_token_until", tc.until); err != nil {
			t.Fatal(err)
		}
		if r := post(t, h, "/auth/device-session", legacy, deviceBody(sessionDeviceB)); r.Code != tc.want {
			t.Errorf("%q 换证 got %d", tc.until, r.Code)
		}
		if r := refreshWith(t, h, legacyRefresh); r.Code != tc.want {
			t.Errorf("%q 续期 got %d", tc.until, r.Code)
		}
		if _, err := ValidateTokenFully(current); err != nil {
			t.Errorf("%q 带设备号的 token: %v", tc.until, err)
		}
	}
}
