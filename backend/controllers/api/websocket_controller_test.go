package api

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/beego/beego/v2/server/web"
	gws "github.com/gorilla/websocket"

	ws "secure-chat/services/websocket"
	"secure-chat/utils"
)

// TestWebSocketConnect_RejectsRestrictedTokens 待授权 token 连不上；require_device_id 打开后旧版 token 连不上。
// 不测旧版连上的情况：它会在后台取离线队列，与握手并发调用 redis.RDB()，公共库在那里有数据竞争。
func TestWebSocketConnect_RejectsRestrictedTokens(t *testing.T) {
	initTokenValidatorDeps(t)
	stubTokenVersion(t, func(int64) (int, error) { return 0, nil })
	original := getDeviceSessionVersion
	getDeviceSessionVersion = func(int64, string) (int, error) { return 0, nil }
	t.Cleanup(func() { getDeviceSessionVersion = original })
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
	withRequireDeviceID(t)
	if got := dial(legacy); got != http.StatusForbidden {
		t.Errorf("开关打开时旧版 token got %d", got)
	}
	if got := dial(full); got != http.StatusSwitchingProtocols {
		t.Errorf("开关打开时带设备号的 token got %d", got)
	}
}
