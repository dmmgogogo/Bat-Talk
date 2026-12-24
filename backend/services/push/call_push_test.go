// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package push

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sideshow/apns2"

	"secure-chat/models/auth"
	"secure-chat/utils"
)

// callPushEnv 被叫有若干台设备，APNs 和 FCM 都发到桩上。got 的键是推送 token
type callPushEnv struct {
	m       *Manager
	reply   func(token string) (status int, body string) // APNs 对某个 token 的答复，nil 表示都成功
	cleared []string                                     // 被清掉的 voip_token
	mu      sync.Mutex
	got     map[string]string
}

func (e *callPushEnv) record(token, summary string) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.got[token] != "" {
		summary = e.got[token] + " + " + summary
	}
	e.got[token] = summary
}

func newCallPushEnv(t *testing.T, preview bool, devices ...*auth.Device) *callPushEnv {
	t.Helper()
	e := &callPushEnv{got: map[string]string{}}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		h := r.Header
		token := strings.TrimPrefix(r.URL.Path, "/3/device/")
		if e.reply != nil {
			if status, body := e.reply(token); status != 200 {
				w.WriteHeader(status)
				_, _ = io.WriteString(w, body)
				return
			}
		}
		e.record(token, h.Get("apns-push-type")+" "+h.Get("apns-topic")+" "+h.Get("apns-collapse-id")+" "+string(b))
	}))
	t.Cleanup(srv.Close)
	fcm := &FCMService{enabled: true, projectID: "p", cachedToken: "a", tokenExpires: time.Now().Add(time.Hour)}
	fcm.httpClient = &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		b, _ := io.ReadAll(r.Body)
		var msg fcmV1Message
		_ = json.Unmarshal(b, &msg)
		e.record(msg.Message.Token, "fcm "+string(b))
		return &http.Response{StatusCode: 200, Header: http.Header{}, Body: io.NopCloser(strings.NewReader("{}"))}, nil
	})}
	e.m = &Manager{
		enabled:     true,
		apnsService: &APNsService{enabled: true, bundleID: "app", client: &apns2.Client{Host: srv.URL, HTTPClient: srv.Client()}},
		fcmService:  fcm, callVoIPEnabled: true, callDataEnabled: true, callFriendsOnly: true,
	}
	origDevices, origPreview, origClear := callDevices, callPreviewEnabled, clearVoIPToken
	clearVoIPToken = func(_ int64, token string) error {
		e.mu.Lock()
		defer e.mu.Unlock()
		e.cleared = append(e.cleared, token)
		return nil
	}
	callDevices = func(int64) ([]*auth.Device, error) { return devices, nil }
	callPreviewEnabled = func(int64) bool { return preview }
	t.Cleanup(func() { callDevices, callPreviewEnabled, clearVoIPToken = origDevices, origPreview, origClear })
	return e
}

func callDevice(id, typ, pushToken, voip string, callPush int) *auth.Device {
	return &auth.Device{DeviceID: id, InstallID: &id, DeviceType: typ, PushToken: pushToken, VoIPToken: voip, CallPush: callPush}
}

// allCallDevices 4.3 的表每一行一台，外加只有 VoIP token 的、走极光的安卓和没有 token 的
func allCallDevices() []*auth.Device {
	jpush := callDevice("jp", "android", "jpush", "", 1)
	jpush.PushProvider = PushProviderJPush
	legacy := callDevice("", "ios", "oldios", "", 0)
	legacy.DeviceID, legacy.InstallID = utils.DefaultDeviceID, nil
	return []*auth.Device{
		callDevice("i1", "ios", "ios1", "voip1", 1),
		callDevice("i2", "ios", "", "voip2", 1),
		callDevice("i3", "ios", "ios3", "", 1),
		callDevice("a1", "android", "and1", "", 1),
		callDevice("a2", "android", "oldand", "", 0),
		callDevice("a3", "android", "", "", 1),
		callDevice("m1", "macos", "", "", 0),
		legacy, jpush,
	}
}

func testCall() IncomingCall {
	return IncomingCall{CalleeID: 2, CallerID: 7, CallerName: "甲", CallID: testCallID, IsFriend: true,
		RingUntil: time.Now().Add(45*time.Second + 500*time.Millisecond)}
}

