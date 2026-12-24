// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package websocket

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	gws "github.com/gorilla/websocket"
)

// readUntil 从连接读消息，直到遇到 want 类型。
func readUntil(t *testing.T, conn *gws.Conn, want MessageType) WebSocketMessage {
	t.Helper()
	conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	for {
		var msg WebSocketMessage
		if err := conn.ReadJSON(&msg); err != nil {
			t.Fatalf("等待 %s 时读取失败: %v", want, err)
		}
		if msg.Type == want {
			return msg
		}
	}
}

// TestCallSASForwarded call_sas 从真实连接的 ReadPump 进来，原样转发给被叫；发送方由服务器填写。
func TestCallSASForwarded(t *testing.T) {
	const caller, callee = int64(1), int64(2)
	h := NewHub(DefaultConfig(), nil, nil)
	calleeClient := newTestClient(t, h, callee, "dev-1")
	h.addClient(calleeClient)

	upgrader := gws.Upgrader{CheckOrigin: func(*http.Request) bool { return true }}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			t.Errorf("升级 WebSocket 失败: %v", err)
			return
		}
		client := NewClient(h, conn, caller, "dev-1")
		go client.WritePump()
		client.ReadPump()
	}))
	t.Cleanup(srv.Close)
	// ReadPump 退出时要向 Unregister 发送，这里没有跑 Hub.Run，由测试代收
	t.Cleanup(func() {
		select {
		case <-h.Unregister:
		case <-time.After(5 * time.Second):
			t.Error("ReadPump 没有退出")
		}
	})
	peer, _, err := gws.DefaultDialer.Dial("ws"+strings.TrimPrefix(srv.URL, "http"), nil)
	if err != nil {
		t.Fatalf("拨号失败: %v", err)
	}
	t.Cleanup(func() { peer.Close() })

	if err := peer.WriteJSON(WebSocketMessage{
		Type:       MessageTypeCallSAS,
		ToUserID:   callee,
		FromUserID: 99, // 冒充别人，应被服务器覆盖
		Ciphertext: "b3BhcXVl",
		Metadata:   map[string]interface{}{"call_id": "abc"},
	}); err != nil {
		t.Fatalf("发送失败: %v", err)
	}
	// 同一连接按顺序处理：收到 pong 说明 call_sas 已经处理完
	if err := peer.WriteJSON(WebSocketMessage{Type: MessageTypePing}); err != nil {
		t.Fatalf("发送 ping 失败: %v", err)
	}
	readUntil(t, peer, MessageTypePong)

	select {
	case got := <-calleeClient.send:
		if got.Type != "call_sas" || got.FromUserID != caller || got.Ciphertext != "b3BhcXVl" || got.Metadata["call_id"] != "abc" {
			t.Fatalf("转发内容不对: %+v", got)
		}
	default:
		t.Fatal("被叫没有收到 call_sas")
	}
}

// TestCallSASOfflineDropped 被叫离线时 call_sas 直接丢弃：不暂存，也不给主叫回执。
func TestCallSASOfflineDropped(t *testing.T) {
	const caller, callee = int64(1), int64(2)
	h := NewHub(DefaultConfig(), nil, nil)
	callerClient := newTestClient(t, h, caller, "dev-1")
	h.addClient(callerClient)

	h.handleCallSignal(callerClient, &WebSocketMessage{Type: MessageTypeCallSAS, ToUserID: callee, FromUserID: caller})

	if ringing, answered := callCounts(h); ringing+answered != 0 {
		t.Fatalf("call_sas 不应建通话记录, 实际 %d 个", ringing+answered)
	}
	if got := drainTypes(callerClient); len(got) != 0 {
		t.Fatalf("主叫不应收到回执, 实际收到 %v", got)
	}
}
