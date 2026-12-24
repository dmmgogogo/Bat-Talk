// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package websocket

import "testing"

// stubIsBlocked 替换 isBlocked 测试缝，测试结束自动还原
func stubIsBlocked(t *testing.T, fn func(userID, friendID int64) bool) {
	t.Helper()
	original := isBlocked
	isBlocked = fn
	t.Cleanup(func() { isBlocked = original })
}

// drainTypes 非阻塞取出某个连接 send 通道里已缓冲消息的类型
func drainTypes(c *Client) []MessageType {
	var types []MessageType
	for {
		select {
		case m := <-c.send:
			types = append(types, m.Type)
		default:
			return types
		}
	}
}

// TestCallOfferBlockedByRecipient 接收方已屏蔽发起方：来电不转发给接收方，发起方收到忙线。
func TestCallOfferBlockedByRecipient(t *testing.T) {
	const caller, callee = int64(1), int64(2)
	// 约定与消息通道一致：isBlocked(接收方, 发送方)
	stubIsBlocked(t, func(userID, friendID int64) bool { return userID == callee && friendID == caller })

	h := NewHub(DefaultConfig(), nil, nil)
	callerClient := newTestClient(t, h, caller, "dev-1")
	calleeClient := newTestClient(t, h, callee, "dev-1")
	h.addClient(callerClient)
	h.addClient(calleeClient)

	h.handleCallSignal(callerClient, &WebSocketMessage{Type: MessageTypeCallOffer, ToUserID: callee, FromUserID: caller})

	if got := drainTypes(calleeClient); len(got) != 0 {
		t.Fatalf("被屏蔽方的来电不应转发给接收方, 实际收到 %v", got)
	}
	got := drainTypes(callerClient)
	if len(got) != 1 || got[0] != MessageTypeCallBusy {
		t.Fatalf("发起方应收到一条 call_busy, 实际收到 %v", got)
	}

	// 反方向不受影响：屏蔽方照常能打给被屏蔽方
	h.handleCallSignal(calleeClient, &WebSocketMessage{Type: MessageTypeCallOffer, ToUserID: caller, FromUserID: callee})
	if got := drainTypes(callerClient); len(got) != 1 || got[0] != MessageTypeCallOffer {
		t.Fatalf("屏蔽方发起的来电应照常转发, 实际收到 %v", got)
	}

	// 只拦 call_offer：被屏蔽方回给屏蔽方的 answer 属于一通已建立的通话，必须照常转发
	h.handleCallSignal(callerClient, &WebSocketMessage{Type: MessageTypeCallAnswer, ToUserID: callee, FromUserID: caller})
	if got := drainTypes(calleeClient); len(got) != 1 || got[0] != MessageTypeCallAnswer {
		t.Fatalf("call_answer 不应被屏蔽检查拦掉, 实际收到 %v", got)
	}
}

// TestCallOfferBlockedRecipientOffline 接收方离线且已屏蔽发起方：不暂存来电，发起方收到忙线而不是振铃。
func TestCallOfferBlockedRecipientOffline(t *testing.T) {
	const caller, callee = int64(1), int64(2)
	stubIsBlocked(t, func(userID, friendID int64) bool { return userID == callee && friendID == caller })

	h := NewHub(DefaultConfig(), nil, nil)
	callerClient := newTestClient(t, h, caller, "dev-1")
	h.addClient(callerClient)

	h.handleCallSignal(callerClient, &WebSocketMessage{Type: MessageTypeCallOffer, ToUserID: callee, FromUserID: caller})

	if ringing, _ := callCounts(h); ringing != 0 {
		t.Fatalf("被屏蔽方的来电不应建响铃记录, 实际 %d 个", ringing)
	}
	got := drainTypes(callerClient)
	if len(got) != 1 || got[0] != MessageTypeCallBusy {
		t.Fatalf("发起方应收到一条 call_busy, 实际收到 %v", got)
	}
}

// TestCallOfferForwardedWhenNotBlocked 对照：没有屏蔽时来电照常转发，发起方不会收到忙线。
func TestCallOfferForwardedWhenNotBlocked(t *testing.T) {
	const caller, callee = int64(1), int64(2)
	stubIsBlocked(t, func(userID, friendID int64) bool { return false })

	h := NewHub(DefaultConfig(), nil, nil)
	callerClient := newTestClient(t, h, caller, "dev-1")
	calleeClient := newTestClient(t, h, callee, "dev-1")
	h.addClient(callerClient)
	h.addClient(calleeClient)

	h.handleCallSignal(callerClient, &WebSocketMessage{Type: MessageTypeCallOffer, ToUserID: callee, FromUserID: caller})

	if got := drainTypes(calleeClient); len(got) != 1 || got[0] != MessageTypeCallOffer {
		t.Fatalf("没有屏蔽时来电应转发给接收方, 实际收到 %v", got)
	}
	if got := drainTypes(callerClient); len(got) != 0 {
		t.Fatalf("没有屏蔽时发起方不应收到任何回执, 实际收到 %v", got)
	}
}

// TestPendingCallOnlyCancelledByItsCaller 暂存来电按被叫存：别人给同一个离线被叫发 call_hangup 不能把它取消掉。
func TestPendingCallOnlyCancelledByItsCaller(t *testing.T) {
	const other, callee, caller = int64(1), int64(2), int64(3)
	stubIsBlocked(t, func(userID, friendID int64) bool { return false })

	h := NewHub(DefaultConfig(), nil, nil)
	callerClient := newTestClient(t, h, caller, "dev-1")
	otherClient := newTestClient(t, h, other, "dev-1")
	h.addClient(callerClient)
	h.addClient(otherClient)

	pendingCaller := func() int64 {
		h.calls.mu.Lock()
		defer h.calls.mu.Unlock()
		if s, ok := h.calls.ringing[callee]; ok {
			return s.callerID
		}
		return 0
	}

	// 被叫离线：来电被暂存
	h.handleCallSignal(callerClient, &WebSocketMessage{Type: MessageTypeCallOffer, ToUserID: callee, FromUserID: caller})
	if got := pendingCaller(); got != caller {
		t.Fatalf("来电应被暂存且发起方为 %d, got %d", caller, got)
	}

	// 无关的人发 call_hangup：暂存来电必须还在
	h.handleCallSignal(otherClient, &WebSocketMessage{Type: MessageTypeCallHangup, ToUserID: callee, FromUserID: other})
	if got := pendingCaller(); got != caller {
		t.Fatalf("别人的 call_hangup 不应取消暂存来电, 现在的发起方=%d", got)
	}

	// 发起方自己挂断：取消（同时停掉超时定时器）
	h.handleCallSignal(callerClient, &WebSocketMessage{Type: MessageTypeCallHangup, ToUserID: callee, FromUserID: caller})
	if got := pendingCaller(); got != 0 {
		t.Fatalf("发起方挂断后暂存来电应被取消, 现在的发起方=%d", got)
	}
}
