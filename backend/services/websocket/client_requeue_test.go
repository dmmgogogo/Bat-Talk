// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package websocket

import (
	"sync"
	"testing"
	"time"
)

// TestConcurrentSendCloseDrainNoRace 压测最关键的并发路径：多个 Send 与 Close、drainSend 三方并发。
// 用 `go test -race` 运行应干净通过——验证 RWMutex 互斥杜绝了 send-on-closed-channel panic，
// 且 drainSend 在 Close 后遍历不与并发 Send 冲突。
func TestConcurrentSendCloseDrainNoRace(t *testing.T) {
	h := NewHub(DefaultConfig(), nil, nil) // offlineQueue 为 nil，requeueReliable 会安全跳过 Push
	c := newTestClient(t, h, 1, "dev-1")

	var wg sync.WaitGroup
	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := 0; j < 200; j++ {
				c.Send(&WebSocketMessage{Type: MessageTypeText, MessageKey: "x"})
			}
		}()
	}
	wg.Add(1)
	go func() {
		defer wg.Done()
		c.Close()
	}()
	wg.Wait()

	// 模拟 WritePump 退出时的 drain：Close 后遍历剩余缓冲，不 panic、不阻塞即通过
	c.drainSend(c.requeueReliable)
}

// TestIsReliableForRequeue 1v1 与群消息、对话被删除通知属于"必须可靠送达"、断连时应回退离线队列的类型；
// typing/回执/心跳/上下线等瞬时消息不回退。
func TestIsReliableForRequeue(t *testing.T) {
	reliable := []MessageType{MessageTypeText, MessageTypeGroupMessage, MessageTypeConversationCleared}
	for _, mt := range reliable {
		if !isReliableForRequeue(mt) {
			t.Errorf("%s 应被判为可靠消息、需回退", mt)
		}
	}
	transient := []MessageType{
		MessageTypeTyping, MessageTypeAck, MessageTypePing, MessageTypePong,
		MessageTypeRead, MessageTypeDelivery, MessageTypeOnline, MessageTypeOffline,
		MessageTypeError,
	}
	for _, mt := range transient {
		if isReliableForRequeue(mt) {
			t.Errorf("%s 是瞬时消息、不应回退", mt)
		}
	}
}

// TestDrainSendVisitsAllBufferedMessages drainSend 必须遍历已关闭 send 通道里
// 全部缓冲消息（过滤由 requeue 回调负责），一条不漏——这是"断连瞬间不丢缓冲消息"的基础。
func TestDrainSendVisitsAllBufferedMessages(t *testing.T) {
	c := &Client{send: make(chan *WebSocketMessage, 10)}
	c.send <- &WebSocketMessage{Type: MessageTypeText, MessageKey: "m1"}
	c.send <- &WebSocketMessage{Type: MessageTypeTyping}
	c.send <- &WebSocketMessage{Type: MessageTypeGroupMessage, MessageKey: "g1"}
	close(c.send)

	var seen []*WebSocketMessage
	c.drainSend(func(m *WebSocketMessage) { seen = append(seen, m) })

	if len(seen) != 3 {
		t.Fatalf("drainSend 应遍历全部 3 条缓冲消息, got %d", len(seen))
	}
	if seen[0].MessageKey != "m1" || seen[2].MessageKey != "g1" {
		t.Fatalf("drainSend 应保持缓冲顺序, got %v", []string{seen[0].MessageKey, string(seen[1].Type), seen[2].MessageKey})
	}
}

// TestDrainSendEmptyClosedChannel 空的已关闭通道上 drainSend 应立即返回、不阻塞。
func TestDrainSendEmptyClosedChannel(t *testing.T) {
	c := &Client{send: make(chan *WebSocketMessage, 1)}
	close(c.send)
	done := make(chan struct{})
	go func() {
		c.drainSend(func(*WebSocketMessage) {})
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("drainSend 在空的已关闭通道上应立即返回")
	}
}
