// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package websocket

import (
	"errors"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/beego/beego/v2/client/orm"
	_ "github.com/go-sql-driver/mysql"

	"secure-chat/services/push"
	"secure-chat/services/ratelimit"
	"secure-chat/utils"
)

// 多设备来电（规格第 7 节）。约定：用户 1 是主叫，用户 2 是被叫，用户 3 是另一个主叫。

const (
	callerID = int64(1)
	calleeID = int64(2)
	thirdID  = int64(3)
)

func callCounts(h *Hub) (ringing, answered int) {
	h.calls.mu.Lock()
	defer h.calls.mu.Unlock()
	for _, calls := range h.calls.answered {
		answered += len(calls)
	}
	return len(h.calls.ringing), answered
}

type callEnv struct {
	*testing.T
	h      *Hub
	phones []string // 被叫能收到推送的手机

	pushMu sync.Mutex
	pushed []push.IncomingCall
	log    []string // 来电和结束推送按发出的顺序：「call c1」「end c1 原因 接听的那台」
}

// pushLog 等排队的推送都发完，返回并清空记录
func (e *callEnv) pushLog() []string {
	e.Helper()
	e.pushCount()
	e.pushMu.Lock()
	defer e.pushMu.Unlock()
	log := e.log
	e.log = nil
	return log
}

// pushCount 等排队的推送都发完，返回一共发了几次来电推送
func (e *callEnv) pushCount() int {
	e.Helper()
	waitFor(e.T, "推送发完", func() bool {
		e.h.calls.mu.Lock()
		defer e.h.calls.mu.Unlock()
		return len(e.h.calls.pushTail) == 0
	})
	e.pushMu.Lock()
	defer e.pushMu.Unlock()
	return len(e.pushed)
}

// newCallEnv 替换全局的测试缝。同一个用例里要再建一个时，先对前一个调 pushCount，等它的后台推送结束
func newCallEnv(t *testing.T) *callEnv {
	t.Helper()
	e := &callEnv{T: t, h: NewHub(DefaultConfig(), nil, nil)}
	// 有的用例会连续呼叫几百次；限流单独测
	e.h.calls.offersPerCallee = ratelimit.New(1<<20, time.Minute)
	e.h.calls.offersPerCaller = ratelimit.New(1<<20, time.Minute)
	stubIsBlocked(t, func(int64, int64) bool { return false })
	origPhones, origPush, origCaller, origEnabled := phoneDeviceIDs, sendCallPush, describeCaller, callPushEnabled
	callPushEnabled = func(*Hub) bool { return true }
	phoneDeviceIDs = func(*Hub, *callSession) ([]string, error) { return e.phones, nil }
	describeCaller = func(int64, int64) (string, bool) { return "甲", true }
	sendCallPush = func(_ *Hub, call push.IncomingCall) []push.CallTarget {
		e.pushMu.Lock()
		defer e.pushMu.Unlock()
		e.pushed = append(e.pushed, call)
		e.log = append(e.log, "call "+call.CallID)
		return make([]push.CallTarget, 1)
	}
	origEnded := sendCallEnded
	sendCallEnded = func(_ *Hub, p *pushedCall, except, reason string) {
		e.pushMu.Lock()
		defer e.pushMu.Unlock()
		e.log = append(e.log, strings.TrimSpace("end "+p.call.CallID+" "+reason+" "+except))
		if len(p.targets) != 1 {
			e.log = append(e.log, "没有带上推送时记下的手机")
		}
	}
	t.Cleanup(func() {
		defer func() { sendCallEnded = origEnded }()
		e.h.stopAllCalls()
		e.pushCount()
		phoneDeviceIDs, sendCallPush, describeCaller, callPushEnabled = origPhones, origPush, origCaller, origEnabled
	})
	return e
}

// connect 与 registerClient 里通话相关的步骤一致，不碰数据库
func (e *callEnv) connect(userID int64, deviceID string) *Client {
	e.Helper()
	return e.connectWith(userID, deviceID, true)
}

func (e *callEnv) connectWith(userID int64, deviceID string, capable bool) *Client {
	e.Helper()
	c := newTestClient(e.T, e.h, userID, deviceID)
	c.SetCallCapable(capable)
	e.h.registerClient(c)
	return c
}

func (e *callEnv) disconnect(c *Client) {
	c.Close()
	e.h.unregisterClient(c)
}

func (e *callEnv) send(c *Client, to int64, typ MessageType, callID, reason string) {
	msg := serverCallSignal(typ, to, callID, reason)
	msg.FromUserID = c.userID
	e.h.handleCallSignal(c, msg)
}

func (e *callEnv) expect(c *Client, what string, want ...MessageType) {
	e.Helper()
	if got := drainTypes(c); !slices.Equal(got, want) {
		e.Fatalf("%s: %s got %v, want %v", what, c.deviceID, got, want)
	}
}

// expectElsewhere 恰好收到一条 call_handled_elsewhere
func (e *callEnv) expectElsewhere(c *Client, reason string) {
	e.Helper()
	select {
	case m := <-c.send:
		if m.Type != MessageTypeCallHandledElsewhere || m.Metadata["reason"] != reason ||
			m.Metadata["call_id"] != "c1" || m.FromUserID != callerID {
			e.Fatalf("%s 收到的不对: %+v", c.deviceID, m)
		}
	default:
		e.Fatalf("%s 没有收到 call_handled_elsewhere", c.deviceID)
	}
	e.expect(c, "多余的信令")
}

// expectRinging 恰好收到一条振铃。offline：服务器代发的、标明对方不在线，否则是设备发来的
func (e *callEnv) expectRinging(c *Client, offline bool) {
	e.Helper()
	select {
	case m := <-c.send:
		_, marked := m.Metadata["callee_offline"]
		if m.Type != MessageTypeCallRinging || marked != offline || (m.FromUserID == 0) != offline ||
			(offline && m.Metadata["callee_offline"] != 1) {
			e.Fatalf("%s 收到的不对: %+v", c.deviceID, m)
		}
	default:
		e.Fatalf("%s 没有收到振铃", c.deviceID)
	}
	e.expect(c, "多余的信令")
}

func (e *callEnv) expectRecords(what string, ringing, answered int) {
	e.Helper()
	if r, a := callCounts(e.h); r != ringing || a != answered {
		e.Fatalf("%s: 响铃 %d、已接听 %d, want %d、%d", what, r, a, ringing, answered)
	}
}

// ring 主叫 a1 呼叫被叫的 b1、b2，两台都收到 offer
func (e *callEnv) ring() (a1, a2, b1, b2 *Client) {
	e.Helper()
	a1, a2 = e.connect(callerID, "a1"), e.connect(callerID, "a2")
	b1, b2 = e.connect(calleeID, "b1"), e.connect(calleeID, "b2")
	e.phones = []string{"b1", "b2"}
	e.send(a1, calleeID, MessageTypeCallOffer, "c1", "")
	e.expect(b1, "来电", MessageTypeCallOffer)
	e.expect(b2, "来电", MessageTypeCallOffer)
	e.expect(a1, "有设备在线时不代发振铃")
	return
}

