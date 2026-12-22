package api

import (
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	gws "github.com/gorilla/websocket"

	"secure-chat/conf"
	"secure-chat/dto"
	ws "secure-chat/services/websocket"
	"secure-chat/utils"

	"std-library-slim/redis"
)

// Mac 版（device_type=macos）的接口级测试

const macTestDevice = "d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0"

// TestMacDevice_Lifecycle 两种登录方式各配两种退出方式，全程不影响手机，也不留下推送 token。
func TestMacDevice_Lifecycle(t *testing.T) {
	const phoneNumber = "+6590000201"
	device := map[string]interface{}{"device_id": macTestDevice, "device_type": "macos", "device_name": "我的 Mac"}
	signIn := map[string]func(t *testing.T, h http.Handler) keyTestResp{
		"登录": func(t *testing.T, h http.Handler) keyTestResp {
			mathToken, err := utils.SignMathToken(7, phoneNumber)
			if err != nil {
				t.Fatal(err)
			}
			body := map[string]interface{}{"phone_number": phoneNumber, "math_token": mathToken}
			for k, v := range device {
				body[k] = v
			}
			return login(t, h, body)
		},
		"旧token换证": func(t *testing.T, h http.Handler) keyTestResp {
			return post(t, h, "/auth/device-session", b2Token(t, utils.TokenParams{DeviceID: utils.DefaultDeviceID}), device)
		},
	}
	signOut := map[string]func(t *testing.T, h http.Handler, phone, mac string) int64{
		"手机移除": func(t *testing.T, h http.Handler, phone, _ string) int64 { return remove(t, h, phone, macTestDevice) },
		"自己登出": func(t *testing.T, h http.Handler, _, mac string) int64 {
			return post(t, h, "/auth/logout", mac, nil).Code
		},
	}
	for inName, in := range signIn {
		for outName, out := range signOut {
			t.Run(inName+"_"+outName, func(t *testing.T) {
				o, h := setupB2Test(t)
				stubHub(t, []string{macTestDevice}, nil, nil)
				phone := b2Formal(t, b2DeviceA)

				r := in(t, h)
				if r.Code != conf.SUCCESS || r.Data["auth_state"] != dto.AuthStateFull || r.Data["device_id"] != macTestDevice {
					t.Fatalf("got code=%d state=%v device=%v", r.Code, r.Data["auth_state"], r.Data["device_id"])
				}
				mac, _ := tokenClaims(t, r, "token")
				// 每个子用例重建表，同一秒内签出的 token 串相同，登出留下的黑名单会影响下一个
				t.Cleanup(func() {
					sum := sha256.Sum256([]byte(mac))
					_, _ = redis.RDB().Del("jwt:blacklist:" + hex.EncodeToString(sum[:]))
				})
				if code, _, _ := listDevices(t, h, mac); code != conf.SUCCESS {
					t.Fatalf("Mac 的 token 应可用, got %d", code)
				}

				if r := post(t, h, "/devices/register", mac, map[string]interface{}{"device_id": "x", "device_type": "macos", "push_provider": "apns", "push_token": "mac-push"}); r.Code != conf.SUCCESS {
					t.Fatalf("注册设备 got %d", r.Code)
				}
				if got := pushTokenOf(t, o, macTestDevice); got != "" {
					t.Error("注册时上报的推送 token 应忽略")
				}
				putToken := func(deviceType string) int64 {
					body := `{"device_id":"x","device_type":"` + deviceType + `","push_provider":"apns","push_token":"mac-push"}`
					return doKeyTestRequest(t, h, httptest.NewRequest(http.MethodPut, "/api/v1/devices/push-token", strings.NewReader(body)), mac).Code
				}
				if got := putToken("macos"); got != conf.PARAMS_ERROR {
					t.Errorf("macos 更新推送 token got %d", got)
				}
				putToken("ios") // 请求体谎报类型
				if got := pushTokenOf(t, o, macTestDevice); got != "" {
					t.Error("macos 设备行不应写入推送 token")
				}

				_, items, _ := listDevices(t, h, phone)
				if len(items) != 3 {
					t.Fatalf("应有两台手机和一台 Mac, got %d", len(items))
				}
				for field, want := range map[string]interface{}{
					"device_type": "macos", "device_name": "我的 Mac", "is_legacy": false, "is_current": false, "is_online": true, "authorized": true,
				} {
					if got := items[macTestDevice][field]; got != want {
						t.Errorf("%s got %v, want %v", field, got, want)
					}
				}

				if code := out(t, h, phone, mac); code != conf.SUCCESS {
					t.Fatalf("%s got %d", outName, code)
				}
				if _, err := ValidateTokenFully(mac); err == nil {
					t.Error("Mac 的 token 应失效")
				}
				code, items, _ := listDevices(t, h, phone)
				if code != conf.SUCCESS || len(items) != 2 || items[macTestDevice] != nil {
					t.Errorf("手机应不受影响且列表里没有 Mac, got %d %d 条", code, len(items))
				}
				if pushTokenOf(t, o, b2DeviceA) != "push-"+b2DeviceA {
					t.Error("手机的推送 token 不应变")
				}
			})
		}
	}
}

// TestWebSocketConnect_CallParam 带 call=0 的 Mac 与手机同时在线：来电只到手机，手机能正常接听。
func TestWebSocketConnect_CallParam(t *testing.T) {
	o, _ := setupB2Test(t)
	sessionExec(t, o, `UPDATE devices SET device_type = 'macos', push_token = '' WHERE install_id = ?`, b2DeviceB)
	_, dial := startWSServer(t)
	caller := dial(b2Token(t, utils.TokenParams{UserID: b2OtherUser, DeviceID: b2OtherDev}))
	phone, mac := dial(b2Formal(t, b2DeviceA)), dial(b2Formal(t, b2DeviceB)+"&call=0")
	for deadline := time.Now().Add(3 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		callees, _ := ws.GetHub().OnlineDeviceIDs(b2User)
		callers, _ := ws.GetHub().OnlineDeviceIDs(b2OtherUser)
		if len(callees) == 2 && len(callers) == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("连接没有全部登记")
		}
	}

	send := func(conn *gws.Conn, typ ws.MessageType, to int64) {
		t.Helper()
		if err := conn.WriteJSON(ws.WebSocketMessage{Type: typ, ToUserID: to, Metadata: map[string]interface{}{"call_id": "c1"}}); err != nil {
			t.Fatal(err)
		}
	}
	// nextCall 下一条通话信令，等不到返回空
	nextCall := func(conn *gws.Conn, wait time.Duration) ws.MessageType {
		_ = conn.SetReadDeadline(time.Now().Add(wait))
		for {
			var m ws.WebSocketMessage
			if err := conn.ReadJSON(&m); err != nil {
				return ""
			}
			if strings.HasPrefix(string(m.Type), "call_") {
				return m.Type
			}
		}
	}
	send(caller, ws.MessageTypeCallOffer, b2User)
	if got := nextCall(phone, 3*time.Second); got != ws.MessageTypeCallOffer {
		t.Fatalf("手机应收到来电, got %q", got)
	}
	send(mac, ws.MessageTypeCallReject, b2OtherUser)
	time.Sleep(100 * time.Millisecond)
	send(phone, ws.MessageTypeCallAnswer, b2OtherUser)
	if got := nextCall(caller, 3*time.Second); got != ws.MessageTypeCallAnswer {
		t.Fatalf("主叫应只收到手机的接听, got %q", got)
	}
	if got := nextCall(mac, 300*time.Millisecond); got != "" {
		t.Errorf("Mac 不应收到通话信令, got %q", got)
	}
}