func (e *callPushEnv) expect(t *testing.T, want map[string]string) {
	t.Helper()
	e.mu.Lock()
	defer e.mu.Unlock()
	for token, w := range want {
		if e.got[token] != w {
			t.Errorf("%s\n得到 %s\n应为 %s", token, e.got[token], w)
		}
	}
	for token, g := range e.got {
		if _, ok := want[token]; !ok {
			t.Errorf("不该发给 %s: %s", token, g)
		}
	}
	e.got = map[string]string{}
}

func plainAPNs(body string) string {
	return `alert app  {"aps":{"alert":{"body":"` + body + `","title":"来电"},"badge":1,"mutable-content":1,"sound":"default"},"from_user_id":7,"type":"call"}`
}

func plainFCM(token, body string) string {
	return `fcm {"message":{"token":"` + token + `","notification":{"body":"` + body + `","title":"来电"},"data":{"from_user_id":"7","type":"call"},"android":{"priority":"HIGH"}}}`
}

func fallbackAPNs(body string) string {
	return `alert app ` + testCallID + ` {"aps":{"alert":{"body":"` + body + `","title":"来电"},"badge":1,"interruption-level":"time-sensitive","mutable-content":1,"sound":"call_ring.caf"},"call_id":"` + testCallID + `","from_user_id":7,"to":"2","type":"call"}`
}

const (
	voipAPNs = `voip app.voip  {"aps":{},"call_id":"` + testCallID + `","from":7,"t":"call","to":"2","ttl":45,"v":1}`
	dataFCM  = `fcm {"message":{"token":"and1","data":{"call_id":"` + testCallID + `","from_user_id":"7","to":"2","ttl":"45","type":"call","v":"1"},"android":{"priority":"HIGH","ttl":"45s"}}}`
)

func TestSendCallPush_ByDevice(t *testing.T) {
	named, anonymous := "甲 邀请你通话", "有人邀请你通话"
	plain := func(body string) map[string]string {
		return map[string]string{"ios1": plainAPNs(body), "ios3": plainAPNs(body), "oldios": plainAPNs(body),
			"and1": plainFCM("and1", body), "oldand": plainFCM("oldand", body)}
	}
	with := func(base map[string]string, kv ...string) map[string]string {
		for i := 0; i < len(kv); i += 2 {
			if kv[i+1] == "" {
				delete(base, kv[i])
			} else {
				base[kv[i]] = kv[i+1]
			}
		}
		return base
	}
	for _, tc := range []struct {
		name    string
		preview bool
		change  func(m *Manager, c *IncomingCall)
		want    map[string]string
	}{
		{"好友", true, nil, with(plain(named), "ios1", "", "voip1", voipAPNs, "voip2", voipAPNs, "ios3", fallbackAPNs(named), "and1", dataFCM)},
		{"好友，被叫关了预览", false, nil, with(plain(named), "ios1", "", "voip1", voipAPNs, "voip2", voipAPNs, "ios3", fallbackAPNs(anonymous), "and1", dataFCM)},
		{"关 VoIP", true, func(m *Manager, _ *IncomingCall) { m.callVoIPEnabled = false },
			with(plain(named), "ios1", fallbackAPNs(named), "ios3", fallbackAPNs(named), "and1", dataFCM)},
		{"关数据", true, func(m *Manager, _ *IncomingCall) { m.callDataEnabled = false },
			with(plain(named), "ios1", "", "voip1", voipAPNs, "voip2", voipAPNs)},
		{"两个都关，等于旧版", false, func(m *Manager, _ *IncomingCall) { m.callVoIPEnabled, m.callDataEnabled = false, false }, plain(named)},
		{"非好友", true, func(_ *Manager, c *IncomingCall) { c.IsFriend = false }, plain(named)},
		{"非好友，被叫关了预览", false, func(_ *Manager, c *IncomingCall) { c.IsFriend = false }, plain(anonymous)},
		{"放开非好友", true, func(m *Manager, c *IncomingCall) { c.IsFriend, m.callFriendsOnly = false, false },
			with(plain(named), "ios1", "", "voip1", voipAPNs, "voip2", voipAPNs, "ios3", fallbackAPNs(named), "and1", dataFCM)},
		{"没有 call_id", true, func(_ *Manager, c *IncomingCall) { c.CallID = "" }, plain(named)},
		{"call_id 不合规", true, func(_ *Manager, c *IncomingCall) { c.CallID = testCallID + "\n" }, plain(named)},
		{"已经到期，只剩旧版推送", true, func(_ *Manager, c *IncomingCall) { c.RingUntil = time.Now() },
			with(plain(named), "ios1", "", "ios3", "", "and1", "")},
		{"推送总开关关掉", true, func(m *Manager, _ *IncomingCall) { m.enabled = false }, nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e, call := newCallPushEnv(t, tc.preview, allCallDevices()...), testCall()
			if tc.change != nil {
				tc.change(e.m, &call)
			}
			if _, err := e.m.SendCallPush(call); err != nil {
				t.Fatal(err)
			}
			e.expect(t, tc.want)
		})
	}
}

