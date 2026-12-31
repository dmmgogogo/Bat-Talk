// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package websocket

import "testing"

// TestSendOverflowClosesConnection 发送队列满了要断开：只丢一条而连接还在的话，客户端不知道漏了消息。
func TestSendOverflowClosesConnection(t *testing.T) {
	h := NewHub(DefaultConfig(), nil, nil)
	c := newTestClient(t, h, 1, "phone") // 没有写协程，发出去的都积压着
	for i := 0; i < h.config.MessageQueueSize; i++ {
		if !c.Send(&WebSocketMessage{Type: MessageTypeText}) {
			t.Fatalf("第 %d 条就发不进去了", i)
		}
	}
	if c.Send(&WebSocketMessage{Type: MessageTypeText}) {
		t.Fatal("队列满了应返回 false")
	}
	waitFor(t, "断开", c.IsClosed)
}
