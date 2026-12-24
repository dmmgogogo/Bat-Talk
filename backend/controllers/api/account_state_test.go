// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/auth"
	"secure-chat/utils"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/server/web"
)

// 一次性密码和封禁在用户接口上的表现，与客户端的约定见 docs/admin-console.md。

const tempTestPassword = "Temp-pass-7KQ4mW"

func noAudit(orm.TxOrmer, *auth.User) error { return nil }

func setupAccountStateTest(t *testing.T) (orm.Ormer, http.Handler) {
	t.Helper()
	o, h := setupSessionTest(t)
	allowLegacyDevice(t) // 用例里有不带设备号的登录
	r := h.(*web.ControllerRegister)
	r.Add("/api/v1/auth/profile", &AuthController{}, web.WithRouterMethods(&AuthController{}, "get:GetProfile;put:UpdateProfile"))
	r.Add("/api/v1/devices/list", &DeviceController{}, web.WithRouterMethods(&DeviceController{}, "get:GetUserDevices"))
	r.Add("/api/v1/ws/connect", &WebSocketController{}, web.WithRouterMethods(&WebSocketController{}, "get:Connect"))
	return o, h
}

// rawRequest 要看 HTTP 状态时用
func rawRequest(h http.Handler, method, path, token string) (int, string) {
	r := httptest.NewRequest(method, "/api/v1"+path, strings.NewReader("{}"))
	r.Header.Set("Authorization", "Bearer "+token)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w.Code, w.Body.String()
}

func wantRaw(t *testing.T, h http.Handler, method, path, token string, status int, code string) {
	t.Helper()
	gotStatus, body := rawRequest(h, method, path, token)
	if gotStatus != status || !strings.Contains(strings.ReplaceAll(body, " ", ""), `"code":`+code) {
		t.Errorf("%s %s: status=%d body=%s, want %d 和业务码 %s", method, path, gotStatus, body, status, code)
	}
}

func resetToTemp(t *testing.T, expiresAt time.Time) {
	t.Helper()
	hash, err := utils.HashPassword(tempTestPassword)
	if err != nil {
		t.Fatal(err)
	}
	if err := auth.ResetUserPassword(keyTestUserID, hash, expiresAt, noAudit); err != nil {
		t.Fatal(err)
	}
}

func str(r keyTestResp, k string) string { s, _ := r.Data[k].(string); return s }

