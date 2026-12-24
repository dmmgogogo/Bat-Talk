// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/beego/beego/v2/server/web"
	gws "github.com/gorilla/websocket"

	"secure-chat/conf"
	ws "secure-chat/services/websocket"
	"secure-chat/utils"
)

// TestWebSocketConnect_RejectsRestrictedTokens 待授权 token 连不上；旧版 token 默认也连不上。
// 不测旧版连上的情况：它会在后台取离线队列，与握手并发调用 redis.RDB()，公共库在那里有数据竞争。
func TestWebSocketConnect_RejectsRestrictedTokens(t *testing.T) {
	initTokenValidatorDeps(t)
	stubTokenVersion(t, func(int64) (int, error) { return 0, nil })
	original := getDeviceSessionVersion
	getDeviceSessionVersion = func(int64, string) (int, error) { return 0, nil }
	t.Cleanup(func() { getDeviceSessionVersion = original })
	originalCheck := isSessionCurrent
	isSessionCurrent = func(int64, int, string, int) (bool, error) { return true, nil }
	t.Cleanup(func() { isSessionCurrent = originalCheck })
	ws.InitWebSocketHub(nil)
	t.Cleanup(ws.ShutdownHub)

	cfg := *web.BConfig
	h := web.NewControllerRegisterWithCfg(&cfg)
	h.Add("/api/v1/ws/connect", &WebSocketController{}, web.WithRouterMethods(&WebSocketController{}, "get:Connect"))
	srv := httptest.NewServer(h)
	t.Cleanup(srv.Close)

	dial := func(p utils.TokenParams) int {
		t.Helper()
		p.UserID = 990310
		token, err := utils.GenerateToken(p)
		if err != nil {
			t.Fatal(err)
		}
		conn, resp, err := gws.DefaultDialer.Dial("ws"+strings.TrimPrefix(srv.URL, "http")+"/api/v1/ws/connect?token="+token, nil)
		if resp == nil {
			t.Fatalf("拨号失败: %v", err)
		}
		if err == nil {
			conn.Close()
		}
		return resp.StatusCode
	}

	full := utils.TokenParams{DeviceID: keyTestDeviceID}
	pending := utils.TokenParams{DeviceID: keyTestDeviceID, State: utils.TokenStatePending}
	legacy := utils.TokenParams{DeviceID: utils.DefaultDeviceID}
	if got := dial(full); got != http.StatusSwitchingProtocols {
		t.Errorf("正式 token got %d", got)
	}
	if got := dial(pending); got != http.StatusForbidden {
		t.Errorf("待授权 token got %d", got)
	}
	before := legacyWSRejected.Load()
	if got := dial(legacy); got != http.StatusForbidden {
		t.Errorf("旧版 token got %d", got)
	}
	if got := legacyWSRejected.Load() - before; got != 1 {
		t.Errorf("拒绝旧版应计 1 次, got %d", got)
	}
	if got := dial(full); got != http.StatusSwitchingProtocols {
		t.Errorf("带设备号的 token got %d", got)
	}
}

// startWSServer 起真实的 Hub 和连接接口，连着测试库
func startWSServer(t *testing.T) (http.Handler, func(token string) *gws.Conn) {
	t.Helper()
	ws.InitWebSocketHub(nil)
	t.Cleanup(ws.ShutdownHub)
	cfg := *web.BConfig
	cfg.CopyRequestBody = true
	h := web.NewControllerRegisterWithCfg(&cfg)
	h.Add("/api/v1/ws/connect", &WebSocketController{}, web.WithRouterMethods(&WebSocketController{}, "get:Connect"))
	h.Add("/api/v1/auth/logout", &AuthController{}, web.WithRouterMethods(&AuthController{}, "post:Logout"))
	h.Add("/api/v1/auth/account", &AuthController{}, web.WithRouterMethods(&AuthController{}, "delete:DeleteAccount"))
	srv := httptest.NewServer(h)
	t.Cleanup(srv.Close)
	return h, func(token string) *gws.Conn {
		t.Helper()
		conn, _, err := gws.DefaultDialer.Dial("ws"+strings.TrimPrefix(srv.URL, "http")+"/api/v1/ws/connect?token="+token, nil)
		if err != nil {
			t.Fatalf("握手应成功: %v", err)
		}
		t.Cleanup(func() { conn.Close() })
		return conn
	}
}

// staysOpen 连接在 wait 内有没有被服务端断开
func staysOpen(conn *gws.Conn, wait time.Duration) bool {
	_ = conn.SetReadDeadline(time.Now().Add(wait))
	for {
		if _, _, err := conn.ReadMessage(); err != nil {
			netErr, ok := err.(interface{ Timeout() bool })
			return ok && netErr.Timeout()
		}
	}
}

func waitOnlineDevices(t *testing.T, want int) {
	t.Helper()
	for deadline := time.Now().Add(3 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		ids, _ := ws.GetHub().OnlineDeviceIDs(keyTestUserID)
		if len(ids) == want {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("在线设备 got %d, want %d", len(ids), want)
		}
	}
}