func TestSendCallEnded(t *testing.T) {
	data := func(reason string) string {
		return `fcm {"message":{"token":"and1","data":{"call_id":"` + testCallID + `","reason":"` + reason + `","to":"2","type":"call_end"},"android":{"priority":"HIGH","ttl":"30s"}}}`
	}
	fallback := func(title, body string) string {
		return `alert app ` + testCallID + ` {"aps":{"alert":{"body":"` + body + `","title":"` + title + `"},"badge":1,"mutable-content":1},"call_id":"` + testCallID + `","from_user_id":7,"to":"2","type":"call"}`
	}
	for _, tc := range []struct {
		reason, except string
		preview        bool
		want           map[string]string
	}{
		{CallEndAnswered, "", true, map[string]string{"and1": data("answered"), "ios3": fallback("来电", "已在其他设备接听")}},
		{CallEndAnswered, "a1", true, map[string]string{"ios3": fallback("来电", "已在其他设备接听")}},
		{CallEndAnswered, "i3", true, map[string]string{"and1": data("answered")}},
		{CallEndRejected, "a1", true, map[string]string{"ios3": fallback("来电", "已在其他设备拒接")}},
		{CallEndRejected, "", true, map[string]string{"and1": data("rejected"), "ios3": fallback("来电", "已在其他设备拒接")}},
		{CallEndTimeout, "", true, map[string]string{"and1": data("timeout"), "ios3": fallback("未接来电", "甲 邀请你通话")}},
		{CallEndCancelled, "", false, map[string]string{"and1": data("cancelled"), "ios3": fallback("未接来电", "有人邀请你通话")}},
	} {
		t.Run(tc.reason+tc.except, func(t *testing.T) {
			e, call := newCallPushEnv(t, tc.preview, allCallDevices()...), testCall()
			targets, err := e.m.SendCallPush(call)
			if err != nil {
				t.Fatal(err)
			}
			e.mu.Lock()
			e.got = map[string]string{}
			e.mu.Unlock()
			// 响铃期间改了密码，设备行上的 token 都清了：手机还在响，照样要通知到
			callDevices = func(int64) ([]*auth.Device, error) { t.Error("不应再查设备行"); return nil, nil }
			call.RingUntil = time.Now().Add(-time.Second) // 到期后也要能发
			e.m.SendCallEnded(call, targets, tc.except, tc.reason)
			e.expect(t, tc.want)
		})
	}

	// 当初没有让手机响铃的，结束时也不发
	e, stranger := newCallPushEnv(t, true, allCallDevices()...), testCall()
	stranger.IsFriend = false
	targets, err := e.m.SendCallPush(stranger)
	if err != nil || len(targets) != 0 {
		t.Fatalf("got %v %v", targets, err)
	}
}