func TestCall_AnswerStopsOtherDevices(t *testing.T) {
	e := newCallEnv(t)
	a1, a2, b1, b2 := e.ring()
	if got := e.pushCount(); got != 1 {
		t.Fatalf("在线也要推送, got %d", got)
	}

	e.send(b1, callerID, MessageTypeCallRinging, "c1", "")
	e.send(b2, callerID, MessageTypeCallRinging, "c1", "")
	e.expect(a1, "振铃", MessageTypeCallRinging, MessageTypeCallRinging)
	e.send(a1, calleeID, MessageTypeCallICE, "c1", "")
	e.expect(b1, "接听前的 ICE", MessageTypeCallICE)
	e.expect(b2, "接听前的 ICE", MessageTypeCallICE)
	e.send(b2, callerID, MessageTypeCallICE, "c1", "")
	e.expect(a1, "被叫的 ICE", MessageTypeCallICE)

	e.send(b1, callerID, MessageTypeCallAnswer, "c1", "")
	e.expect(a1, "接听", MessageTypeCallAnswer)
	e.expect(b1, "接听的那台")
	e.expectElsewhere(b2, callElsewhereAnswered)
	e.expectRecords("接听后", 0, 1)

	// 第二个 answer 丢弃，并告诉它已被接听
	e.send(b2, callerID, MessageTypeCallAnswer, "c1", "")
	e.expectElsewhere(b2, callElsewhereAnswered)
	// 接听的同时另一台按了拒接、挂断，都不能影响这通电话
	e.send(b2, callerID, MessageTypeCallReject, "c1", "")
	e.send(b2, callerID, MessageTypeCallHangup, "c1", "")
	e.send(b2, callerID, MessageTypeCallICE, "c1", "")
	e.send(a2, calleeID, MessageTypeCallHangup, "c1", "")
	e.expect(a1, "没接听的设备的信令")
	e.expect(b1, "主叫其他设备的信令")
	e.expectRecords("无关设备挂断", 0, 1)

	e.send(a1, calleeID, MessageTypeCallSAS, "c1", "")
	e.send(a1, calleeID, MessageTypeCallICE, "c1", "")
	e.expect(b1, "接听后", MessageTypeCallSAS, MessageTypeCallICE)
	e.expect(b2, "call_sas 只到接听那台")
	e.send(b1, callerID, MessageTypeCallHangup, "c1", "")
	e.expect(a1, "挂断", MessageTypeCallHangup)
	e.expectRecords("挂断后", 0, 0)
	e.expect(a2, "主叫的其他设备始终收不到")
}

func TestCall_BusyWaitsForOtherDevices(t *testing.T) {
	for _, typ := range []MessageType{MessageTypeCallBusy, MessageTypeCallReject} {
		e := newCallEnv(t)
		a1, _, b1, b2 := e.ring()
		reason := ""
		if typ == MessageTypeCallReject {
			reason = "clock_skew"
		}
		// 现有客户端自动回的忙线不带 call_id
		e.send(b1, callerID, typ, "", reason)
		e.expect(a1, "还有一台在响，不转给主叫")
		e.expect(b2, "其他设备继续响")
		e.expectRecords("一台回绝", 1, 0)
		e.send(b2, callerID, typ, "", reason)
		e.expect(a1, "都回绝了才转一条", typ)
		e.expectRecords("都回绝", 0, 0)
		e.pushCount()
	}
}

func TestCall_BusyWaitsForOfflinePhone(t *testing.T) {
	e := newCallEnv(t)
	a1, _, b1, b2 := e.ring()
	e.phones = []string{"b1", "b2", utils.DefaultDeviceID}
	e.send(b1, callerID, MessageTypeCallBusy, "c1", "")
	e.send(b2, callerID, MessageTypeCallBusy, "c1", "")
	e.expect(a1, "还有一台手机等推送唤醒")

	// 查不到设备行时不能当作都回绝了
	phoneDeviceIDs = func(*Hub, *callSession) ([]string, error) { return nil, errors.New("模拟抖动") }
	e.send(b2, callerID, MessageTypeCallBusy, "c1", "")
	e.expect(a1, "查库失败")
	e.expectRecords("查库失败", 1, 0)
}

func TestCall_ManualRejectEndsForAll(t *testing.T) {
	e := newCallEnv(t)
	a1, _, b1, b2 := e.ring()
	e.send(b1, callerID, MessageTypeCallReject, "c1", "")
	e.expect(a1, "拒接", MessageTypeCallReject)
	e.expect(b1, "拒接的那台")
	e.expectElsewhere(b2, callElsewhereRejected)
	e.expectRecords("拒接后", 0, 0)
}

func TestCall_CallerHangupWhileRinging(t *testing.T) {
	e := newCallEnv(t)
	_, a2, b1, b2 := e.ring()
	e.send(a2, calleeID, MessageTypeCallHangup, "c1", "")
	e.expect(b1, "主叫其他设备不能挂断")
	a1 := e.h.callClient(callerID, "a1")
	e.send(a1, calleeID, MessageTypeCallHangup, "c1", "")
	e.expect(b1, "主叫挂断", MessageTypeCallHangup)
	e.expect(b2, "主叫挂断", MessageTypeCallHangup)
	e.expectRecords("挂断后", 0, 0)
}

func TestCall_Timeout(t *testing.T) {
	e := newCallEnv(t)
	e.h.calls.ringTimeout = 50 * time.Millisecond
	a1, a2, b1, b2 := e.ring()
	waitFor(t, "响铃超时", func() bool { r, _ := callCounts(e.h); return r == 0 })
	m := <-a1.send
	if m.Type != MessageTypeCallBusy || m.Metadata["reason"] != "offline" {
		t.Fatalf("主叫收到的不对: %+v", m)
	}
	e.expectElsewhere(b1, callElsewhereTimeout)
	e.expectElsewhere(b2, callElsewhereTimeout)
	e.expect(a2, "主叫的其他设备")
}

func TestCall_RedeliverOnNewConnection(t *testing.T) {
	e := newCallEnv(t)
	_, _, b1, b2 := e.ring()

	// 同一条连接重复触发不重复投
	e.h.callDeviceConnected(b1)
	e.expect(b1, "同一条连接")

	// 每次重连都再投
	e.disconnect(b1)
	b1 = e.connect(calleeID, "b1")
	e.expect(b1, "断开后重连", MessageTypeCallOffer)
	b1 = e.connect(calleeID, "b1")
	e.expect(b1, "顶替旧连接", MessageTypeCallOffer)

	// 回过振铃的也再投：可能是进程被杀后又被推送唤醒
	e.send(b2, callerID, MessageTypeCallRinging, "c1", "")
	e.h.callDeviceConnected(b2)
	e.expect(b2, "同一条连接回过振铃")
	e.disconnect(b2)
	b2 = e.connect(calleeID, "b2")
	e.expect(b2, "回过振铃的设备重连", MessageTypeCallOffer)

	// 回绝过的不再投
	b5 := e.connect(calleeID, "b5")
	e.expect(b5, "新上线", MessageTypeCallOffer)
	e.send(b5, callerID, MessageTypeCallBusy, "c1", "")
	e.disconnect(b5)
	b5 = e.connect(calleeID, "b5")
	e.expect(b5, "回绝过的设备重连")

	// 响铃途中才上线的设备
	b3 := e.connect(calleeID, "b3")
	e.expect(b3, "新上线", MessageTypeCallOffer)

	e.send(b1, callerID, MessageTypeCallAnswer, "c1", "")
	e.expectElsewhere(b2, callElsewhereAnswered)
	e.expectElsewhere(b3, callElsewhereAnswered)
	e.expect(e.connect(calleeID, "b4"), "接听后上线的设备")
}

func TestCall_NobodyOnline(t *testing.T) {
	e := newCallEnv(t)
	a1 := e.connect(callerID, "a1")
	e.send(a1, calleeID, MessageTypeCallOffer, "c1", "")
	if got := e.pushCount(); got != 1 {
		t.Fatalf("应推送, got %d", got)
	}
	// 推送发出去不代表对方在响，主叫仍然只有「可能不在线」这一条
	e.expectRinging(a1, true)
	b1 := e.connect(calleeID, "b1")
	e.expect(b1, "唤醒后补投", MessageTypeCallOffer)
	e.send(b1, callerID, MessageTypeCallRinging, "c1", "")
	e.expectRinging(a1, false)
	e.send(b1, callerID, MessageTypeCallAnswer, "c1", "")
	e.expect(a1, "接听", MessageTypeCallAnswer)
}

