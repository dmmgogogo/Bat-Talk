// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package push

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/sideshow/apns2"
)

const (
	testPushToken = "0123456789abcdef0123456789abcdef"
	testCallID    = "c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0"
)

type sentPush struct {
	path   string
	header http.Header
	body   string
}

// newAPNsTest 返回发到本机桩服务器的 APNs 服务，sent 是最近一次请求
func newAPNsTest(t *testing.T) (*APNsService, *sentPush) {
	t.Helper()
	sent := &sentPush{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		*sent = sentPush{r.URL.Path, r.Header, string(b)}
	}))
	t.Cleanup(srv.Close)
	return &APNsService{enabled: true, bundleID: "com.test.app", client: &apns2.Client{Host: srv.URL, HTTPClient: srv.Client()}}, sent
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

// newFCMTest 返回不联网的 FCM 服务，每次请求都得到 status 和 reply
func newFCMTest(status int, reply string) (*FCMService, *sentPush) {
	sent := &sentPush{}
	return &FCMService{
		enabled: true, projectID: "p", cachedToken: "access", tokenExpires: time.Now().Add(time.Hour),
		httpClient: &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			b, _ := io.ReadAll(r.Body)
			*sent = sentPush{r.URL.Path, r.Header, string(b)}
			return &http.Response{StatusCode: status, Header: http.Header{}, Body: io.NopCloser(strings.NewReader(reply))}, nil
		})},
	}, sent
}

func checkAPNs(t *testing.T, sent *sentPush, body, topic, pushType, collapseID string, ttl time.Duration) {
	t.Helper()
	if sent.body != body {
		t.Errorf("请求体\n得到 %s\n应为 %s", sent.body, body)
	}
	if sent.path != "/3/device/"+testPushToken {
		t.Errorf("路径 %s", sent.path)
	}
	for k, want := range map[string]string{
		"apns-topic": topic, "apns-push-type": pushType, "apns-priority": "10", "apns-collapse-id": collapseID,
	} {
		if got := sent.header.Get(k); got != want {
			t.Errorf("%s: 得到 %q，应为 %q", k, got, want)
		}
	}
	exp, _ := strconv.ParseInt(sent.header.Get("apns-expiration"), 10, 64)
	if left := time.Until(time.Unix(exp, 0)); left > ttl || left < ttl-5*time.Second {
		t.Errorf("过期时间还剩 %v，应约为 %v", left, ttl)
	}
}

// 旧版客户端收到的推送固定在这里，不能变
func TestSendNotification_LegacyPayload(t *testing.T) {
	data := map[string]interface{}{"type": "call", "from_user_id": int64(7)}

	apns, sent := newAPNsTest(t)
	if err := apns.SendNotification(testPushToken, "来电", "甲 邀请你通话", data); err != nil {
		t.Fatal(err)
	}
	checkAPNs(t, sent, `{"aps":{"alert":{"body":"甲 邀请你通话","title":"来电"},"badge":1,"mutable-content":1,"sound":"default"},"from_user_id":7,"type":"call"}`,
		"com.test.app", "alert", "", 24*time.Hour)

	fcm, sent := newFCMTest(200, "{}")
	if err := fcm.SendNotification(testPushToken, "来电", "甲 邀请你通话", data); err != nil {
		t.Fatal(err)
	}
	want := `{"message":{"token":"` + testPushToken + `","notification":{"body":"甲 邀请你通话","title":"来电"},"data":{"from_user_id":"7","type":"call"},"android":{"priority":"HIGH"}}}`
	if sent.body != want || sent.path != "/v1/projects/p/messages:send" || sent.header.Get("Authorization") != "Bearer access" {
		t.Errorf("得到 %s %s", sent.path, sent.body)
	}
}

func TestSendVoIP(t *testing.T) {
	s, sent := newAPNsTest(t)
	if err := s.SendVoIP(testPushToken, CallPush{CallID: testCallID, CallerID: 7, CalleeID: 2, TTL: 45}); err != nil {
		t.Fatal(err)
	}
	// 没有名字、没有 alert，也没有通话类型
	checkAPNs(t, sent, `{"aps":{},"call_id":"`+testCallID+`","from":7,"t":"call","to":"2","ttl":45,"v":1}`,
		"com.test.app.voip", "voip", "", 45*time.Second)
}