func TestTempPassword(t *testing.T) {
	o, h := setupAccountStateTest(t)
	old := login(t, h, nil)
	if old.Code != conf.SUCCESS || old.Data["must_change_password"] != false {
		t.Fatalf("普通登录: %+v", old)
	}
	// 旧版行（install_id 为空）和新版行的推送凭据都要清掉
	sessionExec(t, o, `UPDATE devices SET push_token = 'p', voip_token = 'v', call_push = 1`)
	sessionExec(t, o, `INSERT INTO devices (user_id, device_id, device_type, push_token, created_at, updated_at) VALUES (?, 'old', 'android', 'p2', NOW(), NOW())`, keyTestUserID)

	resetToTemp(t, time.Now().Add(auth.TempPasswordTTL))
	var left int
	if err := o.Raw(`SELECT COUNT(*) FROM devices WHERE push_token <> '' OR voip_token <> '' OR call_push <> 0`).QueryRow(&left); err != nil || left != 0 {
		t.Errorf("还有 %d 台设备留着推送凭据, err=%v", left, err)
	}
	wantRaw(t, h, "GET", "/auth/profile", str(old, "token"), 200, "2201")
	if r := login(t, h, nil); r.Code != conf.PASSWORD_INCORRECT {
		t.Errorf("原密码还能用: %d", r.Code)
	}

	// 账号有身份公钥、这台设备没证明过：拿到的是待授权 token，仍要能改密码
	sessionExec(t, o, `INSERT INTO identity_keys (user_id, device_id, identity_key, key_fingerprint, created_at, updated_at) VALUES (?, ?, 'k', 'ffff', NOW(), NOW())`, keyTestUserID, utils.DefaultDeviceID)
	r := login(t, h, map[string]interface{}{"password": tempTestPassword, "device_id": sessionDeviceB, "device_type": "ios"})
	if r.Code != conf.SUCCESS || r.Data["must_change_password"] != true || r.Data["auth_state"] != dto.AuthStatePending {
		t.Fatalf("一次性密码登录: %+v", r)
	}
	token := str(r, "token")
	status, body := rawRequest(h, "GET", "/auth/profile", token)
	if status != 200 || !strings.Contains(strings.ReplaceAll(body, " ", ""), `"must_change_password":true`) {
		t.Errorf("读取资料: %d %s", status, body)
	}
	for _, p := range [][2]string{{"PUT", "/auth/profile"}, {"GET", "/devices/list"}, {"POST", "/devices/register"}, {"POST", "/auth/device-session"}, {"GET", "/ws/connect"}} {
		wantRaw(t, h, p[0], p[1], token, 403, "2711")
	}
	if r := post(t, h, "/auth/refresh-token", "", map[string]interface{}{"refresh_token": str(r, "refresh_token")}); r.Code != conf.MUST_CHANGE_PASSWORD {
		t.Errorf("续期 code=%d", r.Code)
	}

	change := func(oldPw, newPw string) keyTestResp {
		return post(t, h, "/auth/password", token, map[string]interface{}{"old_password": oldPw, "new_password": newPw})
	}
	if r := change("wrong-password-1", "New-pass-2468"); r.Code != conf.PASSWORD_INCORRECT {
		t.Errorf("旧密码错误 code=%d", r.Code)
	}
	if r := change(tempTestPassword, tempTestPassword); r.Code != conf.PASSWORD_WEAK {
		t.Errorf("沿用一次性密码 code=%d", r.Code)
	}
	r = change(tempTestPassword, "New-pass-2468")
	if r.Code != conf.SUCCESS {
		t.Fatalf("改密码: %+v", r)
	}
	// 标记清除后恢复成普通的待授权 token
	wantRaw(t, h, "GET", "/devices/list", str(r, "token"), 200, "2204")
	if r := login(t, h, map[string]interface{}{"password": "New-pass-2468"}); r.Code != conf.SUCCESS || r.Data["must_change_password"] != false {
		t.Errorf("新密码登录: %+v", r)
	}
}

func TestTempPassword_Expired(t *testing.T) {
	o, h := setupAccountStateTest(t)
	resetToTemp(t, time.Now().Add(time.Hour))
	token := str(login(t, h, map[string]interface{}{"password": tempTestPassword}), "token")
	sessionExec(t, o, `UPDATE users SET temp_password_expires_at = ?`, time.Now().Add(-time.Minute))

	if r := login(t, h, map[string]interface{}{"password": tempTestPassword}); r.Code != conf.TEMP_PASSWORD_EXPIRED {
		t.Errorf("过期后登录 code=%d", r.Code)
	}
	if r := login(t, h, map[string]interface{}{"password": "wrong-password-1"}); r.Code != conf.PASSWORD_INCORRECT {
		t.Errorf("密码不对时不能透露已过期 code=%d", r.Code)
	}
	if r := post(t, h, "/auth/password", token, map[string]interface{}{"old_password": tempTestPassword, "new_password": "New-pass-2468"}); r.Code != conf.TEMP_PASSWORD_EXPIRED {
		t.Errorf("过期后改密码 code=%d", r.Code)
	}
}