// 握手时通过了校验（缓存还是旧值）、断开旧连接时还没登记的连接，登记后要被复核断开。
func TestWebSocketConnect_RechecksAfterRegister(t *testing.T) {
	for _, tc := range []struct {
		name, change string
		open         bool
	}{
		{"没有变化", "", true},
		{"设备已移除", `UPDATE devices SET session_version = session_version + 1 WHERE user_id = ?`, false},
		{"密码已改或身份已重置", `UPDATE users SET token_version = token_version + 1 WHERE id = ?`, false},
		{"设备行没了", `DELETE FROM devices WHERE user_id = ?`, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			o, _ := setupSessionTest(t)
			_, dial := startWSServer(t)
			token, _ := signFor(t, utils.TokenParams{DeviceID: keyTestDeviceID})
			if _, err := ValidateTokenFully(token); err != nil { // 写入两个缓存
				t.Fatal(err)
			}
			if tc.change != "" {
				sessionExec(t, o, tc.change, keyTestUserID)
			}
			if got := staysOpen(dial(token), 500*time.Millisecond); got != tc.open {
				t.Fatalf("连接保持 got %v, want %v", got, tc.open)
			}
		})
	}
}

func TestLogout_DisconnectsOnlyThisSession(t *testing.T) {
	o, _ := setupSessionTest(t)
	sessionExec(t, o, `INSERT INTO devices (user_id, device_id, install_id, device_type, created_at, updated_at) VALUES (?, ?, ?, 'ios', NOW(), NOW())`,
		keyTestUserID, sessionDeviceB, sessionDeviceB)
	h, dial := startWSServer(t)
	access, refresh := signFor(t, utils.TokenParams{DeviceID: keyTestDeviceID})
	pending, _ := signFor(t, utils.TokenParams{DeviceID: keyTestDeviceID, State: utils.TokenStatePending})
	other, _ := signFor(t, utils.TokenParams{DeviceID: sessionDeviceB})
	this, otherConn := dial(access), dial(other)
	waitOnlineDevices(t, 2)

	// 换证后作废待授权 token，不能断开这台设备的正式连接
	post(t, h, "/auth/logout", pending, nil)
	if !staysOpen(this, 200*time.Millisecond) {
		t.Fatal("待授权 token 登出不应断开连接")
	}

	this = dial(access) // 读超时后的连接不能再读，重连一条
	time.Sleep(50 * time.Millisecond)
	if r := post(t, h, "/auth/logout", access, map[string]interface{}{"refresh_token": refresh}); r.Code != conf.SUCCESS {
		t.Fatalf("code got %d", r.Code)
	}
	if staysOpen(this, 3*time.Second) {
		t.Fatal("登出后应断开这台设备")
	}
	waitOnlineDevices(t, 1)

	// 重新登录后，另一次登出请求带着旧 token 迟到：它此前已通过校验（用旧缓存、还没进黑名单来模拟）
	fresh, _ := signFor(t, utils.TokenParams{DeviceID: keyTestDeviceID, DeviceVersion: 1})
	freshConn := dial(fresh)
	waitOnlineDevices(t, 2)
	stale, _ := signFor(t, utils.TokenParams{DeviceID: keyTestDeviceID})
	original := getDeviceSessionVersion
	getDeviceSessionVersion = func(int64, string) (int, error) { return 0, nil }
	defer func() { getDeviceSessionVersion = original }()
	post(t, h, "/auth/logout", stale, nil)
	if !staysOpen(freshConn, 300*time.Millisecond) {
		t.Fatal("迟到的登出不应断开重新登录后的连接")
	}
	if !staysOpen(otherConn, 100*time.Millisecond) {
		t.Fatal("另一台不应受影响")
	}
}

func TestDeleteAccount_DisconnectsAllDevices(t *testing.T) {
	o, _ := setupSessionTest(t)
	sessionExec(t, o, `INSERT INTO devices (user_id, device_id, install_id, device_type, created_at, updated_at) VALUES (?, ?, ?, 'ios', NOW(), NOW())`,
		keyTestUserID, sessionDeviceB, sessionDeviceB)
	h, dial := startWSServer(t)
	a, _ := signFor(t, utils.TokenParams{DeviceID: keyTestDeviceID})
	b, _ := signFor(t, utils.TokenParams{DeviceID: sessionDeviceB})
	conns := []*gws.Conn{dial(a), dial(b)}
	waitOnlineDevices(t, 2)
	r := doKeyTestRequest(t, h, httptest.NewRequest(http.MethodDelete, "/api/v1/auth/account", strings.NewReader(`{"confirmation":"DELETE"}`)), a)
	if r.Code != conf.SUCCESS {
		t.Fatalf("code got %d %s", r.Code, r.Msg)
	}
	for i, c := range conns {
		if staysOpen(c, 3*time.Second) {
			t.Errorf("第 %d 台应断开", i+1)
		}
	}
}