// 服务没启用、查库失败只能报错或记日志，不能崩；一台慢不耽误其他台
func TestSendCallPush_Failures(t *testing.T) {
	e := newCallPushEnv(t, true, allCallDevices()...)
	e.m.apnsService, e.m.fcmService = nil, nil
	if _, err := e.m.SendCallPush(testCall()); err != nil {
		t.Fatal(err)
	}
	callDevices = func(int64) ([]*auth.Device, error) { return nil, errors.New("模拟抖动") }
	if _, err := e.m.SendCallPush(testCall()); err == nil {
		t.Error("查库失败应报错")
	}

	var devices []*auth.Device
	for i := range 5 {
		devices = append(devices, callDevice(strconv.Itoa(i), "android", "t"+strconv.Itoa(i), "", 1))
	}
	e = newCallPushEnv(t, true, devices...)
	e.m.fcmService.httpClient.Transport = roundTripFunc(func(*http.Request) (*http.Response, error) {
		time.Sleep(200 * time.Millisecond)
		return nil, errors.New("超时")
	})
	start := time.Now()
	_, _ = e.m.SendCallPush(testCall())
	if d := time.Since(start); d > 600*time.Millisecond {
		t.Errorf("各台应同时发，用了 %v", d)
	}
}

// VoIP 发不成时有普通 token 的改发通知；苹果明确说 token 无效的才清掉
func TestSendCallPush_VoIPFailure(t *testing.T) {
	const gone, bad, busy = `{"reason":"Unregistered"}`, `{"reason":"BadDeviceToken"}`, `{"reason":"TooManyRequests"}`
	for _, tc := range []struct {
		name    string
		status  int
		body    string
		change  func(m *Manager, d *auth.Device)
		want    map[string]string
		cleared bool
		targets int
	}{
		{"410", 410, gone, nil, map[string]string{"ios1": fallbackAPNs("甲 邀请你通话")}, true, 1},
		{"BadDeviceToken", 400, bad, nil, map[string]string{"ios1": fallbackAPNs("甲 邀请你通话")}, true, 1},
		{"暂时失败不清", 429, busy, nil, map[string]string{"ios1": fallbackAPNs("甲 邀请你通话")}, false, 1},
		{"没有普通 token", 410, gone, func(_ *Manager, d *auth.Device) { d.PushToken = "" }, nil, true, 0},
		{"数据开关关掉，改发普通通知", 429, busy, func(m *Manager, _ *auth.Device) { m.callDataEnabled = false },
			map[string]string{"ios1": plainAPNs("甲 邀请你通话")}, false, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			d := callDevice("i1", "ios", "ios1", "voip1", 1)
			e := newCallPushEnv(t, true, d)
			e.reply = func(token string) (int, string) {
				if token == "voip1" {
					return tc.status, tc.body
				}
				return 200, ""
			}
			if tc.change != nil {
				tc.change(e.m, d)
			}
			targets, err := e.m.SendCallPush(testCall())
			if err != nil || len(targets) != tc.targets {
				t.Errorf("结束时要通知 %d 台, err=%v, want %d", len(targets), err, tc.targets)
			}
			e.expect(t, tc.want)
			if got := len(e.cleared) == 1 && e.cleared[0] == "voip1"; got != tc.cleared {
				t.Errorf("清掉的 token %v", e.cleared)
			}
		})
	}
	// 已经到期的不改发
	e, call := newCallPushEnv(t, true, callDevice("i1", "ios", "ios1", "voip1", 0)), testCall()
	call.RingUntil = time.Now()
	if _, err := e.m.SendCallPush(call); err != nil {
		t.Fatal(err)
	}
	e.expect(t, nil)
}

func TestWillPushVoIP(t *testing.T) {
	d := callDevice("i1", "ios", "", "voip1", 1)
	for name, tc := range map[string]struct {
		change func(m *Manager, c *IncomingCall)
		want   bool
	}{
		"好友":      {func(*Manager, *IncomingCall) {}, true},
		"非好友":     {func(_ *Manager, c *IncomingCall) { c.IsFriend = false }, false},
		"开关关掉":    {func(m *Manager, _ *IncomingCall) { m.callVoIPEnabled = false }, false},
		"推送没启用":   {func(m *Manager, _ *IncomingCall) { m.enabled = false }, false},
		"旧格式的通话号": {func(_ *Manager, c *IncomingCall) { c.CallID = "1-2" }, false},
	} {
		e, call := newCallPushEnv(t, true), testCall()
		tc.change(e.m, &call)
		if got := e.m.WillPushVoIP(d, call); got != tc.want {
			t.Errorf("%s: got %v", name, got)
		}
	}
}