// 旧版客户端的 offer 可能没有 call_id
func TestCall_NobodyOnlineWithoutCallID(t *testing.T) {
	e := newCallEnv(t)
	a1 := e.connect(callerID, "a1")
	e.send(a1, calleeID, MessageTypeCallOffer, "", "")
	e.expectRinging(a1, true)
}

func TestCall_IncapableConnectionIgnored(t *testing.T) {
	e := newCallEnv(t)
	a1 := e.connect(callerID, "a1")
	desktop := e.connectWith(calleeID, "pc", false)
	e.phones = []string{"b1"}
	e.send(a1, calleeID, MessageTypeCallOffer, "c1", "")
	e.expect(a1, "只有电脑在线，按没有设备在线处理", MessageTypeCallRinging)

	e.send(desktop, callerID, MessageTypeCallReject, "c1", "")
	e.disconnect(desktop)
	desktop = e.connectWith(calleeID, "pc", false)
	e.expect(desktop, "电脑不收信令")
	e.expectRecords("电脑重连、发信令", 1, 0)

	// 凑「都回绝了」时不算电脑
	b1 := e.connect(calleeID, "b1")
	e.expect(b1, "手机仍能接到", MessageTypeCallOffer)
	e.send(b1, callerID, MessageTypeCallBusy, "c1", "")
	e.expect(a1, "手机回忙线", MessageTypeCallBusy)
	e.expect(desktop, "电脑不收信令")
}

// 电脑和手机同时在线：电脑不参与通话，它的信令和上下线不影响手机。
func TestCall_DesktopOnlineDoesNotAffectPhone(t *testing.T) {
	e := newCallEnv(t)
	a1 := e.connect(callerID, "a1")
	desktop, phone := e.connectWith(calleeID, "mac", false), e.connect(calleeID, "b1")
	e.phones = []string{"b1"}
	e.send(a1, calleeID, MessageTypeCallOffer, "c1", "")
	e.expect(phone, "来电", MessageTypeCallOffer)
	if got := e.pushCount(); got != 1 {
		t.Fatalf("电脑在线时仍应给手机推送, got %d", got)
	}

	for _, typ := range []MessageType{MessageTypeCallBusy, MessageTypeCallReject, MessageTypeCallAnswer, MessageTypeCallHangup} {
		e.send(desktop, callerID, typ, "c1", "")
	}
	e.expect(desktop, "来电、发信令")
	e.disconnect(desktop)
	desktop = e.connectWith(calleeID, "mac", false)
	e.expect(a1, "电脑发信令、重连")
	e.expect(phone, "电脑发信令、重连")
	e.expectRecords("电脑发信令、重连", 1, 0)

	e.send(phone, callerID, MessageTypeCallAnswer, "c1", "")
	e.expect(a1, "手机接听", MessageTypeCallAnswer)
	e.expect(desktop, "手机接听")
	e.disconnect(desktop)
	e.expect(a1, "通话中电脑下线")
	e.expectRecords("通话中电脑下线", 0, 1)
}

func TestCall_SecondCallerGetsBusy(t *testing.T) {
	e := newCallEnv(t)
	_, _, b1, _ := e.ring()
	other := e.connect(thirdID, "x")
	e.send(other, calleeID, MessageTypeCallOffer, "c9", "")
	e.expect(other, "被叫正在响铃", MessageTypeCallBusy)
	e.expect(b1, "不同主叫的 offer 不投递")
	if got := e.pushCount(); got != 1 {
		t.Fatalf("回忙线的来电不应推送, got %d", got)
	}
	// 第三个人不能替别人挂断。没有他的记录，按无记录转发，由客户端核对发送方
	e.send(other, calleeID, MessageTypeCallHangup, "", "")
	e.expectRecords("第三人挂断", 1, 0)
	e.send(b1, callerID, MessageTypeCallAnswer, "c1", "")
	e.expectRecords("原来电仍可接听", 0, 1)

	// 已接听时不由服务器回忙线，其他设备照常响
	e.send(other, calleeID, MessageTypeCallOffer, "c10", "")
	e.expect(other, "被叫在通话中")
	e.expectRecords("通话中又来电", 1, 1)
}

// TestBlockedLooksLikeBusy 被屏蔽和真的忙线，主叫收到的内容要一样。
func TestBlockedLooksLikeBusy(t *testing.T) {
	e := newCallEnv(t)
	e.ring()
	other := e.connect(thirdID, "x")
	e.send(other, calleeID, MessageTypeCallOffer, "c9", "")
	busy := <-other.send
	stubIsBlocked(t, func(int64, int64) bool { return true })
	e.send(other, calleeID, MessageTypeCallOffer, "c9", "")
	blocked := <-other.send
	if blocked.Type != busy.Type || blocked.FromUserID != busy.FromUserID ||
		len(blocked.Metadata) != len(busy.Metadata) || blocked.Metadata["call_id"] != busy.Metadata["call_id"] {
		t.Fatalf("忙线 %+v, 屏蔽 %+v", busy, blocked)
	}
}

func TestCall_SameCallerRedials(t *testing.T) {
	e := newCallEnv(t)
	_, a2, b1, _ := e.ring()
	e.send(a2, calleeID, MessageTypeCallOffer, "c2", "")
	e.expect(b1, "先停掉旧的，再响新的", MessageTypeCallHangup, MessageTypeCallOffer)
	e.expectRecords("重拨", 1, 0)
	e.send(b1, callerID, MessageTypeCallAnswer, "c2", "")
	e.expect(a2, "接听转给重拨的那台", MessageTypeCallAnswer)
}

// 双方用另外的设备接通第二通，第一通的记录和信令不受影响
func TestCall_SecondCallKeepsFirst(t *testing.T) {
	e := newCallEnv(t)
	a1, a2, b1, b2 := e.ring()
	e.send(b1, callerID, MessageTypeCallAnswer, "c1", "")
	e.send(a2, calleeID, MessageTypeCallOffer, "c2", "")
	e.send(b2, callerID, MessageTypeCallAnswer, "c2", "")
	e.expectRecords("两通都在", 0, 2)
	for _, c := range []*Client{a1, a2, b1, b2} {
		drainTypes(c)
	}

	e.send(a1, calleeID, MessageTypeCallICE, "c1", "")
	e.expect(b1, "第一通", MessageTypeCallICE)
	e.send(b2, callerID, MessageTypeCallSAS, "c2", "")
	e.expect(a2, "第二通", MessageTypeCallSAS)
	e.send(b1, callerID, MessageTypeCallICE, "", "") // 没有 call_id 时按设备区分
	e.expect(a1, "没有 call_id", MessageTypeCallICE)
	e.send(a1, calleeID, MessageTypeCallHangup, "c1", "")
	e.expect(b1, "只挂第一通", MessageTypeCallHangup)
	e.expect(b2, "只挂第一通")
	e.expect(a2, "只挂第一通")
	e.expectRecords("只挂第一通", 0, 1)

	// 同一台设备重新接通：它只能通一个话，没挂断的旧记录要换掉
	e.send(a2, calleeID, MessageTypeCallOffer, "c3", "")
	e.send(b1, callerID, MessageTypeCallAnswer, "c3", "")
	e.expectRecords("旧记录换掉", 0, 1)
}

