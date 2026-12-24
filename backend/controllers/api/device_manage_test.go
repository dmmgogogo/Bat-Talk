// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/auth"
	"secure-chat/models/key"
	"secure-chat/utils"

	"secure-chat/pkg/redis"

	"github.com/beego/beego/v2/client/orm"
)

// 登录设备列表和单独下线的接口级测试

// stubHub 替换 Hub 的两个按设备方法，返回断开连接的调用记录
func stubHub(t *testing.T, online []string, err error, onDisconnect func()) *[]string {
	t.Helper()
	originalOnline, originalDisconnect := onlineDeviceIDs, disconnectDevice
	t.Cleanup(func() { onlineDeviceIDs, disconnectDevice = originalOnline, originalDisconnect })
	calls := &[]string{}
	onlineDeviceIDs = func(int64) ([]string, error) { return online, err }
	disconnectDevice = func(_ int64, deviceID string) (int, error) {
		*calls = append(*calls, deviceID)
		if onDisconnect != nil {
			onDisconnect()
		}
		return 0, err
	}
	return calls
}

func listDevices(t *testing.T, h http.Handler, token string) (int64, map[string]map[string]interface{}, string) {
	t.Helper()
	req := httptest.NewRequest(http.MethodGet, "/api/v1/devices/list", nil)
	req.Header.Set("Authorization", "Bearer "+token)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	var resp struct {
		Code int64                    `json:"code"`
		Data []map[string]interface{} `json:"data"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	items := map[string]map[string]interface{}{}
	for _, d := range resp.Data {
		id, _ := d["device_id"].(string)
		if items[id] != nil {
			t.Fatalf("设备 %q 重复", id)
		}
		items[id] = d
	}
	return resp.Code, items, rec.Body.String()
}

func TestDeviceList(t *testing.T) {
	o, h := setupB2Test(t)
	sessionExec(t, o, "UPDATE devices SET device_name = 'a\u202eb\nc' WHERE install_id = ?", b2DeviceB)
	for deviceType, push := range map[string]string{"ios": "", "android": "push-legacy"} {
		sessionExec(t, o, `INSERT INTO devices (user_id, device_id, device_type, push_token, created_at, updated_at) VALUES (?, 'old', ?, ?, NOW(), NOW())`, b2User, deviceType, push)
	}
	sessionExec(t, o, `INSERT INTO devices (user_id, device_id, install_id, device_type, is_active, created_at, updated_at) VALUES (?, ?, ?, 'ios', 0, NOW(), NOW())`,
		b2User, sessionDeviceB, sessionDeviceB)
	token := b2Formal(t, b2DeviceA)

	stubHub(t, []string{b2DeviceB, utils.DefaultDeviceID}, nil, nil)
	code, items, _ := listDevices(t, h, token)
	if code != conf.SUCCESS || len(items) != 3 {
		t.Fatalf("应有 A、B 和一条旧版行, got code=%d %d 条", code, len(items))
	}
	for id, d := range items {
		if d["authorized"] != true {
			t.Errorf("账号没有公钥时 %q 应为已授权", id)
		}
	}

	_, pub := b2Identity(t, 1)
	fp := seedB2Key(t, o, b2User, pub)
	sessionExec(t, o, `UPDATE devices SET identity_fp = ? WHERE install_id = ?`, fp, b2DeviceA)
	_, items, body := listDevices(t, h, token)
	for id, want := range map[string]map[string]interface{}{
		b2DeviceA: {"is_current": true, "is_online": false, "is_legacy": false, "authorized": true, "device_type": "ios", "last_seen_at": nil},
		b2DeviceB: {"is_current": false, "is_online": true, "is_legacy": false, "authorized": false, "device_name": "abc"},
		"":        {"is_current": false, "is_online": true, "is_legacy": true, "authorized": false, "device_type": "android"},
	} {
		if len(items[id]) != 9 {
			t.Errorf("设备 %q 应有 9 个字段, got %d", id, len(items[id]))
		}
		for field, v := range want {
			if items[id][field] != v {
				t.Errorf("设备 %q 的 %s got %v, want %v", id, field, items[id][field], v)
			}
		}
	}
	if strings.Contains(body, "push") {
		t.Error("响应里不应有推送 token")
	}

	stubHub(t, nil, errors.New("模拟 Hub 出错"), nil)
	if code, items, _ = listDevices(t, h, token); code != conf.SUCCESS || items[b2DeviceB]["is_online"] != false {
		t.Errorf("Hub 出错应按离线返回, got %d", code)
	}
	sessionExec(t, o, `DROP TABLE identity_keys`)
	if code, _, _ = listDevices(t, h, token); code != conf.SERVER_ERROR {
		t.Errorf("指纹查询失败应报错, got %d", code)
	}
}

func remove(t *testing.T, h http.Handler, token, device string) int64 {
	t.Helper()
	return post(t, h, "/devices/remove", token, map[string]interface{}{"device_id": device}).Code
}

func TestRemoveDevice(t *testing.T) {
	o, h := setupB2Test(t)
	tokenA, tokenB := b2Formal(t, b2DeviceA), b2Formal(t, b2DeviceB)
	refreshB, err := utils.GenerateRefreshToken(utils.TokenParams{UserID: b2User, DeviceID: b2DeviceB, DeviceVersion: 2})
	if err != nil {
		t.Fatal(err)
	}
	if got := callCode(t, h, http.MethodGet, "/api/v1/devices/list", tokenB); got != conf.SUCCESS { // 顺带把缓存写热
		t.Fatalf("移除前 B 应可用, got %d", got)
	}
	calls := stubHub(t, nil, errors.New("模拟 Hub 出错"), func() {
		if _, err := ValidateTokenFully(tokenB); !errors.Is(err, ErrDeviceSessionInvalid) {
			t.Errorf("断开连接时 B 的 token 应已失效, 否则会立刻重连: %v", err)
		}
	})
	if got := remove(t, h, tokenA, b2DeviceB); got != conf.SUCCESS {
		t.Fatalf("Hub 出错不应影响移除, got %d", got)
	}
	if len(*calls) != 1 || (*calls)[0] != b2DeviceB {
		t.Errorf("应断开 B 的连接, got %v", *calls)
	}
	if got := callCode(t, h, http.MethodGet, "/api/v1/devices/list", tokenB); got != conf.TOKEN_INVALID {
		t.Errorf("B 的 token 应失效, got %d", got)
	}
	if r := post(t, h, "/auth/refresh-token", "", map[string]interface{}{"refresh_token": refreshB}); r.Code != conf.TOKEN_INVALID {
		t.Errorf("B 不应能续期, got %d", r.Code)
	}
	if b2Count(t, o, `SELECT COUNT(*) FROM devices WHERE install_id = ? AND session_version = 3 AND push_token = '' AND is_active = 0`, b2DeviceB) != 1 {
		t.Error("B 的设备行不符预期")
	}
	if b2Count(t, o, `SELECT COUNT(*) FROM devices WHERE install_id IN (?, ?) AND session_version = 2 AND push_token <> '' AND is_active = 1`, b2DeviceA, b2OtherDev) != 2 {
		t.Error("其他设备不应受影响")
	}
	if code, items, _ := listDevices(t, h, tokenA); code != conf.SUCCESS || len(items) != 1 {
		t.Errorf("A 应可用且列表只剩自己, got %d %d", code, len(items))
	}

	// 移除不是拉黑：重新登录后可用，旧 token 仍无效
	d, err := auth.UpsertInstallDevice(b2User, b2DeviceB, "", "ios")
	if err != nil {
		t.Fatal(err)
	}
	fresh, err := utils.GenerateToken(utils.TokenParams{UserID: b2User, DeviceID: b2DeviceB, DeviceVersion: d.SessionVersion})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := ValidateTokenFully(fresh); err != nil {
		t.Errorf("重新登录后应可用: %v", err)
	}
	if _, err := ValidateTokenFully(tokenB); err == nil {
		t.Error("旧 token 不应复活")
	}
}

// 被移除的设备重新登录只能拿到待授权 token；其他设备不受影响。
func TestRemoveDevice_ReloginNeedsActivation(t *testing.T) {
	o, h := setupSessionTest(t)
	stubHub(t, nil, nil, nil)
	fp := seedServerKey(t, o)
	for _, id := range []string{keyTestDeviceID, sessionDeviceB} {
		login(t, h, deviceBody(id))
		sessionExec(t, o, `UPDATE devices SET identity_fp = ? WHERE user_id = ? AND install_id = ?`, fp, keyTestUserID, id)
	}
	caller, _ := tokenClaims(t, login(t, h, deviceBody(sessionDeviceB)), "token")
	if got := loginAuthState(t, h, keyTestDeviceID); got != dto.AuthStateFull {
		t.Fatalf("移除前应是正式, got %s", got)
	}
	if got := remove(t, h, caller, keyTestDeviceID); got != conf.SUCCESS {
		t.Fatalf("移除失败, got %d", got)
	}
	if got := loginAuthState(t, h, keyTestDeviceID); got != dto.AuthStatePending {
		t.Errorf("被移除后重新登录应是待授权, got %s", got)
	}
	if got := loginAuthState(t, h, sessionDeviceB); got != dto.AuthStateFull {
		t.Errorf("其他设备不应受影响, got %s", got)
	}
}

func loginAuthState(t *testing.T, h http.Handler, device string) string {
	t.Helper()
	r := login(t, h, deviceBody(device))
	if r.Code != conf.SUCCESS {
		t.Fatalf("登录失败, got %d", r.Code)
	}
	state, _ := r.Data["auth_state"].(string)
	return state
}

// 登出带 forget_identity 时，重新登录要重新授权；不带时行为不变。
// 待授权、会话版本不符的 token 不能清掉设备行的授权。
func TestLogout_ForgetIdentity(t *testing.T) {
	for _, tc := range []struct {
		name   string
		params utils.TokenParams
		body   map[string]interface{}
		want   string
	}{
		{"带标志", utils.TokenParams{}, map[string]interface{}{"forget_identity": true}, dto.AuthStatePending},
		{"不带", utils.TokenParams{}, nil, dto.AuthStateFull},
		{"明确不清", utils.TokenParams{}, map[string]interface{}{"forget_identity": false}, dto.AuthStateFull},
		{"待授权 token", utils.TokenParams{State: utils.TokenStatePending}, map[string]interface{}{"forget_identity": true}, dto.AuthStateFull},
		{"会话版本不符", utils.TokenParams{DeviceVersion: 9}, map[string]interface{}{"forget_identity": true}, dto.AuthStateFull},
	} {
		t.Run(tc.name, func(t *testing.T) {
			o, h := setupSessionTest(t)
			stubHub(t, nil, nil, nil)
			fp := seedServerKey(t, o)
			login(t, h, deviceBody(sessionDeviceB))
			sessionExec(t, o, `UPDATE devices SET identity_fp = ? WHERE user_id = ?`, fp, keyTestUserID)
			tc.params.DeviceID = keyTestDeviceID
			access, _ := signFor(t, tc.params)
			if r := post(t, h, "/auth/logout", access, tc.body); r.Code != conf.SUCCESS {
				t.Fatalf("登出应成功, got %d", r.Code)
			}
			if got := loginAuthState(t, h, keyTestDeviceID); got != tc.want {
				t.Errorf("auth_state got %s, want %s", got, tc.want)
			}
			if got := loginAuthState(t, h, sessionDeviceB); got != dto.AuthStateFull {
				t.Errorf("另一台不应受影响, got %s", got)
			}
		})
	}
}

// 会话已失效但缓存还是旧值时，请求能过入口校验，锁内必须再拦一次：
// 否则被移除的设备能把自己写回在用，继续收推送。
func TestRevokedSession_StaleCacheCannotWriteDevice(t *testing.T) {
	for _, tc := range []struct{ name, change string }{
		{"设备被移除", `UPDATE devices SET session_version = session_version + 1, is_active = 0, push_token = '' WHERE install_id = '` + b2DeviceB + `'`},
		{"改过密码", `UPDATE users SET token_version = token_version + 1 WHERE id = ` + fmt.Sprint(b2User)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			o, h := setupB2Test(t)
			calls := stubHub(t, nil, nil, nil)
			token := b2Formal(t, b2DeviceB)
			if _, err := ValidateTokenFully(token); err != nil { // 写入缓存
				t.Fatal(err)
			}
			sessionExec(t, o, tc.change)
			dump := func() string {
				var s string
				if err := o.Raw(`SELECT GROUP_CONCAT(install_id, is_active, COALESCE(push_token, ''), session_version ORDER BY id) FROM devices`).QueryRow(&s); err != nil {
					t.Fatal(err)
				}
				return s
			}
			before := dump()
			if _, err := ValidateTokenFully(token); err != nil {
				t.Fatalf("前提不成立，入口已经拦下: %v", err)
			}
			body := `{"device_id":"x","device_type":"ios","push_token":"stolen"}`
			for method, path := range map[string]string{http.MethodPost: "/devices/register", http.MethodPut: "/devices/push-token"} {
				r := doKeyTestRequest(t, h, httptest.NewRequest(method, "/api/v1"+path, strings.NewReader(body)), token)
				if r.Code != conf.TOKEN_INVALID {
					t.Errorf("%s: code got %d", path, r.Code)
				}
			}
			// 移除另一台同样要拦
			if got := remove(t, h, token, b2DeviceA); got != conf.TOKEN_INVALID || len(*calls) != 0 {
				t.Errorf("移除: code got %d, 断开 %v", got, *calls)
			}
			if after := dump(); after != before {
				t.Errorf("设备表不应有改动:\n%s\n%s", before, after)
			}
		})
	}
}

func TestRemoveDevice_Rejected(t *testing.T) {
	o, h := setupB2Test(t)
	calls := stubHub(t, nil, nil, nil)
	tokenA := b2Formal(t, b2DeviceA)
	for _, tc := range []struct {
		name, token, target string
		want                int64
	}{
		{"本机", tokenA, b2DeviceA, conf.PARAMS_ERROR},
		{"空设备号", tokenA, "", conf.PARAMS_ERROR},
		{"旧版设备", tokenA, utils.DefaultDeviceID, conf.PARAMS_ERROR},
		{"别人的设备", tokenA, b2OtherDev, conf.NOT_FOUND},
		{"待授权", b2Pending(t, b2DeviceA), b2DeviceB, conf.DEVICE_NOT_AUTHORIZED},
	} {
		if got := remove(t, h, tc.token, tc.target); got != tc.want {
			t.Errorf("%s: code got %d, want %d", tc.name, got, tc.want)
		}
	}
	// A 刚被另一台移除，缓存还是旧值：能过入口校验，但不能再移除别人
	if _, err := ValidateTokenFully(tokenA); err != nil {
		t.Fatal(err)
	}
	sessionExec(t, o, `UPDATE devices SET session_version = 3 WHERE install_id = ?`, b2DeviceA)
	if got := remove(t, h, tokenA, b2DeviceB); got != conf.TOKEN_INVALID {
		t.Errorf("已被移除的设备: code got %d", got)
	}
	if n := b2Count(t, o, `SELECT COUNT(*) FROM devices WHERE install_id IN (?, ?) AND session_version = 2 AND is_active = 1`, b2DeviceB, b2OtherDev); n != 2 || len(*calls) != 0 {
		t.Errorf("被拒绝时不应有改动, got %d 行, 断开 %v", n, *calls)
	}
}

// 不变式：设备从列表里消失，它的 token 就必须全部失效。下面三条是设备能主动触发的途径。

func pushTokenOf(t *testing.T, o orm.Ormer, device string) string {
	t.Helper()
	var s string
	if err := o.Raw(`SELECT COALESCE(push_token, '') FROM devices WHERE install_id = ?`, device).QueryRow(&s); err != nil {
		t.Fatal(err)
	}
	return s
}

func TestDeactivateAPI_InstallDeviceStaysListed(t *testing.T) {
	o, h := setupB2Test(t)
	stubHub(t, nil, nil, nil)
	tokenB := b2Formal(t, b2DeviceB)
	if r := post(t, h, "/devices/ios/deactivate", tokenB, nil); r.Code != conf.SUCCESS {
		t.Fatalf("code got %d", r.Code)
	}
	if got := pushTokenOf(t, o, b2DeviceB); got != "" {
		t.Error("推送 token 应清掉")
	}
	if _, items, _ := listDevices(t, h, b2Formal(t, b2DeviceA)); items[b2DeviceB] == nil {
		t.Error("token 仍有效的设备不能从列表里消失")
	}
	if _, err := ValidateTokenFully(tokenB); err != nil {
		t.Errorf("只清推送，不应作废登录: %v", err)
	}
}

func TestPushTokenTakenOver_InstallDeviceStaysListed(t *testing.T) {
	o, h := setupB2Test(t)
	stubHub(t, nil, nil, nil)
	other := b2Token(t, utils.TokenParams{UserID: b2OtherUser, DeviceID: b2OtherDev})
	body := map[string]interface{}{"device_id": "x", "device_type": "ios", "push_token": "push-" + b2DeviceB}
	if r := post(t, h, "/devices/register", other, body); r.Code != conf.SUCCESS {
		t.Fatalf("code got %d", r.Code)
	}
	if pushTokenOf(t, o, b2DeviceB) != "" || pushTokenOf(t, o, b2OtherDev) != "push-"+b2DeviceB {
		t.Error("推送 token 应只留在最后写入的行")
	}
	if _, items, _ := listDevices(t, h, b2Formal(t, b2DeviceA)); items[b2DeviceB] == nil {
		t.Error("别的账号上报同一个推送 token 不能让设备隐身")
	}
}

func TestLogout_InvalidatesEveryTokenOfDevice(t *testing.T) {
	o, h := setupB2Test(t)
	stubHub(t, nil, nil, nil)
	tokenA, tokenB := b2Formal(t, b2DeviceA), b2Formal(t, b2DeviceB)
	// 同一台设备的另一个 token，登出时不带上来
	spare, err := utils.GenerateRefreshToken(utils.TokenParams{UserID: b2User, DeviceID: b2DeviceB, DeviceVersion: 2})
	if err != nil {
		t.Fatal(err)
	}
	// 同一秒内参数相同的 token 串也相同，黑名单会影响其他用例
	t.Cleanup(func() {
		sum := sha256.Sum256([]byte(tokenB))
		_, _ = redis.RDB().Del("jwt:blacklist:" + hex.EncodeToString(sum[:]))
	})
	if _, err := ValidateTokenFully(spare); err != nil { // 顺带把缓存写热
		t.Fatal(err)
	}
	if r := post(t, h, "/auth/logout", tokenB, nil); r.Code != conf.SUCCESS {
		t.Fatalf("code got %d", r.Code)
	}
	if _, items, _ := listDevices(t, h, tokenA); items[b2DeviceB] != nil || items[b2DeviceA] == nil {
		t.Error("登出后列表应只剩 A")
	}
	if _, err := ValidateTokenFully(spare); !errors.Is(err, ErrDeviceSessionInvalid) {
		t.Errorf("从列表消失后，没带上来的 token 也应失效: %v", err)
	}
	if b2Count(t, o, `SELECT COUNT(*) FROM devices WHERE install_id = ? AND session_version = 3 AND is_active = 0 AND push_token = ''`, b2DeviceB) != 1 {
		t.Error("B 的设备行不符预期")
	}

	// 重新登录取新版本；迟到的重复登出不能影响它
	d, err := auth.UpsertInstallDevice(b2User, b2DeviceB, "", "ios")
	if err != nil {
		t.Fatal(err)
	}
	fresh, err := utils.GenerateToken(utils.TokenParams{UserID: b2User, DeviceID: b2DeviceB, DeviceVersion: d.SessionVersion})
	if err != nil {
		t.Fatal(err)
	}
	post(t, h, "/auth/logout", tokenB, map[string]interface{}{"refresh_token": spare})
	if _, err := ValidateTokenFully(fresh); err != nil {
		t.Errorf("重新登录后的 token 应有效: %v", err)
	}
	if _, items, _ := listDevices(t, h, tokenA); items[b2DeviceB] == nil {
		t.Error("重新登录后应回到列表里")
	}
}

// TestRefresh_DeviceRemovedCode 桌面被移除时续期返回 DEVICE_REMOVED，其余一律 TOKEN_INVALID：
// 旧版手机不认识新错误码；主动登出保留密钥的、改密码的、移除后又登录过的都不能让客户端清密钥。
func TestRefresh_DeviceRemovedCode(t *testing.T) {
	removeB := func(t *testing.T, h http.Handler) {
		if got := remove(t, h, b2Formal(t, b2DeviceA), b2DeviceB); got != conf.SUCCESS {
			t.Fatalf("移除 got %d", got)
		}
	}
	changePassword := func(t *testing.T, o orm.Ormer) {
		sessionExec(t, o, `UPDATE users SET token_version = token_version + 1 WHERE id = ?`, b2User)
	}
	for _, tc := range []struct {
		name, deviceType string
		act              func(t *testing.T, o orm.Ormer, h http.Handler)
		want             int64
	}{
		{"Mac 被移除", "macos", func(t *testing.T, _ orm.Ormer, h http.Handler) { removeB(t, h) }, conf.DEVICE_REMOVED},
		{"Mac 被移除后又改了密码", "macos", func(t *testing.T, o orm.Ormer, h http.Handler) { removeB(t, h); changePassword(t, o) }, conf.DEVICE_REMOVED},
		{"手机被移除", "ios", func(t *testing.T, _ orm.Ormer, h http.Handler) { removeB(t, h) }, conf.TOKEN_INVALID},
		{"只改了密码", "macos", func(t *testing.T, o orm.Ormer, _ http.Handler) { changePassword(t, o) }, conf.TOKEN_INVALID},
		{"移除后又登录过", "macos", func(t *testing.T, _ orm.Ormer, h http.Handler) {
			removeB(t, h)
			if _, err := auth.UpsertInstallDevice(b2User, b2DeviceB, "", "macos"); err != nil {
				t.Fatal(err)
			}
		}, conf.TOKEN_INVALID},
		{"主动登出，保留密钥", "macos", func(t *testing.T, _ orm.Ormer, _ http.Handler) {
			if ok, err := auth.DeactivateInstallDevice(b2User, b2DeviceB, 2, false); err != nil || !ok {
				t.Fatal(ok, err)
			}
		}, conf.TOKEN_INVALID},
		{"没有变化", "macos", func(*testing.T, orm.Ormer, http.Handler) {}, conf.SUCCESS},
	} {
		t.Run(tc.name, func(t *testing.T) {
			o, h := setupB2Test(t)
			stubHub(t, nil, nil, nil)
			sessionExec(t, o, `UPDATE devices SET device_type = ?, identity_fp = 'fp' WHERE install_id = ?`, tc.deviceType, b2DeviceB)
			refresh, err := utils.GenerateRefreshToken(utils.TokenParams{UserID: b2User, DeviceID: b2DeviceB, DeviceVersion: 2})
			if err != nil {
				t.Fatal(err)
			}
			// 同一秒内签出的 token 串相同，别的用例登出时可能拉黑过它
			sum := sha256.Sum256([]byte(refresh))
			_, _ = redis.RDB().Del("jwt:blacklist:" + hex.EncodeToString(sum[:]))
			tc.act(t, o, h)
			if r := post(t, h, "/auth/refresh-token", "", map[string]interface{}{"refresh_token": refresh}); r.Code != tc.want {
				t.Errorf("续期 got %d, want %d", r.Code, tc.want)
			}
		})
	}
}

// 两个上报入口都能写入、清空来电推送能力；不传时保留已有值；取值不合法时整个请求不生效
func TestCallPushAPI(t *testing.T) {
	voip := strings.Repeat("0a1B2c3d", 8)
	for path, method := range map[string]string{"/devices/register": http.MethodPost, "/devices/push-token": http.MethodPut} {
		t.Run(path, func(t *testing.T) {
			o, h := setupB2Test(t)
			stubHub(t, nil, nil, nil)
			token := b2Formal(t, b2DeviceB)
			send := func(token, fields string) int64 {
				t.Helper()
				body := `{"device_id":"x","device_type":"ios","push_token":"tk"` + fields + `}`
				return doKeyTestRequest(t, h, httptest.NewRequest(method, "/api/v1"+path, strings.NewReader(body)), token).Code
			}
			state := func() string {
				t.Helper()
				var s string
				if err := o.Raw(`SELECT CONCAT(push_token, '/', voip_token, '/', call_push) FROM devices WHERE install_id = ?`, b2DeviceB).QueryRow(&s); err != nil {
					t.Fatal(err)
				}
				return s
			}
			for _, tc := range []struct{ name, fields, want string }{
				{"旧请求体", ``, "tk//0"},
				{"上报", `,"voip_token":"` + voip + `","call_push":1`, "tk/" + voip + "/1"},
				{"不传保留已有值", ``, "tk/" + voip + "/1"},
				{"null 等于不传", `,"voip_token":null,"call_push":null`, "tk/" + voip + "/1"},
				{"清空", `,"voip_token":"","call_push":0`, "tk//0"},
				{"最长 200", `,"voip_token":"` + strings.Repeat("a", 200) + `"`, "tk/" + strings.Repeat("a", 200) + "/0"},
			} {
				if code := send(token, tc.fields); code != conf.SUCCESS {
					t.Fatalf("%s: code got %d", tc.name, code)
				}
				if got := state(); got != tc.want {
					t.Errorf("%s: got %s, want %s", tc.name, got, tc.want)
				}
			}
			if _, items, raw := listDevices(t, h, token); items[b2DeviceB] == nil || strings.Contains(raw, "voip") || strings.Contains(raw, "aaaaaaaa") {
				t.Error("设备列表不能带出来电推送凭据")
			}

			sessionExec(t, o, `UPDATE devices SET push_token = 'keep', voip_token = 'aa', call_push = 1 WHERE install_id = ?`, b2DeviceB)
			for name, fields := range map[string]string{
				"超长":     `,"voip_token":"` + strings.Repeat("a", 201) + `"`,
				"太短":     `,"voip_token":"` + strings.Repeat("a", 63) + `"`,
				"不是十六进制": `,"voip_token":"` + strings.Repeat("z", 64) + `"`,
				"类型不对":   `,"voip_token":1`,
				"负数":     `,"call_push":-1`,
				"太大":     `,"call_push":128`,
				"不是整数":   `,"call_push":"1"`,
			} {
				if code := send(token, fields); code != conf.PARAMS_ERROR {
					t.Errorf("%s: code got %d", name, code)
				}
				if got := state(); got != "keep/aa/1" {
					t.Errorf("%s: 不合法的请求改了设备行: %s", name, got)
				}
			}
		})
	}
}

// 旧版客户端（default-device）传了也忽略
func TestCallPushAPI_LegacyIgnored(t *testing.T) {
	allowLegacyDevice(t)
	o, h := setupB2Test(t)
	token := b2Token(t, utils.TokenParams{UserID: b2User, DeviceID: utils.DefaultDeviceID})
	body := map[string]interface{}{"device_id": "x", "device_type": "ios", "push_token": "tk", "voip_token": strings.Repeat("a", 64), "call_push": 1}
	if r := post(t, h, "/devices/register", token, body); r.Code != conf.SUCCESS {
		t.Fatalf("code got %d", r.Code)
	}
	if n := b2Count(t, o, `SELECT COUNT(*) FROM devices WHERE user_id = ? AND install_id IS NULL AND push_token = 'tk' AND voip_token = '' AND call_push = 0`, b2User); n != 1 {
		t.Error("旧版行不应写入来电推送能力")
	}
}

// 改密码、重置身份、注销账号会让其他设备的登录失效，它们的推送凭据必须一起清掉，否则来电还会全屏响铃
func TestKickedDevicesLosePush(t *testing.T) {
	for name, tc := range map[string]struct {
		do   func(t *testing.T, o orm.Ormer, h http.Handler)
		want string
	}{
		"改密码": {func(t *testing.T, _ orm.Ormer, h http.Handler) {
			body := map[string]interface{}{"old_password": keyTestPassword, "new_password": "Brand-new-pass-1"}
			if r := post(t, h, "/auth/password", b2Formal(t, b2DeviceA), body); r.Code != conf.SUCCESS {
				t.Fatalf("改密码 code got %d", r.Code)
			}
		}, b2DeviceA},
		"改密码失败不清": {func(t *testing.T, _ orm.Ormer, _ http.Handler) {
			if _, err := auth.SetUserPassword(b2User, "不是当前的", "x", b2DeviceA); err != auth.ErrPasswordChanged {
				t.Fatalf("got %v", err)
			}
		}, b2DeviceA + "," + b2DeviceB},
		"重置身份": {func(t *testing.T, o orm.Ormer, _ http.Handler) {
			resetIdentityForTest(t, o, b2User, b2DeviceA)
		}, b2DeviceA},
		"注销账号": {func(t *testing.T, _ orm.Ormer, _ http.Handler) {
			if err := auth.SoftDeleteUser(b2User); err != nil {
				t.Fatal(err)
			}
		}, ""},
	} {
		t.Run(name, func(t *testing.T) {
			o, h := setupB2Test(t)
			stubHub(t, nil, nil, nil)
			sessionExec(t, o, `UPDATE devices SET voip_token = install_id, call_push = 1`)
			tc.do(t, o, h)
			var got string
			if err := o.Raw(`SELECT COALESCE(GROUP_CONCAT(install_id ORDER BY install_id), '') FROM devices
				WHERE user_id = ? AND (push_token <> '' OR voip_token <> '' OR call_push <> 0)`, b2User).QueryRow(&got); err != nil {
				t.Fatal(err)
			}
			if got != tc.want {
				t.Errorf("还能收到推送的设备 %q, want %q", got, tc.want)
			}
			if b2Count(t, o, `SELECT COUNT(*) FROM devices WHERE user_id = ? AND voip_token <> ''`, b2OtherUser) != 1 {
				t.Error("别的账号不该受影响")
			}
		})
	}
}

func resetIdentityForTest(t *testing.T, o orm.Ormer, userID int64, installID string) {
	t.Helper()
	upload := key.UploadIdentityKeyParams{UserID: userID, InstallID: installID, DeviceVersion: 2, IdentityKey: testKeyBase64(1)}
	first, err := key.UploadIdentityKey(upload)
	if err != nil {
		t.Fatal(err)
	}
	if n := b2Count(t, o, `SELECT COUNT(*) FROM devices WHERE user_id = ? AND voip_token <> ''`, userID); n != 1 {
		t.Fatalf("首次登记公钥要清掉其他设备的推送凭据, 剩 %d", n)
	}
	sessionExec(t, o, `UPDATE devices SET voip_token = install_id, call_push = 1 WHERE user_id = ?`, userID)
	if err := o.Raw(`SELECT password_hash FROM users WHERE id = ?`, userID).QueryRow(&upload.VerifiedPasswordHash); err != nil {
		t.Fatal(err)
	}
	upload.IdentityKey, upload.ExpectedFingerprint, upload.ResetIdentity = testKeyBase64(2), &first.Fingerprint, true
	if res, err := key.UploadIdentityKey(upload); err != nil || !res.Reset {
		t.Fatalf("重置失败: %v", err)
	}
}