func TestSendCallFallback(t *testing.T) {
	s, sent := newAPNsTest(t)
	call := CallPush{CallID: testCallID, CallerID: 7, CalleeID: 2, TTL: 45}
	if err := s.SendCallFallback(testPushToken, "来电", "有人邀请你通话", call); err != nil {
		t.Fatal(err)
	}
	checkAPNs(t, sent, `{"aps":{"alert":{"body":"有人邀请你通话","title":"来电"},"badge":1,"interruption-level":"time-sensitive","mutable-content":1,"sound":"call_ring.caf"},"call_id":"`+testCallID+`","from_user_id":7,"to":"2","type":"call"}`,
		"com.test.app", "alert", testCallID, 45*time.Second)

	// 结束时用同一个折叠号替换，没有声音；响铃已经到期也要能发
	call.TTL = 0
	if err := s.SendCallFallbackEnded(testPushToken, "未接来电", "有人邀请你通话", call); err != nil {
		t.Fatal(err)
	}
	checkAPNs(t, sent, `{"aps":{"alert":{"body":"有人邀请你通话","title":"未接来电"},"badge":1,"mutable-content":1},"call_id":"`+testCallID+`","from_user_id":7,"to":"2","type":"call"}`,
		"com.test.app", "alert", testCallID, 24*time.Hour)
}

func TestSendData(t *testing.T) {
	s, sent := newFCMTest(200, "{}")
	if err := s.SendData(testPushToken, map[string]string{"type": "call_end", "call_id": testCallID}, 30*time.Second); err != nil {
		t.Fatal(err)
	}
	want := `{"message":{"token":"` + testPushToken + `","data":{"call_id":"` + testCallID + `","type":"call_end"},"android":{"priority":"HIGH","ttl":"30s"}}}`
	if sent.body != want {
		t.Errorf("得到 %s\n应为 %s", sent.body, want)
	}
}

// 到期、超限、没有 token、没启用的都不能发出去
func TestCallPushRejected(t *testing.T) {
	apns, apnsSent := newAPNsTest(t)
	fcm, fcmSent := newFCMTest(200, "{}")
	call := func(ttl int) CallPush { return CallPush{CallID: testCallID, CallerID: 7, TTL: ttl} }
	for name, err := range map[string]error{
		"VoIP 到期":       apns.SendVoIP(testPushToken, call(0)),
		"VoIP 超限":       apns.SendVoIP(testPushToken, call(MaxCallPushTTL+1)),
		"VoIP 没有 token": apns.SendVoIP("", call(45)),
		"VoIP 没启用":      (&APNsService{}).SendVoIP(testPushToken, call(45)),
		"备选到期":          apns.SendCallFallback(testPushToken, "t", "b", call(0)),
		"备选没启用":         (&APNsService{}).SendCallFallback(testPushToken, "t", "b", call(45)),
		"结束没启用":         (&APNsService{}).SendCallFallbackEnded(testPushToken, "t", "b", call(45)),
		"FCM 到期":        fcm.SendData(testPushToken, nil, 0),
		"FCM 没有 token":  fcm.SendData(" ", nil, time.Minute),
		"FCM 没启用":       (&FCMService{}).SendData(testPushToken, nil, time.Minute),
	} {
		if err == nil {
			t.Errorf("%s: 应报错", name)
		}
	}
	if apnsSent.path != "" || fcmSent.path != "" {
		t.Error("不合规的推送发出去了")
	}
}

// 发送失败的错误会进日志，不能带完整的推送 token
func TestSendError_HidesToken(t *testing.T) {
	apns, _ := newAPNsTest(t)
	apns.client.Host = "http://127.0.0.1:1"
	fcm, _ := newFCMTest(400, `{"error":{"message":"bad `+testPushToken+`"}}`)
	for name, err := range map[string]error{
		"VoIP": apns.SendVoIP(testPushToken, CallPush{CallID: testCallID, TTL: 45}),
		"FCM":  fcm.SendData(testPushToken, nil, time.Minute),
	} {
		if err == nil || !strings.Contains(err.Error(), "<token>") || strings.Contains(err.Error(), testPushToken) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

// 依赖库默认等 60 秒，会拖住排在后面的「结束」推送
func TestNewAPNsService_Timeout(t *testing.T) {
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(k)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "k.p8")
	if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), 0o600); err != nil {
		t.Fatal(err)
	}
	s, err := NewAPNsService(&PushConfig{APNsEnabled: true, APNsKeyID: "k", APNsTeamID: "t", APNsKeyPath: path, APNsBundleID: "b"})
	if err != nil {
		t.Fatal(err)
	}
	if d := s.client.HTTPClient.Timeout; d <= 0 || d > 10*time.Second {
		t.Errorf("超时 %v", d)
	}
}