// 发起太频繁按忙线回，不响铃也不推送；上限以内的重拨不受影响
func TestCall_OfferRateLimit(t *testing.T) {
	setup := func(t *testing.T) (*callEnv, *Client) {
		e := newCallEnv(t)
		real := newCallRegistry()
		e.h.calls.offersPerCallee, e.h.calls.offersPerCaller = real.offersPerCallee, real.offersPerCaller
		return e, e.connect(callerID, "a1")
	}
	calls := 0
	dial := func(e *callEnv, c *Client, to int64) MessageType {
		e.Helper()
		calls++
		e.send(c, to, MessageTypeCallOffer, "c"+strconv.Itoa(calls), "")
		got := drainTypes(c)
		if len(got) != 1 {
			e.Fatalf("应恰好回一条, got %v", got)
		}
		return got[0] // 被叫不在线，放行时回振铃
	}

	t.Run("同一被叫", func(t *testing.T) {
		e, a := setup(t)
		for i := 1; i <= 8; i++ {
			want := MessageTypeCallRinging
			if i > 6 {
				want = MessageTypeCallBusy
			}
			if got := dial(e, a, calleeID); got != want {
				t.Fatalf("第 %d 次 got %s, want %s", i, got, want)
			}
			e.pushCount() // 等这一次发完，否则会和下一次合并
		}
		if got := e.pushCount(); got != 6 {
			t.Fatalf("超过上限不应推送, got %d", got)
		}
		if got := dial(e, a, thirdID); got != MessageTypeCallRinging {
			t.Fatalf("打给别人不受影响, got %s", got)
		}
		if got := dial(e, e.connect(int64(9), "x"), int64(10)); got != MessageTypeCallRinging {
			t.Fatalf("别的主叫不受影响, got %s", got)
		}
	})
	t.Run("合计", func(t *testing.T) {
		e, a := setup(t)
		for i := int64(1); i <= 22; i++ {
			want := MessageTypeCallRinging
			if i > 20 {
				want = MessageTypeCallBusy
			}
			if got := dial(e, a, 100+i); got != want {
				t.Fatalf("第 %d 次 got %s, want %s", i, got, want)
			}
		}
	})
}

// TestCall_Glare 双方同时互相呼叫，各自的信令不能串到另一通。
func TestCall_Glare(t *testing.T) {
	e := newCallEnv(t)
	a, b := e.connect(callerID, "a1"), e.connect(calleeID, "b1")
	e.send(a, calleeID, MessageTypeCallOffer, "ab", "")
	e.send(b, callerID, MessageTypeCallOffer, "ba", "")
	drainTypes(a)
	drainTypes(b)
	e.send(a, calleeID, MessageTypeCallHangup, "ab", "")
	h := e.h.calls
	if h.ringing[calleeID] != nil || h.ringing[callerID] == nil {
		t.Fatal("只应结束 a 发起的那通")
	}
	e.send(a, calleeID, MessageTypeCallAnswer, "ba", "")
	e.expect(b, "挂断后接听", MessageTypeCallHangup, MessageTypeCallAnswer)
	e.expectRecords("接听后", 0, 1)
}

func TestCall_LegacyDevice(t *testing.T) {
	e := newCallEnv(t)
	a1 := e.connect(callerID, "a1")
	legacy, b1 := e.connect(calleeID, utils.DefaultDeviceID), e.connect(calleeID, "b1")
	e.send(a1, calleeID, MessageTypeCallOffer, "c1", "")
	drainTypes(legacy)
	drainTypes(b1)
	e.send(b1, callerID, MessageTypeCallAnswer, "c1", "")
	m := <-legacy.send
	if m.Type != MessageTypeCallHangup || m.FromUserID != callerID || m.Metadata["call_id"] != "c1" {
		t.Fatalf("旧版应收到主叫的 call_hangup: %+v", m)
	}
	e.send(a1, calleeID, MessageTypeCallHangup, "c1", "")
	drainTypes(b1)
	drainTypes(a1)

	// 旧版正在别的通话里、已自动回忙线：不再给它发挂断，早期版本会把正在进行的通话挂掉
	e.send(a1, calleeID, MessageTypeCallOffer, "c2", "")
	drainTypes(legacy)
	e.send(legacy, callerID, MessageTypeCallBusy, "", "")
	e.send(a1, calleeID, MessageTypeCallHangup, "c2", "")
	e.expect(legacy, "已回绝的旧版")
	e.expect(b1, "其他设备", MessageTypeCallOffer, MessageTypeCallHangup)
}

// TestCall_NoRecordFallback 没有记录的信令转给对方全部支持通话的连接。
func TestCall_NoRecordFallback(t *testing.T) {
	e := newCallEnv(t)
	a1 := e.connect(callerID, "a1")
	b1, b2, pc := e.connect(calleeID, "b1"), e.connect(calleeID, "b2"), e.connectWith(calleeID, "pc", false)
	e.send(a1, calleeID, MessageTypeCallHangup, "old", "")
	e.expect(b1, "无记录", MessageTypeCallHangup)
	e.expect(b2, "无记录", MessageTypeCallHangup)
	e.expect(pc, "无记录")
}

func TestCall_AnsweredRecordLifetime(t *testing.T) {
	setup := func(t *testing.T) (e *callEnv, a1, b1 *Client) {
		e = newCallEnv(t)
		e.h.calls.resumeTimeout = 80 * time.Millisecond
		a1, _, b1, _ = e.ring()
		return e, a1, b1
	}
	gone := func(e *callEnv) func() bool {
		return func() bool { _, n := callCounts(e.h); return n == 0 }
	}

	t.Run("断线没续上", func(t *testing.T) {
		e, a1, b1 := setup(t)
		e.send(b1, callerID, MessageTypeCallAnswer, "c1", "")
		e.disconnect(a1)
		e.expectRecords("宽限期内", 0, 1)
		waitFor(t, "删除记录", gone(e))
	})
	t.Run("及时重连", func(t *testing.T) {
		e, _, b1 := setup(t)
		e.send(b1, callerID, MessageTypeCallAnswer, "c1", "")
		e.disconnect(b1)
		b1 = e.connect(calleeID, "b1")
		time.Sleep(200 * time.Millisecond)
		e.expectRecords("重连后", 0, 1)
		b1 = e.connect(calleeID, "b1") // 直接顶替
		time.Sleep(200 * time.Millisecond)
		e.expectRecords("顶替后", 0, 1)
		e.connectWith(calleeID, "b1", false) // 被不支持通话的连接顶替，不算续上
		waitFor(t, "删除记录", gone(e))
	})
	t.Run("主叫响铃期间已断线", func(t *testing.T) {
		e, a1, b1 := setup(t)
		e.disconnect(a1)
		e.send(b1, callerID, MessageTypeCallAnswer, "c1", "")
		waitFor(t, "删除记录", gone(e))
	})
	t.Run("超过最长时间", func(t *testing.T) {
		e, _, b1 := setup(t)
		e.h.calls.maxDuration = 50 * time.Millisecond
		e.send(b1, callerID, MessageTypeCallAnswer, "c1", "")
		waitFor(t, "删除记录", gone(e))
	})
	t.Run("关闭服务", func(t *testing.T) {
		e, a1, b1 := setup(t)
		e.send(b1, callerID, MessageTypeCallAnswer, "c1", "")
		e.disconnect(a1)
		e.h.stopAllCalls()
		e.expectRecords("关闭后", 0, 0)
	})
}