func TestBannedAccount(t *testing.T) {
	o, h := setupAccountStateTest(t)
	r := login(t, h, nil)
	token, refresh := str(r, "token"), map[string]interface{}{"refresh_token": str(r, "refresh_token")}

	if err := auth.SetUserBanned(keyTestUserID, true, noAudit); err != nil {
		t.Fatal(err)
	}
	if err := auth.SetUserBanned(keyTestUserID, true, noAudit); err != auth.ErrBanStateUnchanged {
		t.Errorf("重复封禁 err=%v", err)
	}
	if r := login(t, h, nil); r.Code != conf.ACCOUNT_BANNED {
		t.Errorf("封禁后登录 code=%d", r.Code)
	}
	if r := login(t, h, map[string]interface{}{"password": "wrong-password-1"}); r.Code != conf.PASSWORD_INCORRECT {
		t.Errorf("密码不对时不能透露已封禁 code=%d", r.Code)
	}
	if r := post(t, h, "/auth/refresh-token", "", refresh); r.Code != conf.ACCOUNT_BANNED {
		t.Errorf("封禁后续期 code=%d", r.Code)
	}
	wantRaw(t, h, "GET", "/auth/profile", token, 200, "2713")
	wantRaw(t, h, "GET", "/ws/connect", token, 403, "2713")

	// 改密码请求已通过鉴权、账号才被封禁：不能写入，否则会签发出有效的新 token
	var hash string
	if err := o.Raw(`SELECT password_hash FROM users WHERE id = ?`, keyTestUserID).QueryRow(&hash); err != nil {
		t.Fatal(err)
	}
	if _, err := auth.SetUserPassword(keyTestUserID, hash, "x", utils.DefaultDeviceID); err != auth.ErrPasswordChanged {
		t.Errorf("封禁后仍能写入密码 err=%v", err)
	}

	if err := auth.SetUserBanned(keyTestUserID, false, noAudit); err != nil {
		t.Fatal(err)
	}
	wantRaw(t, h, "GET", "/auth/profile", token, 200, "2201")
	if r := login(t, h, nil); r.Code != conf.SUCCESS {
		t.Errorf("解封后登录 code=%d", r.Code)
	}
}

// TestRevokedReasonCodes 旧登录是因封禁、管理员重置还是改密码失效的，续期和普通接口给不同的码。
func TestRevokedReasonCodes(t *testing.T) {
	_, h := setupAccountStateTest(t)
	sign := func(tv int) (string, string) {
		return signFor(t, utils.TokenParams{DeviceID: keyTestDeviceID, TokenVersion: tv})
	}
	ban := func() {
		t.Helper()
		for _, banned := range []bool{true, false} {
			if err := auth.SetUserBanned(keyTestUserID, banned, noAudit); err != nil {
				t.Fatal(err)
			}
		}
	}
	want := func(name string, tv int, code int64) {
		t.Helper()
		access, refresh := sign(tv)
		if r := refreshWith(t, h, refresh); r.Code != code {
			t.Errorf("%s 续期 got %d, want %d", name, r.Code, code)
		}
		wantRaw(t, h, "GET", "/auth/profile", access, 200, fmt.Sprint(code))
	}

	ban() // tv 0 → 1
	want("封禁后解封", 0, conf.REVOKED_BY_BAN)
	ban() // tv 1 → 2
	want("连续封禁两次，第一次之前的", 0, conf.REVOKED_BY_BAN)
	want("连续封禁两次，中间登录的", 1, conf.REVOKED_BY_BAN)
	legacy, _ := signFor(t, utils.TokenParams{DeviceID: utils.DefaultDeviceID})
	wantRaw(t, h, "GET", "/auth/profile", legacy, 200, "2201") // 旧版不认识新码

	resetToTemp(t, time.Now().Add(time.Hour)) // tv 2 → 3
	want("管理员重置", 2, conf.REVOKED_BY_RESET)
	want("封禁之后又重置，不再算封禁造成的", 0, conf.REVOKED_BY_RESET)
	ban() // tv 3 → 4
	want("重置之前的登录", 2, conf.REVOKED_BY_RESET)
	want("重置之后、封禁之前的登录", 3, conf.REVOKED_BY_BAN)

	r := login(t, h, map[string]interface{}{"password": tempTestPassword, "device_id": keyTestDeviceID, "device_type": "ios"})
	if r = post(t, h, "/auth/password", str(r, "token"), map[string]interface{}{"old_password": tempTestPassword, "new_password": "New-pass-2468"}); r.Code != conf.SUCCESS {
		t.Fatalf("改密码 got %d", r.Code)
	} // tv 4 → 5
	want("用户自己改了密码", 3, conf.TOKEN_INVALID)
}