// TestCall_ConcurrentAnswer 多台同时接听，只有一台接通，其余都收到 call_handled_elsewhere。
func TestCall_ConcurrentAnswer(t *testing.T) {
	e := newCallEnv(t)
	a1 := e.connect(callerID, "a1")
	var devices []*Client
	for i := 0; i < 8; i++ {
		devices = append(devices, e.connect(calleeID, testDeviceID(i)))
	}
	for round := 0; round < 30; round++ {
		e.send(a1, calleeID, MessageTypeCallOffer, "c1", "")
		var wg sync.WaitGroup
		for _, d := range devices {
			wg.Add(1)
			go func() {
				defer wg.Done()
				e.send(d, callerID, MessageTypeCallAnswer, "c1", "")
			}()
		}
		wg.Wait()
		e.expect(a1, "只应收到一个 answer", MessageTypeCallAnswer)
		winners := 0
		for _, d := range devices {
			if !slices.Contains(drainTypes(d), MessageTypeCallHandledElsewhere) {
				winners++
			}
		}
		if winners != 1 {
			t.Fatalf("应只有一台接通, got %d", winners)
		}
		e.send(a1, calleeID, MessageTypeCallHangup, "c1", "")
		for _, d := range devices {
			drainTypes(d)
		}
		e.expectRecords("挂断后", 0, 0)
	}
}

// TestCall_AnswerRacesTimeout 到期与接听同时发生，只有一个生效。
func TestCall_AnswerRacesTimeout(t *testing.T) {
	e := newCallEnv(t)
	a1, b1, b2 := e.connect(callerID, "a1"), e.connect(calleeID, "b1"), e.connect(calleeID, "b2")
	answeredFirst := 0
	for round := 0; round < 200; round++ {
		e.h.calls.ringTimeout = time.Millisecond
		e.send(a1, calleeID, MessageTypeCallOffer, "c1", "")
		drainTypes(b2)
		time.Sleep(time.Duration(800+round*3) * time.Microsecond)
		e.send(b1, callerID, MessageTypeCallAnswer, "c1", "")
		waitFor(t, "离开响铃", func() bool { r, _ := callCounts(e.h); return r == 0 })

		toCaller := drainTypes(a1)
		_, answered := callCounts(e.h)
		if answered == 1 {
			answeredFirst++
			if !slices.Equal(toCaller, []MessageType{MessageTypeCallAnswer}) {
				t.Fatalf("接听生效时主叫只应收到 answer, got %v", toCaller)
			}
		} else if toCaller[0] != MessageTypeCallBusy {
			t.Fatalf("到期生效时主叫应先收到 call_busy, got %v", toCaller)
		}
		e.send(a1, calleeID, MessageTypeCallHangup, "c1", "")
		drainTypes(b1)
		drainTypes(b2)
		drainTypes(a1)
		e.expectRecords("结束后", 0, 0)
	}
	t.Logf("接听先生效 %d/200", answeredFirst)
}

// TestCall_ConcurrentReconnect 接听的同时另一台反复重连：不论先后，补投过 offer 的连接一定会收到停止响铃。
func TestCall_ConcurrentReconnect(t *testing.T) {
	e := newCallEnv(t)
	a1, b1 := e.connect(callerID, "a1"), e.connect(calleeID, "b1")
	for round := 0; round < 60; round++ {
		e.send(a1, calleeID, MessageTypeCallOffer, "c1", "")
		b2 := newTestClient(t, e.h, calleeID, "b2")
		var wg sync.WaitGroup
		wg.Add(2)
		go func() { defer wg.Done(); e.h.addClient(b2); e.h.callDeviceConnected(b2) }()
		go func() { defer wg.Done(); e.send(b1, callerID, MessageTypeCallAnswer, "c1", "") }()
		wg.Wait()
		got := drainTypes(b2)
		if slices.Contains(got, MessageTypeCallOffer) && got[len(got)-1] != MessageTypeCallHandledElsewhere {
			t.Fatalf("b2 会一直响: %v", got)
		}
		e.send(a1, calleeID, MessageTypeCallHangup, "c1", "")
		e.h.removeClient(b2)
		drainTypes(a1)
		drainTypes(b1)
	}
}

var registerCallTestDB sync.Once

// TestPhoneDeviceIDs 需真实 MySQL：只算在用、有推送 token（iPhone 有 voip_token 也行）的手机，旧版行算 default-device。
func TestPhoneDeviceIDs(t *testing.T) {
	const user = int64(990320)
	dsn := os.Getenv("TEST_MYSQL_DSN")
	if dsn == "" {
		t.Skip("未设置 TEST_MYSQL_DSN")
	}
	registerCallTestDB.Do(func() {
		if err := orm.RegisterDataBase("default", "mysql", dsn); err != nil {
			t.Fatal(err)
		}
	})
	o := orm.NewOrm()
	exec := func(query string, args ...interface{}) {
		t.Helper()
		if _, err := o.Raw(query, args...).Exec(); err != nil {
			t.Fatal(err)
		}
	}
	// 先删再建：同一个库里可能留着缺列的旧表。库名要求带 test，免得误连别的库
	if !strings.Contains(dsn, "test") {
		t.Fatal("TEST_MYSQL_DSN 的库名必须含 test")
	}
	exec(`DROP TABLE IF EXISTS devices`)
	exec(`CREATE TABLE devices (
		id BIGINT PRIMARY KEY AUTO_INCREMENT, user_id BIGINT NOT NULL, device_id VARCHAR(100) NOT NULL,
		device_name VARCHAR(100), device_type VARCHAR(50), push_provider VARCHAR(20) NOT NULL DEFAULT 'auto',
		push_token VARCHAR(500), is_active TINYINT(1) NOT NULL DEFAULT 1, created_at DATETIME NOT NULL,
		updated_at DATETIME NOT NULL, last_seen_at DATETIME, install_id CHAR(32), session_version INT NOT NULL DEFAULT 0,
		identity_fp VARCHAR(16) NOT NULL DEFAULT '', voip_token VARCHAR(200) NOT NULL DEFAULT '',
		call_push TINYINT NOT NULL DEFAULT 0, UNIQUE KEY uk_devices_user_install (user_id, install_id)
	) ENGINE=InnoDB`)
	clear := func() { exec(`DELETE FROM devices WHERE user_id = ?`, user) }
	clear()
	t.Cleanup(clear)
	for i, d := range []struct {
		install   interface{}
		typ       string
		token     string
		activated int
	}{
		{testDeviceID(1), "ios", "t1", 1},
		{testDeviceID(2), "android", "t2", 1},
		{testDeviceID(3), "ios", "", 1},
		{testDeviceID(4), "ios", "t4", 0},
		{testDeviceID(5), "macos", "t5", 1},
		{nil, "ios", "t6", 1},
		{nil, "android", "", 1},
	} {
		exec(`INSERT INTO devices (user_id, device_id, device_type, push_token, is_active, install_id, created_at, updated_at)
			VALUES (?, ?, ?, ?, ?, ?, NOW(), NOW())`, user, i, d.typ, d.token, d.activated, d.install)
	}
	// 没给通知权限的 iPhone 只有 voip_token；安卓不看这一列
	for i, typ := range map[int]string{6: "ios", 7: "android"} {
		exec(`INSERT INTO devices (user_id, device_id, device_type, voip_token, install_id, created_at, updated_at)
			VALUES (?, ?, ?, 'aa', ?, NOW(), NOW())`, user, i, typ, testDeviceID(i))
	}
	if err := push.InitPushManager(&push.PushConfig{Enabled: true, CallVoIPEnabled: true, CallFriendsOnly: true}); err != nil {
		t.Fatal(err)
	}
	h := NewHub(DefaultConfig(), push.GetManager(), nil)
	originalCaller := describeCaller
	t.Cleanup(func() {
		describeCaller = originalCaller
		_ = push.InitPushManager(&push.PushConfig{})
	})
	for _, isFriend := range []bool{true, false} {
		describeCaller = func(int64, int64) (string, bool) { return "甲", isFriend }
		ids, err := phoneDeviceIDs(h, &callSession{calleeID: user, callID: strings.Repeat("a", 32)})
		if err != nil {
			t.Fatal(err)
		}
		slices.Sort(ids)
		want := []string{testDeviceID(1), testDeviceID(2), utils.DefaultDeviceID}
		if isFriend { // 非好友来电不发 VoIP 推送，只有 voip_token 的那台叫不醒，不用等
			want = slices.Insert(want, 2, testDeviceID(6))
		}
		if !slices.Equal(ids, want) {
			t.Errorf("好友=%v: got %v, want %v", isFriend, ids, want)
		}
	}
}

// expectHangup 恰好收到一条服务器替 from 发的挂断。没有发送者的挂断客户端会丢弃（包括 1.9.0）
func (e *callEnv) expectHangup(c *Client, from int64, callID string) {
	e.Helper()
	select {
	case m := <-c.send:
		if m.Type != MessageTypeCallHangup || m.FromUserID != from || m.ToUserID != c.userID ||
			callMetadata(m, "call_id") != callID || m.Metadata["reason"] != callHangupRevoked {
			e.Fatalf("%s 收到的不对: %+v", c.deviceID, m)
		}
	default:
		e.Fatalf("%s 没有收到挂断", c.deviceID)
	}
	e.expect(c, "多余的信令")
}

// answered 主叫 a1 与被叫 b1 正在通话，信令都已取走
func (e *callEnv) answered() (a1, a2, b1, b2 *Client) {
	e.Helper()
	a1, a2, b1, b2 = e.ring()
	e.send(b1, callerID, MessageTypeCallAnswer, "c1", "")
	for _, c := range []*Client{a1, a2, b1, b2} {
		drainTypes(c)
	}
	e.expectRecords("接听后", 0, 1)
	return
}

func TestCall_RevokedDeviceHangsUp(t *testing.T) {
	for name, kick := range map[string]func(h *Hub, userID int64, deviceID string){
		"被移除":     func(h *Hub, u int64, d string) { h.DisconnectDevice(u, d) },
		"别的设备改密码": func(h *Hub, u int64, _ string) { h.DisconnectUser(u, "other") },
		"删除账号":    func(h *Hub, u int64, _ string) { h.DisconnectUser(u, "") },
	} {
		t.Run(name+"/被叫", func(t *testing.T) {
			e := newCallEnv(t)
			a1, a2, b1, _ := e.answered()
			kick(e.h, calleeID, "b1")
			e.expectHangup(a1, calleeID, "c1")
			e.expect(a2, "主叫的其他设备")
			e.expectRecords("踢下线后", 0, 0)
			// 之后的正常注销不再触发什么
			e.h.unregisterClient(b1)
			e.expect(a1, "注销后")
		})
		t.Run(name+"/主叫", func(t *testing.T) {
			e := newCallEnv(t)
			_, _, b1, b2 := e.answered()
			kick(e.h, callerID, "a1")
			e.expectHangup(b1, callerID, "c1")
			e.expect(b2, "没有参与通话的设备")
			e.expectRecords("踢下线后", 0, 0)
		})
		t.Run(name+"/正在断线宽限期", func(t *testing.T) {
			e := newCallEnv(t)
			a1, _, b1, b2 := e.answered()
			e.disconnect(b1)
			e.disconnect(b2)
			e.expect(a1, "普通断线不挂断")
			e.expectRecords("普通断线", 0, 1)
			kick(e.h, calleeID, "b1")
			e.expectHangup(a1, calleeID, "c1")
			e.expectRecords("踢下线后", 0, 0)
		})
		t.Run(name+"/主叫正在响铃", func(t *testing.T) {
			e := newCallEnv(t)
			_, _, b1, b2 := e.ring()
			kick(e.h, callerID, "a1")
			e.expectHangup(b1, callerID, "c1")
			e.expectHangup(b2, callerID, "c1")
			e.expectRecords("踢下线后", 0, 0)
		})
	}
}

// 普通断线、换网、重连，以及踢的不是通话中的那台，都不能挂断
func TestCall_RevokeKeepsOtherCalls(t *testing.T) {
	e := newCallEnv(t)
	a1, _, b1, _ := e.answered()
	e.disconnect(b1)
	b1 = e.connect(calleeID, "b1")
	e.expect(a1, "断线重连")

	e.h.DisconnectDevice(calleeID, "b2")
	e.h.DisconnectDevice(callerID, "a2")
	e.h.DisconnectUser(thirdID, "")
	e.expect(a1, "踢了别的设备")
	e.expect(b1, "踢了别的设备")
	e.expectRecords("踢了别的设备", 0, 1)

	// b1 自己改密码：它会拿新 token 重连，通话接着打
	e.h.DisconnectUser(calleeID, "b1")
	e.h.unregisterClient(b1)
	e.expect(a1, "发起操作的那台")
	e.expectRecords("发起操作的那台", 0, 1)
	b1 = e.connect(calleeID, "b1")
	e.send(b1, callerID, MessageTypeCallHangup, "c1", "")
	e.expect(a1, "重连后正常挂断", MessageTypeCallHangup)
}

func TestCall_RevokedWhileRinging(t *testing.T) {
	e := newCallEnv(t)
	a1, _, b1, b2 := e.ring()
	e.phones = []string{"b2"}
	e.h.DisconnectDevice(calleeID, "b1")
	e.expect(a1, "还有一台在响")
	e.expect(b2, "还有一台在响")
	e.expectRecords("还有一台在响", 1, 0)
	// 暂时断线的那台还可能回来接
	e.phones = nil
	e.disconnect(b2)
	e.h.DisconnectDevice(calleeID, "b1")
	e.expectRecords("另一台暂时断线", 1, 0)
	b2 = e.connect(calleeID, "b2")
	e.expect(b2, "补投", MessageTypeCallOffer)
	e.h.DisconnectDevice(calleeID, "b2")
	e.expect(a1, "一台都不剩", MessageTypeCallBusy)
	e.expectRecords("一台都不剩", 0, 0)
	_ = b1

	e.pushCount()
	e = newCallEnv(t)
	a1, _, _, b2 = e.ring()
	e.h.DisconnectUser(calleeID, "b2")
	e.expect(a1, "改密码的那台还能接")
	e.expectRecords("改密码的那台还能接", 1, 0)
	e.h.DisconnectUser(calleeID, "")
	e.expect(a1, "账号删了", MessageTypeCallBusy)
	e.expectRecords("账号删了", 0, 0)
}

func TestCall_PushContent(t *testing.T) {
	e := newCallEnv(t)
	if e.h.calls.ringTimeout != 45*time.Second {
		t.Fatalf("响铃时限 %v", e.h.calls.ringTimeout)
	}
	e.ring()
	if e.pushCount() != 1 {
		t.Fatal("应推送一次")
	}
	c := e.pushed[0]
	if left := time.Until(c.RingUntil); left > 45*time.Second || left < 40*time.Second {
		t.Errorf("响铃剩余 %v", left)
	}
	c.RingUntil = time.Time{}
	if want := (push.IncomingCall{CalleeID: calleeID, CallerID: callerID, CallerName: "甲", CallID: "c1", IsFriend: true}); c != want {
		t.Errorf("got %+v", c)
	}
}

// 同一通重复的 offer：收到过的设备不再投，不再推送，也不重新计时
func TestCall_DuplicateOffer(t *testing.T) {
	e := newCallEnv(t)
	a1, _, b1, b2 := e.ring()
	s := e.h.calls.ringing[calleeID]
	until, timer := s.ringUntil, s.timer
	e.send(b2, callerID, MessageTypeCallBusy, "c1", "")
	for range 3 {
		e.send(a1, calleeID, MessageTypeCallOffer, "c1", "")
		e.expect(b1, "已经收到过的不再投")
		e.expect(b2, "回绝过的不再投")
	}
	e.expect(a1, "有设备在线")
	if got := e.pushCount(); got != 1 {
		t.Errorf("同一通只推一次, got %d", got)
	}
	if now := e.h.calls.ringing[calleeID]; now != s || !now.ringUntil.Equal(until) || now.timer != timer {
		t.Error("重复的 offer 不能延长响铃")
	}
	e.send(b1, callerID, MessageTypeCallAnswer, "c1", "")
	e.expect(a1, "仍能接听", MessageTypeCallAnswer)
}

// 推送很慢时，信令照常处理；期间的快速重拨只推最后一通，已挂断的不推
func TestCall_SlowPush(t *testing.T) {
	e := newCallEnv(t)
	entered, release := make(chan struct{}, 10), make(chan struct{})
	describeCaller = func(int64, int64) (string, bool) {
		entered <- struct{}{}
		<-release
		return "甲", true
	}
	a1, b1 := e.connect(callerID, "a1"), e.connect(calleeID, "b1")
	finished := make(chan struct{})
	go func() {
		defer close(finished)
		e.send(a1, calleeID, MessageTypeCallOffer, "c1", "")
		<-entered
		for _, id := range []string{"c2", "c3", "c4"} {
			e.send(a1, calleeID, MessageTypeCallOffer, id, "")
		}
		e.send(b1, callerID, MessageTypeCallRinging, "c4", "")
	}()
	select {
	case <-finished:
	case <-time.After(3 * time.Second):
		close(release)
		t.Fatal("推送拖住了信令，可能是在锁内发的")
	}
	e.expect(a1, "振铃", MessageTypeCallRinging)
	close(release)
	if got := e.pushCount(); got != 1 || e.pushed[0].CallID != "c4" {
		t.Fatalf("只应推最后一通: %+v", e.pushed)
	}

	// 发出去之前就挂断了
	e.send(a1, calleeID, MessageTypeCallHangup, "c4", "")
	release = make(chan struct{})
	e.send(a1, calleeID, MessageTypeCallOffer, "c5", "")
	<-entered
	<-entered
	e.send(a1, calleeID, MessageTypeCallHangup, "c5", "")
	close(release)
	if got := e.pushCount(); got != 1 {
		t.Fatalf("已挂断的不应推送, got %d", got)
	}
}

// 旧版客户端 30 秒就自己超时，服务器等 45 秒
func TestCall_LegacyRingTimeout(t *testing.T) {
	setup := func(t *testing.T) *callEnv {
		e := newCallEnv(t)
		e.h.calls.ringTimeout, e.h.calls.legacyRingTimeout = 450*time.Millisecond, 100*time.Millisecond
		return e
	}
	t.Run("旧版主叫先挂断", func(t *testing.T) {
		e := setup(t)
		a, b := e.connect(callerID, utils.DefaultDeviceID), e.connect(calleeID, "b1")
		e.send(a, calleeID, MessageTypeCallOffer, "c1", "")
		e.expect(b, "来电", MessageTypeCallOffer)
		time.Sleep(120 * time.Millisecond)
		e.send(a, calleeID, MessageTypeCallHangup, "c1", "")
		e.expect(b, "主叫超时挂断", MessageTypeCallHangup)
		e.expectRecords("挂断后", 0, 0)
		time.Sleep(450 * time.Millisecond)
		e.expect(a, "服务器的超时不应再触发")
		e.expect(b, "服务器的超时不应再触发")
	})
	legacyCallee := func(t *testing.T, wait time.Duration) (*callEnv, *Client, *Client) {
		e := setup(t)
		a, legacy, b := e.connect(callerID, "a1"), e.connect(calleeID, utils.DefaultDeviceID), e.connect(calleeID, "b1")
		e.send(a, calleeID, MessageTypeCallOffer, "c1", "")
		drainTypes(b)
		time.Sleep(wait)
		e.send(legacy, callerID, MessageTypeCallReject, "c1", "")
		return e, a, b
	}
	t.Run("旧版被叫到时限，另一台继续响", func(t *testing.T) {
		e, a, b := legacyCallee(t, 120*time.Millisecond)
		e.expect(a, "旧版到时限")
		e.expect(b, "旧版到时限")
		e.expectRecords("旧版到时限", 1, 0)
		e.send(b, callerID, MessageTypeCallAnswer, "c1", "")
		e.expect(a, "另一台接听", MessageTypeCallAnswer)
	})
	t.Run("只有一台旧版被叫，到时限按没人接", func(t *testing.T) {
		e := setup(t)
		a, legacy := e.connect(callerID, "a1"), e.connect(calleeID, utils.DefaultDeviceID)
		e.phones = []string{utils.DefaultDeviceID}
		e.send(a, calleeID, MessageTypeCallOffer, "c1", "")
		time.Sleep(120 * time.Millisecond)
		e.send(legacy, callerID, MessageTypeCallReject, "c1", "")
		if m := <-a.send; m.Type != MessageTypeCallBusy || m.Metadata["reason"] != "offline" {
			t.Fatalf("主叫收到的不对: %+v", m)
		}
		e.expectRecords("没人接", 0, 0)
	})
	t.Run("重新投递后按新的一次算", func(t *testing.T) {
		e := setup(t)
		a, legacy := e.connect(callerID, "a1"), e.connect(calleeID, utils.DefaultDeviceID)
		b := e.connect(calleeID, "b1")
		e.send(a, calleeID, MessageTypeCallOffer, "c1", "")
		e.expect(legacy, "来电", MessageTypeCallOffer)
		drainTypes(b)
		time.Sleep(120 * time.Millisecond)
		// 还没回振铃就重启了，它的 30 秒从这里重新开始，这时拒接是用户按的
		legacy = e.connect(calleeID, utils.DefaultDeviceID)
		e.expect(legacy, "补投", MessageTypeCallOffer)
		e.send(legacy, callerID, MessageTypeCallReject, "c1", "")
		e.expect(a, "手动拒接", MessageTypeCallReject)
		e.expectElsewhere(b, callElsewhereRejected)
	})
	t.Run("旧版回过振铃后重连不补投", func(t *testing.T) {
		e := setup(t)
		a, legacy := e.connect(callerID, "a1"), e.connect(calleeID, utils.DefaultDeviceID)
		e.send(a, calleeID, MessageTypeCallOffer, "c1", "")
		e.expect(legacy, "来电", MessageTypeCallOffer)
		e.send(legacy, callerID, MessageTypeCallRinging, "c1", "")
		legacy = e.connect(calleeID, utils.DefaultDeviceID)
		e.expect(legacy, "旧版不去重，再投会回忙线")
		e.send(a, calleeID, MessageTypeCallHangup, "c1", "")
		e.expect(legacy, "挂断仍要收到", MessageTypeCallHangup)
	})
	t.Run("旧版被叫手动拒接", func(t *testing.T) {
		e, a, b := legacyCallee(t, 0)
		e.expect(a, "拒接", MessageTypeCallReject)
		e.expectElsewhere(b, callElsewhereRejected)
	})
}

// 响铃的每个结束出口恰好发一次「结束」推送，之后的信令不再触发
func TestCall_EndedPush(t *testing.T) {
	for name, tc := range map[string]struct {
		end  func(e *callEnv, a1, b1, b2 *Client)
		want []string
	}{
		"接听":      {func(e *callEnv, _, b1, _ *Client) { e.send(b1, callerID, MessageTypeCallAnswer, "c1", "") }, []string{"end c1 answered b1"}},
		"手动拒接":    {func(e *callEnv, _, b1, _ *Client) { e.send(b1, callerID, MessageTypeCallReject, "c1", "") }, []string{"end c1 rejected b1"}},
		"超时":      {func(e *callEnv, _, _, _ *Client) { e.h.expireRinging(e.h.calls.ringing[calleeID]) }, []string{"end c1 timeout"}},
		"主叫挂断":    {func(e *callEnv, a1, _, _ *Client) { e.send(a1, calleeID, MessageTypeCallHangup, "c1", "") }, []string{"end c1 cancelled"}},
		"主叫重拨":    {func(e *callEnv, a1, _, _ *Client) { e.send(a1, calleeID, MessageTypeCallOffer, "c2", "") }, []string{"end c1 cancelled", "call c2"}},
		"被叫账号删除":  {func(e *callEnv, _, _, _ *Client) { e.h.DisconnectUser(calleeID, "") }, []string{"end c1 cancelled"}},
		"主叫设备被移除": {func(e *callEnv, _, _, _ *Client) { e.h.DisconnectDevice(callerID, "a1") }, []string{"end c1 cancelled"}},
		"全部自动回绝": {func(e *callEnv, _, b1, b2 *Client) {
			e.send(b1, callerID, MessageTypeCallBusy, "c1", "")
			e.send(b2, callerID, MessageTypeCallBusy, "c1", "")
		}, []string{"end c1 cancelled"}},
	} {
		t.Run(name, func(t *testing.T) {
			e := newCallEnv(t)
			a1, _, b1, b2 := e.ring()
			if got := e.pushLog(); !slices.Equal(got, []string{"call c1"}) {
				t.Fatalf("响铃时: %v", got)
			}
			tc.end(e, a1, b1, b2)
			if got := e.pushLog(); !slices.Equal(got, tc.want) {
				t.Errorf("got %v, want %v", got, tc.want)
			}
			e.send(b2, callerID, MessageTypeCallAnswer, "c1", "")
			e.send(b1, callerID, MessageTypeCallHangup, "c1", "")
			if got := e.pushLog(); len(got) != 0 {
				t.Errorf("结束后又发了 %v", got)
			}
		})
	}

	t.Run("一台回绝、重复 offer、关闭服务都不算结束", func(t *testing.T) {
		e := newCallEnv(t)
		a1, _, b1, _ := e.ring()
		e.pushCount()
		e.send(b1, callerID, MessageTypeCallBusy, "c1", "")
		e.send(a1, calleeID, MessageTypeCallOffer, "c1", "")
		e.h.stopAllCalls()
		if got := e.pushLog(); !slices.Equal(got, []string{"call c1"}) {
			t.Errorf("got %v", got)
		}
	})
}

// 来电推送还没发完就结束：「结束」排在它后面；没发出去过的不发「结束」
func TestCall_EndedPushOrder(t *testing.T) {
	e := newCallEnv(t)
	record := sendCallPush
	entered, release := make(chan struct{}), make(chan struct{})
	sendCallPush = func(h *Hub, call push.IncomingCall) []push.CallTarget {
		if call.CallID == "c1" {
			close(entered)
			<-release
		}
		return record(h, call)
	}
	a1 := e.connect(callerID, "a1")
	e.send(a1, calleeID, MessageTypeCallOffer, "c1", "")
	<-entered
	e.send(a1, calleeID, MessageTypeCallOffer, "c2", "") // c2 一直排队，轮到时已经挂断
	e.send(a1, calleeID, MessageTypeCallHangup, "c2", "")
	e.send(a1, calleeID, MessageTypeCallOffer, "c3", "")
	time.Sleep(50 * time.Millisecond) // 没有排队的话，后面几条这时已经发出去了
	close(release)
	if got, want := e.pushLog(), []string{"call c1", "end c1 cancelled", "call c3"}; !slices.Equal(got, want) {
		t.Errorf("got %v, want %v", got, want)
	}
}

// 挂断时对方正好断线：连回来就补发，对方不用等到自己超时
func TestCall_HangupReachesReconnected(t *testing.T) {
	expectKept := func(e *callEnv, c *Client, from int64, callID string) {
		e.Helper()
		select {
		case m := <-c.send:
			if m.Type != MessageTypeCallHangup || m.FromUserID != from || m.ToUserID != c.userID || m.Metadata["call_id"] != callID {
				e.Fatalf("%s 收到的不对: %+v", c.deviceID, m)
			}
		default:
			e.Fatalf("%s 没有收到挂断", c.deviceID)
		}
		e.expect(c, "多余的信令")
	}
	setup := func(t *testing.T) (*callEnv, *Client, *Client) {
		e := newCallEnv(t)
		a1, _, b1, _ := e.answered()
		return e, a1, b1
	}
	t.Run("已经断线", func(t *testing.T) {
		e, a1, b1 := setup(t)
		e.disconnect(b1)
		e.send(a1, calleeID, MessageTypeCallHangup, "c1", "")
		e.expectRecords("挂断后", 0, 0)
		expectKept(e, e.connect(calleeID, "b1"), callerID, "c1")
	})
	t.Run("被叫挂断，主叫断线", func(t *testing.T) {
		e, a1, b1 := setup(t)
		e.disconnect(a1)
		e.send(b1, callerID, MessageTypeCallHangup, "c1", "")
		expectKept(e, e.connect(callerID, "a1"), calleeID, "c1")
	})
	t.Run("服务器还不知道连接断了", func(t *testing.T) {
		e, a1, _ := setup(t)
		e.send(a1, calleeID, MessageTypeCallHangup, "c1", "")
		expectKept(e, e.connect(calleeID, "b1"), callerID, "c1")
	})
	t.Run("服务器重启过，没有通话记录", func(t *testing.T) {
		e := newCallEnv(t)
		a1 := e.connect(callerID, "a1")
		e.send(a1, calleeID, MessageTypeCallHangup, "c1", "")
		expectKept(e, e.connect(calleeID, "b1"), callerID, "c1")
		e.expect(e.connect(thirdID, "x1"), "和别人无关")
	})
	t.Run("连回来之前又打来一通：先结束旧的", func(t *testing.T) {
		e, a1, b1 := setup(t)
		e.disconnect(b1)
		e.send(a1, calleeID, MessageTypeCallHangup, "c1", "")
		e.send(a1, calleeID, MessageTypeCallOffer, "c2", "")
		e.expect(e.connect(calleeID, "b1"), "重连", MessageTypeCallHangup, MessageTypeCallOffer)
	})
	t.Run("过期、没有 call_id、不是通话双方的不补发", func(t *testing.T) {
		e, a1, b1 := setup(t)
		e.disconnect(b1)
		a2 := e.connect(callerID, "a2")
		e.send(a2, calleeID, MessageTypeCallHangup, "c1", "")
		e.expect(e.connect(calleeID, "b1"), "主叫的另一台挂断不算")
		e.h.calls.hangupKeep = time.Millisecond
		e.send(a1, calleeID, MessageTypeCallHangup, "c1", "")
		time.Sleep(10 * time.Millisecond)
		e.expect(e.connect(calleeID, "b1"), "过期")
		e.h.calls.hangupKeep = time.Minute
		e.send(a1, calleeID, MessageTypeCallHangup, "", "")
		e.expect(e.connect(calleeID, "b2"), "没有 call_id")
	})
	t.Run("条数有上限", func(t *testing.T) {
		e := newCallEnv(t)
		a1 := e.connect(callerID, "a1")
		for i := range maxKeptHangups + 10 {
			e.send(a1, int64(100+i), MessageTypeCallHangup, "c1", "")
		}
		if n := len(e.h.calls.hangups); n != maxKeptHangups {
			t.Errorf("留了 %d 条", n)
		}
	})
}
