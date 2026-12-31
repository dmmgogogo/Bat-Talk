// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package websocket

import (
	"fmt"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/beego/beego/v2/core/logs"

	"secure-chat/models/auth"
	"secure-chat/models/social"
	"secure-chat/services/push"
	"secure-chat/services/ratelimit"
	"secure-chat/utils"
)

// 多设备来电，规格见 docs/multi-device-implementation.md 第 7 节。
// 服务器只看信令类型和 metadata 里的 call_id、reason，不解析信令内容。
//
// 锁：通话记录全部由 callRegistry.mu 保护，加锁顺序固定为 calls.mu → clientsMu（读）→ Client.mu，
// 持有后两把锁时不能再取 calls.mu。发信令只是放进连接的发送通道，在 calls.mu 内完成：
// 放到锁外的话，「已在其他设备接听」可能抢在补投的 offer 之前到达，那台设备会一直响。
// 查库和推送必须在锁外做，回来后重新确认记录还在。推送经 enqueuePush 放到后台，不耽误信令。

const (
	callRingTimeout   = 45 * time.Second // 响铃多久没人接算超时。留出推送唤醒手机和冷启动的时间
	legacyRingTimeout = 30 * time.Second // 旧版客户端自己的响铃时限
	callResumeTimeout = 60 * time.Second // 通话中的设备断线后，等它重连多久
	callMaxDuration   = 4 * time.Hour    // 已接听记录最多保留多久

	// 挂断留多久，等断线的对方连回来补发。通话中断线的客户端等不到恢复，也是在这个时间内自己结束
	callHangupKeep  = 60 * time.Second
	maxKeptHangups  = 4096 // 最多留多少条，防止有人对大量用户发挂断占内存
	maxCallIDLength = 64

	// 主叫每分钟最多发起多少次，超过按忙线回。每次来电都会给被叫的全部手机发推送
	callOffersPerCallee = 6
	callOffersPerCaller = 20
)

// call_handled_elsewhere 的 metadata.reason
const (
	callElsewhereAnswered = "answered"
	callElsewhereRejected = "rejected"
	callElsewhereTimeout  = "timeout"
)

// callHangupRevoked 服务器替被踢下线的设备发 call_hangup 时的 metadata.reason，用户自己挂断的没有。
// 客户端不看它，只用来区分来源
const callHangupRevoked = "offline"

// callCalleeOffline 被叫没有设备在线时，服务器代发的 call_ringing 里值为 1 的 metadata 键。
// 之后有设备真的响铃，转发的那条没有这一项
const callCalleeOffline = "callee_offline"

// callSession 一通电话。answeredBy 为空时在 ringing 表里，否则在 answered 表里。
type callSession struct {
	callerID, calleeID int64
	callerDevice       string            // 发出 offer 的那台
	callID             string            // offer 的 metadata.call_id，旧版客户端可能没有
	offer              *WebSocketMessage // 只在响铃期间保留

	delivered   map[string]*Client   // 已向它投递过 offer 的被叫设备，值是当时的连接
	deliveredAt map[string]time.Time // 最近一次向它投递的时刻
	confirmed   map[string]bool      // 回过振铃的被叫设备
	declined    map[string]bool      // 自动回绝的被叫设备
	lastDecline *WebSocketMessage    // 最后一条自动回绝

	ringUntil time.Time   // 响铃到期的时刻
	pushed    *pushedCall // 已经发出的来电推送，没发过是 nil。只在 enqueuePush 的任务里读写，靠排队保证先后，不受 mu 保护

	answeredBy string // 接听的那台

	timer       *time.Timer // 响铃时是响铃超时，接听后是最长保留时间
	callerGrace *time.Timer // 接听后 callerDevice 断线的宽限，nil 表示没有断线
	calleeGrace *time.Timer // 接听后 answeredBy 断线的宽限
}

// pushedCall 发出的来电推送，以及来电结束时要通知的手机
type pushedCall struct {
	call    push.IncomingCall
	targets []push.CallTarget
}

func (s *callSession) stopTimers() {
	for _, t := range []*time.Timer{s.timer, s.callerGrace, s.calleeGrace} {
		if t != nil {
			t.Stop()
		}
	}
	s.callerGrace, s.calleeGrace = nil, nil
}

// involves 已接听的通话里，这台设备是不是正在通话的两台之一
func (s *callSession) involves(userID int64, deviceID string) bool {
	return (userID == s.callerID && deviceID == s.callerDevice) ||
		(userID == s.calleeID && deviceID == s.answeredBy)
}

func (s *callSession) pair() callPair { return newCallPair(s.callerID, s.calleeID) }

// callPair 通话双方，与谁是主叫无关
type callPair struct{ low, high int64 }

func newCallPair(a, b int64) callPair {
	return callPair{min(a, b), max(a, b)}
}

type callRegistry struct {
	mu       sync.Mutex
	ringing  map[int64]*callSession      // 被叫 → 响铃中的来电，每个被叫最多一条
	answered map[callPair][]*callSession // 已接听的通话。同一对账号可以用不同的设备同时有几通

	hangups map[hangupKey]keptHangup // 最近的挂断，见 keepHangup

	pushTail map[int64]chan struct{} // 被叫 → 排在最后的那条推送，发完时关闭

	offersPerCallee, offersPerCaller *ratelimit.Limiter

	// 时限只在测试里改短
	ringTimeout, legacyRingTimeout, resumeTimeout, maxDuration, hangupKeep time.Duration
}

type hangupKey struct{ toUserID, fromUserID int64 }

type keptHangup struct {
	callID string
	until  time.Time
}

func newCallRegistry() *callRegistry {
	return &callRegistry{
		ringing:           make(map[int64]*callSession),
		answered:          make(map[callPair][]*callSession),
		hangups:           make(map[hangupKey]keptHangup),
		pushTail:          make(map[int64]chan struct{}),
		offersPerCallee:   ratelimit.New(callOffersPerCallee, time.Minute),
		offersPerCaller:   ratelimit.New(callOffersPerCaller, time.Minute),
		ringTimeout:       callRingTimeout,
		legacyRingTimeout: legacyRingTimeout,
		resumeTimeout:     callResumeTimeout,
		maxDuration:       callMaxDuration,
		hangupKeep:        callHangupKeep,
	}
}

// enqueuePush 在后台执行 send，同一被叫的按入队顺序一条接一条：「结束」不能抢在「来电」前面到，
// 重拨的新来电也要等旧的先结束，否则手机会把它当成响铃中的第二通忽略掉。
// 前一条没发完就一直等，它的每次请求都有超时。调用方持有 mu，send 执行时不持有。
func (r *callRegistry) enqueuePush(calleeID int64, send func()) {
	previous := r.pushTail[calleeID]
	done := make(chan struct{})
	r.pushTail[calleeID] = done
	utils.SafeGo("Hub.callPush", func() {
		defer func() {
			close(done)
			r.mu.Lock()
			defer r.mu.Unlock()
			if r.pushTail[calleeID] == done {
				delete(r.pushTail, calleeID)
			}
		}()
		if previous != nil {
			<-previous
		}
		send()
	})
}

// keepHangup 记住一条挂断，对方的设备在 callHangupKeep 内连上时再发一次，否则断线的那台会停在通话里。
// 不看刚才有没有发出去：对方断网时，服务器要过一会儿才知道那条连接已经不通。
// 重复收到没有影响：客户端只认自己正在进行的那通的 call_id，没有 call_id 的分不清是哪通，不记。
// 调用方持有 mu。
func (r *callRegistry) keepHangup(msg *WebSocketMessage) {
	callID := callMetadata(msg, "call_id")
	if msg.Type != MessageTypeCallHangup || callID == "" || len(callID) > maxCallIDLength {
		return
	}
	now := time.Now()
	key := hangupKey{msg.ToUserID, msg.FromUserID}
	if _, ok := r.hangups[key]; !ok && len(r.hangups) >= maxKeptHangups {
		r.dropExpiredHangups(now)
		if len(r.hangups) >= maxKeptHangups {
			return
		}
	}
	r.hangups[key] = keptHangup{callID, now.Add(r.hangupKeep)}
}

func (r *callRegistry) dropExpiredHangups(now time.Time) {
	for key, kept := range r.hangups {
		if now.After(kept.until) {
			delete(r.hangups, key)
		}
	}
}

// resendHangups 把留着的挂断发给刚连上的设备。不知道是哪台在通话（服务重启过就没有记录了），
// 所以每台都发，到期才删。调用方持有 mu。
func (r *callRegistry) resendHangups(client *Client) {
	r.dropExpiredHangups(time.Now())
	for key, kept := range r.hangups {
		if key.toUserID == client.userID {
			msg := serverCallSignal(MessageTypeCallHangup, key.toUserID, kept.callID, "")
			msg.FromUserID = key.fromUserID
			client.Send(msg)
		}
	}
}

func (r *callRegistry) isRinging(s *callSession) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.ringing[s.calleeID] == s
}

// allowOffer 发起频率是否在上限内
func (r *callRegistry) allowOffer(callerID, calleeID int64) bool {
	return r.offersPerCallee.Allow(fmt.Sprintf("%d:%d", callerID, calleeID)) &&
		r.offersPerCaller.Allow(strconv.FormatInt(callerID, 10))
}

// remove 删除记录并停掉它的全部定时器，返回记录此前是否还在。调用方持有 mu。
func (r *callRegistry) remove(s *callSession) bool {
	if r.ringing[s.calleeID] == s {
		delete(r.ringing, s.calleeID)
	} else {
		calls := r.answered[s.pair()]
		i := slices.Index(calls, s)
		if i < 0 {
			return false
		}
		if len(calls) == 1 {
			delete(r.answered, s.pair())
		} else {
			r.answered[s.pair()] = slices.Delete(calls, i, i+1)
		}
	}
	s.stopTimers()
	return true
}

// find 找出一条信令属于哪通电话，没有返回 nil。调用方持有 mu。
//
// 双方可能同时互相呼叫，或通话中又有另一台设备打来，同一对账号因此可能有几条记录。
// 按 call_id 区分；信令或记录里没有 call_id 的（旧版客户端、自动回的忙线）不比，看设备是否相关。
func (r *callRegistry) find(c *Client, msg *WebSocketMessage) *callSession {
	var incoming, outgoing *callSession // 以发送方为被叫、为主叫的响铃记录
	if s := r.ringing[c.userID]; s != nil && s.callerID == msg.ToUserID {
		incoming = s
	}
	if s := r.ringing[msg.ToUserID]; s != nil && s.callerID == c.userID {
		outgoing = s
	}
	answered := r.answered[newCallPair(c.userID, msg.ToUserID)]

	// 分数相同时取排在前面的
	candidates := append(slices.Clone(answered), outgoing, incoming)
	switch msg.Type {
	case MessageTypeCallRinging, MessageTypeCallBusy, MessageTypeCallReject, MessageTypeCallAnswer:
		// 只有被叫会发这几种
		candidates = []*callSession{incoming}
		for _, s := range answered {
			if s.calleeID == c.userID {
				candidates = append(candidates, s)
			}
		}
	}

	id := callMetadata(msg, "call_id")
	var best *callSession
	bestScore := -1
	for _, s := range candidates {
		if s == nil || (id != "" && s.callID != "" && id != s.callID) {
			continue
		}
		score := 0
		if id != "" && id == s.callID {
			score += 2
		}
		if s.involves(c.userID, c.deviceID) || (s == incoming && s.delivered[c.deviceID] != nil) {
			score++
		}
		if score > bestScore {
			best, bestScore = s, score
		}
	}
	return best
}

// callMetadata 取 metadata 里的字符串，没有或不是字符串返回空串
func callMetadata(msg *WebSocketMessage, key string) string {
	v, _ := msg.Metadata[key].(string)
	return strings.TrimSpace(v)
}

// phoneDeviceIDs 这通来电能推送到的被叫手机的设备号，旧版行算 default-device。测试缝，用途同 isBlocked。
// 没给通知权限的 iPhone 只有 voip_token，要这通来电真的会给它发 VoIP 推送才算（开关、好友关系）。
var phoneDeviceIDs = func(h *Hub, s *callSession) ([]string, error) {
	devices, err := auth.GetUserDevices(s.calleeID)
	if err != nil {
		return nil, err
	}
	var ids []string
	for _, d := range devices {
		if d.DeviceType != push.DeviceTypeIOS && d.DeviceType != push.DeviceTypeAndroid {
			continue
		}
		if d.PushToken == "" && (d.VoIPToken == "" || !h.willPushVoIP(d, s)) {
			continue
		}
		if d.InstallID == nil {
			ids = append(ids, utils.DefaultDeviceID)
		} else {
			ids = append(ids, *d.InstallID)
		}
	}
	return ids, nil
}

func (h *Hub) willPushVoIP(d *auth.Device, s *callSession) bool {
	if !callPushEnabled(h) {
		return false
	}
	_, isFriend := describeCaller(s.calleeID, s.callerID)
	return h.pushManager.WillPushVoIP(d, push.IncomingCall{CallID: s.callID, IsFriend: isFriend})
}

// callPushEnabled 推送服务是否启用。测试缝，用途同 isBlocked。
var callPushEnabled = func(h *Hub) bool { return h.pushManager != nil && h.pushManager.IsEnabled() }

// describeCaller 来电推送要用的主叫名字，以及是不是被叫的好友。测试缝，用途同 isBlocked。
var describeCaller = func(calleeID, callerID int64) (name string, isFriend bool) {
	name, err := social.GetUsernameByID(callerID)
	if err != nil || name == "" {
		name = "新联系人"
	}
	return name, social.IsFriend(calleeID, callerID)
}

// sendCallPush 给被叫全部在用的手机推送来电，不看是否在线：连接在线不代表手机在前台。测试缝，用途同 isBlocked。
var sendCallPush = func(h *Hub, call push.IncomingCall) []push.CallTarget {
	targets, err := h.pushManager.SendCallPush(call)
	if err != nil {
		logs.Warn("[WebSocket Hub] 来电推送失败: from=%d, to=%d, error=%v", call.CallerID, call.CalleeID, err)
	}
	return targets
}

// pushIncoming 推送来电。轮到它发时已经不在响铃的不发：主叫连续快速重拨，只有最后一通会推。
// 主叫看到的状态不因推送改变，要等真有设备回振铃。调用方持有 calls.mu。
func (h *Hub) pushIncoming(s *callSession) {
	if !callPushEnabled(h) {
		return
	}
	r := h.calls
	r.enqueuePush(s.calleeID, func() {
		if !r.isRinging(s) {
			return
		}
		name, isFriend := describeCaller(s.calleeID, s.callerID)
		// 查库期间可能已经挂断，再晚一步就会让手机白响
		if !r.isRinging(s) {
			return
		}
		call := push.IncomingCall{
			CalleeID: s.calleeID, CallerID: s.callerID, CallerName: name,
			CallID: s.callID, RingUntil: s.ringUntil, IsFriend: isFriend,
		}
		s.pushed = &pushedCall{call, sendCallPush(h, call)}
	})
}

// sendCallEnded 让来电推送叫响的手机停下来。测试缝，用途同 isBlocked。
var sendCallEnded = func(h *Hub, p *pushedCall, exceptDevice, reason string) {
	h.pushManager.SendCallEnded(p.call, p.targets, exceptDevice, reason)
}

// pushEnded 响铃结束，每个让记录离开响铃表的地方都要调（关闭服务除外）。来电推送没发出去过的不发。
// exceptDevice 是接听或手动拒接的那台，没有传空串。调用方持有 calls.mu。
func (h *Hub) pushEnded(s *callSession, exceptDevice, reason string) {
	if !callPushEnabled(h) {
		return
	}
	h.calls.enqueuePush(s.calleeID, func() {
		if s.pushed != nil {
			sendCallEnded(h, s.pushed, exceptDevice, reason)
		}
	})
}

// handleCallSignal 处理 WebRTC 通话信令
func (h *Hub) handleCallSignal(client *Client, msg *WebSocketMessage) {
	if msg.ToUserID == 0 || msg.ToUserID == client.userID {
		client.SendError("invalid call signal: missing or invalid to_user_id")
		return
	}
	if !client.callCapable {
		logs.Warn("[WebSocket Hub] 忽略不支持通话的连接发来的信令: type=%s, user=%d", msg.Type, client.userID)
		return
	}
	if msg.Type == MessageTypeCallOffer {
		h.handleCallOffer(client, msg)
		return
	}

	handled, declined := h.routeCallSignal(client, msg)
	if declined != nil {
		h.finishIfAllDeclined(declined)
	}
	if !handled {
		h.forwardCallSignal(client, msg)
	}
}

func (h *Hub) handleCallOffer(client *Client, msg *WebSocketMessage) {
	// 接收方已屏蔽发起方：来电不转发、不建记录、不推送，按忙线回给发起方（与消息通道的屏蔽口径一致）。
	// 只拦 call_offer：通话由它发起。其余信令属于一通已经建立的通话——
	// 屏蔽方主动打给被屏蔽方时，对方回来的 answer / ICE 不能在这里被拦掉。
	// 回的内容与下面真的忙线相同，发起方分辨不出自己被屏蔽。发起太频繁也按忙线回。
	if !h.calls.allowOffer(client.userID, msg.ToUserID) || isBlocked(msg.ToUserID, client.userID) || !h.startRinging(client, msg) {
		client.Send(serverCallSignal(MessageTypeCallBusy, client.userID, callMetadata(msg, "call_id"), ""))
	}
}

// startRinging 建响铃记录、投递 offer 并推送。被叫正在为另一个人响铃时返回 false。
func (h *Hub) startRinging(client *Client, msg *WebSocketMessage) bool {
	r := h.calls
	r.mu.Lock()
	defer r.mu.Unlock()

	s := &callSession{
		callerID:     client.userID,
		calleeID:     msg.ToUserID,
		callerDevice: client.deviceID,
		callID:       callMetadata(msg, "call_id"),
		offer:        msg,
		delivered:    make(map[string]*Client),
		deliveredAt:  make(map[string]time.Time),
		confirmed:    make(map[string]bool),
		declined:     make(map[string]bool),
		ringUntil:    time.Now().Add(r.ringTimeout),
	}
	if old := r.ringing[s.calleeID]; old != nil {
		if old.callerID != s.callerID {
			return false
		}
		if old.callID != "" && old.callID == s.callID {
			// 同一通重复发来：只投给还没收到的设备，不重新计时，也不再推送
			old.callerDevice, old.offer = client.deviceID, msg
			h.deliverToCallees(old, client)
			return true
		}
		r.remove(old)
		h.pushEnded(old, "", push.CallEndCancelled)
		// 主叫没挂断就重拨（应用重启、换了一台设备）：旧记录一删就没人通知这些设备停止响铃了，
		// 它们还会因为正在响铃而给新的来电回忙线
		if old.callID != "" && s.callID != "" && old.callID != s.callID {
			hangup := serverCallSignal(MessageTypeCallHangup, old.calleeID, old.callID, "")
			hangup.FromUserID = old.callerID
			h.sendToCallees(old, hangup)
		}
	}

	r.ringing[s.calleeID] = s
	s.timer = callTimer("Hub.expireRinging", r.ringTimeout, func() { h.expireRinging(s) })
	h.deliverToCallees(s, client)
	h.pushIncoming(s)
	logs.Info("[WebSocket Hub] 来电响铃: from=%d, to=%d, delivered=%d", s.callerID, s.calleeID, len(s.delivered))
	return true
}

// deliverToCallees 把 offer 投给被叫在线、还要投的设备。调用方持有 calls.mu。
func (h *Hub) deliverToCallees(s *callSession, caller *Client) {
	for _, c := range h.callClients(s.calleeID) {
		if s.needsOffer(c) {
			s.deliverOffer(c)
		}
	}

	// 没有设备在线：告诉发起方正在响铃，等推送把手机唤醒。
	// 带上标记，客户端才不会显示成对方已经在响；旧版客户端不认识，照旧显示
	if len(s.delivered) == 0 {
		ringing := serverCallSignal(MessageTypeCallRinging, s.callerID, s.callID, "")
		if ringing.Metadata == nil {
			ringing.Metadata = map[string]interface{}{}
		}
		ringing.Metadata[callCalleeOffline] = 1
		caller.Send(ringing)
	}
}

// needsOffer 要不要给这条连接投 offer：同一条连接只投一次，回绝过的不投。
// 新版回过振铃的换了连接也要投：进程可能在那之后被杀，又被推送唤醒成新进程；同一进程收到重复的会按 call_id 去重。
// 旧版不去重，响铃中再收到会回忙线，所以它回过振铃就不再投。
func (s *callSession) needsOffer(c *Client) bool {
	if s.declined[c.deviceID] || s.delivered[c.deviceID] == c {
		return false
	}
	return c.deviceID != utils.DefaultDeviceID || !s.confirmed[c.deviceID]
}

func (s *callSession) deliverOffer(c *Client) {
	if c.Send(s.offer) {
		s.delivered[c.deviceID] = c
		s.deliveredAt[c.deviceID] = time.Now()
	}
}

// routeCallSignal 按通话记录转发 offer 以外的信令。没有对应的记录时 handled 为 false。
// 自动回绝的，declined 返回所属的通话，由调用方在锁外判断是不是都回绝了。
func (h *Hub) routeCallSignal(client *Client, msg *WebSocketMessage) (handled bool, declined *callSession) {
	r := h.calls
	r.mu.Lock()
	defer r.mu.Unlock()

	s := r.find(client, msg)
	if s == nil {
		return false, nil
	}
	switch {
	case s.answeredBy != "":
		h.routeAnswered(s, client, msg)
	case client.userID == s.callerID:
		// 主叫的其他设备不参与这通电话
		if client.deviceID != s.callerDevice {
			break
		}
		switch msg.Type {
		case MessageTypeCallICE:
			h.sendToCallees(s, msg)
		case MessageTypeCallHangup:
			h.sendToCallees(s, msg)
			r.keepHangup(msg)
			r.remove(s)
			h.pushEnded(s, "", push.CallEndCancelled)
		}
	default:
		if h.routeFromRingingCallee(s, client, msg) {
			return true, s
		}
	}
	return true, nil
}

// routeFromRingingCallee 响铃期间被叫设备发来的信令。返回 true 表示这台自动回绝了。
func (h *Hub) routeFromRingingCallee(s *callSession, client *Client, msg *WebSocketMessage) bool {
	switch msg.Type {
	case MessageTypeCallICE:
		h.sendToCallDevice(s.callerID, s.callerDevice, msg)
	case MessageTypeCallRinging:
		s.confirmed[client.deviceID] = true
		h.sendToCallDevice(s.callerID, s.callerDevice, msg)
	case MessageTypeCallAnswer:
		h.answerCall(s, client, msg)
	case MessageTypeCallBusy, MessageTypeCallReject, MessageTypeCallHangup:
		if msg.Type == MessageTypeCallReject && callMetadata(msg, "reason") == "" && h.legacyRingExpired(s, client.deviceID) {
			// 没人接，不是拒接：告诉主叫的内容和服务器自己超时一样
			msg = serverCallSignal(MessageTypeCallBusy, s.callerID, s.callID, "offline")
		}
		if msg.Type == MessageTypeCallBusy ||
			(msg.Type == MessageTypeCallReject && callMetadata(msg, "reason") != "") {
			// 单台设备的自动回复，其他设备继续响
			s.declined[client.deviceID] = true
			s.lastDecline = msg
			return true
		}
		// 用户手动拒接
		h.sendToCallDevice(s.callerID, s.callerDevice, msg)
		h.notifyHandledElsewhere(s, client.deviceID, callElsewhereRejected)
		h.calls.remove(s)
		h.pushEnded(s, client.deviceID, push.CallEndRejected)
	}
	return false
}

// legacyRingExpired 旧版客户端响满自己的 30 秒也发不带原因的 call_reject，和手动拒接一样。
// 到了它的时限就当成没人接：只算这一台不响了，其他设备继续响满服务器的时限。
func (h *Hub) legacyRingExpired(s *callSession, deviceID string) bool {
	at := s.deliveredAt[deviceID]
	return deviceID == utils.DefaultDeviceID && !at.IsZero() && time.Since(at) >= h.calls.legacyRingTimeout
}

// answerCall 第一台接听的设备：记录移到已接听表，其他设备停止响铃
func (h *Hub) answerCall(s *callSession, client *Client, msg *WebSocketMessage) {
	r := h.calls
	r.remove(s)
	h.pushEnded(s, client.deviceID, push.CallEndAnswered)
	s.answeredBy = client.deviceID
	// 一台设备同时只能通一个话：这两台之间或其中一台的旧记录是没正常挂断留下的，换掉。
	// 双方用别的设备进行中的通话不受影响
	for _, old := range slices.Clone(r.answered[s.pair()]) {
		if old.involves(s.callerID, s.callerDevice) || old.involves(s.calleeID, s.answeredBy) {
			r.remove(old)
		}
	}
	r.answered[s.pair()] = append(r.answered[s.pair()], s)
	s.timer = callTimer("Hub.dropAnsweredCall", r.maxDuration, func() { h.dropAnsweredCall(s) })

	h.sendToCallDevice(s.callerID, s.callerDevice, msg)
	h.notifyHandledElsewhere(s, client.deviceID, callElsewhereAnswered)
	s.offer, s.lastDecline, s.delivered, s.deliveredAt, s.confirmed, s.declined = nil, nil, nil, nil, nil, nil

	// 响铃期间就断线的不会再有断线事件，在这里补上宽限
	h.startGraceIfGone(s, s.callerID, s.callerDevice)
	h.startGraceIfGone(s, s.calleeID, s.answeredBy)
}

// routeAnswered 接听后只在通话的两台设备之间转发
func (h *Hub) routeAnswered(s *callSession, client *Client, msg *WebSocketMessage) {
	if !s.involves(client.userID, client.deviceID) {
		if msg.Type == MessageTypeCallAnswer {
			client.Send(handledElsewhereMessage(s, client.deviceID, callElsewhereAnswered))
		}
		return
	}
	switch msg.Type {
	case MessageTypeCallICE, MessageTypeCallSAS, MessageTypeCallHangup:
		if client.userID == s.callerID {
			h.sendToCallDevice(s.calleeID, s.answeredBy, msg)
		} else {
			h.sendToCallDevice(s.callerID, s.callerDevice, msg)
		}
		if msg.Type == MessageTypeCallHangup {
			h.calls.keepHangup(msg)
			h.calls.remove(s)
		}
	}
}

// finishIfAllDeclined 被叫的设备都自动回绝了，才把最后一条转给主叫并结束，否则等其他设备或到期。
// 要等的设备：能收到推送的手机，加上当前在线的连接。
func (h *Hub) finishIfAllDeclined(s *callSession) {
	phones, err := phoneDeviceIDs(h, s)
	if err != nil {
		// 不知道还有没有别的手机，等到期
		logs.Warn("[WebSocket Hub] 查询被叫设备失败: user=%d, error=%v", s.calleeID, err)
		return
	}

	r := h.calls
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.ringing[s.calleeID] != s {
		return
	}
	for _, id := range phones {
		if !s.declined[id] {
			return
		}
	}
	for _, c := range h.callClients(s.calleeID) {
		if !s.declined[c.deviceID] {
			return
		}
	}
	h.sendToCallDevice(s.callerID, s.callerDevice, s.lastDecline)
	r.remove(s)
	// 回绝的是应用，安卓在后台时系统通知可能还在响
	h.pushEnded(s, "", push.CallEndCancelled)
}

// forwardCallSignal 没有通话记录（已过期，或服务重启过）：转给对方全部支持通话的连接，不在线就丢弃，挂断除外
func (h *Hub) forwardCallSignal(client *Client, msg *WebSocketMessage) {
	h.calls.mu.Lock()
	h.calls.keepHangup(msg)
	h.calls.mu.Unlock()
	recipients := h.callClients(msg.ToUserID)
	sent := false
	for _, c := range recipients {
		if c.Send(msg) {
			sent = true
		}
	}
	if len(recipients) > 0 && !sent {
		client.Send(serverCallSignal(MessageTypeCallBusy, client.userID, callMetadata(msg, "call_id"), ""))
	}
}

// expireRinging 响铃超时
func (h *Hub) expireRinging(s *callSession) {
	r := h.calls
	r.mu.Lock()
	defer r.mu.Unlock()
	// 定时器触发后可能在等锁期间被接听、挂断或替换
	if r.ringing[s.calleeID] != s {
		return
	}
	r.remove(s)
	h.sendToCallDevice(s.callerID, s.callerDevice, serverCallSignal(MessageTypeCallBusy, s.callerID, s.callID, "offline"))
	h.notifyHandledElsewhere(s, "", callElsewhereTimeout)
	h.pushEnded(s, "", push.CallEndTimeout)
	logs.Info("[WebSocket Hub] 来电超时: from=%d, to=%d", s.callerID, s.calleeID)
}

func (h *Hub) dropAnsweredCall(s *callSession) {
	h.calls.mu.Lock()
	defer h.calls.mu.Unlock()
	h.calls.remove(s)
}

// callDeviceConnected 支持通话的设备连上：补投正在响铃的来电；正在通话的取消断线宽限
func (h *Hub) callDeviceConnected(client *Client) {
	r := h.calls
	r.mu.Lock()
	defer r.mu.Unlock()

	// 先结束旧的那通，再投新的来电
	r.resendHangups(client)

	// 同一条连接已经投过的不重复投：offer 可能正好在它登记之后、走到这里之前到达
	if s := r.ringing[client.userID]; s != nil && s.needsOffer(client) {
		s.deliverOffer(client)
	}
	for _, calls := range r.answered {
		for _, s := range calls {
			if !s.involves(client.userID, client.deviceID) {
				continue
			}
			if grace := s.graceOf(client.userID); *grace != nil {
				(*grace).Stop()
				*grace = nil
			}
		}
	}
}

// callDeviceGone 设备断开，或被同设备号但不支持通话的连接替换
func (h *Hub) callDeviceGone(userID int64, deviceID string) {
	h.calls.mu.Lock()
	defer h.calls.mu.Unlock()
	for _, calls := range h.calls.answered {
		for _, s := range calls {
			if s.involves(userID, deviceID) {
				h.startGraceIfGone(s, userID, deviceID)
			}
		}
	}
}

// endRevokedCalls 设备因登录失效被踢下线后，替它挂断：通知对方并删除记录，否则对方要等媒体断线超时。
// revoked 判断 userID 名下的设备是不是被踢的。普通断线走 callDeviceGone，不能调用这里，那种通话还能恢复。
// 服务器本来就能丢弃或伪造挂断，这里没有新增它能做的事。
func (h *Hub) endRevokedCalls(userID int64, revoked func(deviceID string) bool) {
	r := h.calls
	r.mu.Lock()
	defer r.mu.Unlock()

	hangup := func(s *callSession, peerID int64) *WebSocketMessage {
		msg := serverCallSignal(MessageTypeCallHangup, peerID, s.callID, callHangupRevoked)
		// 必须有发送者：客户端会丢弃没有发送者的挂断，包括旧版
		msg.FromUserID = userID
		return msg
	}
	for _, calls := range r.answered {
		for _, s := range slices.Clone(calls) {
			switch {
			case s.callerID == userID && revoked(s.callerDevice):
				msg := hangup(s, s.calleeID)
				h.sendToCallDevice(s.calleeID, s.answeredBy, msg)
				r.keepHangup(msg)
			case s.calleeID == userID && revoked(s.answeredBy):
				msg := hangup(s, s.callerID)
				h.sendToCallDevice(s.callerID, s.callerDevice, msg)
				r.keepHangup(msg)
			default:
				continue
			}
			r.remove(s)
		}
	}
	for _, s := range r.ringing {
		if s.callerID == userID && revoked(s.callerDevice) {
			h.sendToCallees(s, hangup(s, s.calleeID))
			r.remove(s)
			h.pushEnded(s, "", push.CallEndCancelled)
		}
	}
}

// declineForRevoked 正在响铃的被叫设备被移除：只算这台不接，其他设备继续响，一台都不剩才告诉主叫。
func (h *Hub) declineForRevoked(userID int64, deviceID string) {
	r := h.calls
	r.mu.Lock()
	s := r.ringing[userID]
	if s == nil {
		r.mu.Unlock()
		return
	}
	s.declined[deviceID] = true
	if s.lastDecline == nil {
		s.lastDecline = serverCallSignal(MessageTypeCallBusy, s.callerID, s.callID, "offline")
	}
	others := false
	for id := range s.delivered {
		// 响过铃的其他设备即使暂时断线也可能回来接
		others = others || !s.declined[id]
	}
	r.mu.Unlock()
	if !others {
		h.finishIfAllDeclined(s)
	}
}

// endRingingForDeleted 被叫的账号删了，没有设备能接了
func (h *Hub) endRingingForDeleted(userID int64) {
	r := h.calls
	r.mu.Lock()
	defer r.mu.Unlock()
	if s := r.ringing[userID]; s != nil {
		h.sendToCallDevice(s.callerID, s.callerDevice, serverCallSignal(MessageTypeCallBusy, s.callerID, s.callID, "offline"))
		r.remove(s)
		h.pushEnded(s, "", push.CallEndCancelled)
	}
}

func (s *callSession) graceOf(userID int64) **time.Timer {
	if userID == s.callerID {
		return &s.callerGrace
	}
	return &s.calleeGrace
}

// startGraceIfGone 通话中的设备不在线时开始计时，到时没有重连就删除记录。调用方持有 calls.mu。
func (h *Hub) startGraceIfGone(s *callSession, userID int64, deviceID string) {
	grace := s.graceOf(userID)
	if *grace != nil || h.callClient(userID, deviceID) != nil {
		return
	}
	var t *time.Timer
	t = callTimer("Hub.callGrace", h.calls.resumeTimeout, func() {
		h.calls.mu.Lock()
		defer h.calls.mu.Unlock()
		// 等锁期间可能已经重连（宽限被取消，或又断线换了新的定时器）
		if *grace == t {
			h.calls.remove(s)
		}
	})
	*grace = t
}

func (h *Hub) stopAllCalls() {
	r := h.calls
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, s := range r.ringing {
		r.remove(s)
	}
	for _, calls := range r.answered {
		for _, s := range slices.Clone(calls) {
			r.remove(s)
		}
	}
}

func callTimer(name string, d time.Duration, fn func()) *time.Timer {
	// AfterFunc 的回调在独立 goroutine 里执行，包一层 SafeGo 保证 panic 不会拖垮进程
	return time.AfterFunc(d, func() { utils.SafeGo(name, fn) })
}

// callClients 用户当前支持通话的连接
func (h *Hub) callClients(userID int64) []*Client {
	var clients []*Client
	for _, c := range h.snapshotDevices(userID) {
		if c.callCapable {
			clients = append(clients, c)
		}
	}
	return clients
}

// callClient 某台设备当前的连接，不在线或不支持通话返回 nil
func (h *Hub) callClient(userID int64, deviceID string) *Client {
	h.clientsMu.RLock()
	defer h.clientsMu.RUnlock()
	if c := h.clients[userID][deviceID]; c != nil && c.callCapable {
		return c
	}
	return nil
}

func (h *Hub) sendToCallDevice(userID int64, deviceID string, msg *WebSocketMessage) {
	if c := h.callClient(userID, deviceID); c != nil {
		c.Send(msg)
	}
}

// sendToCallees 主叫的信令投给被叫全部已投递的设备
func (h *Hub) sendToCallees(s *callSession, msg *WebSocketMessage) {
	for deviceID := range s.delivered {
		if !s.legacyBusy(deviceID) {
			h.sendToCallDevice(s.calleeID, deviceID, msg)
		}
	}
}

// notifyHandledElsewhere 让被叫已投递的设备停止响铃，exceptDevice 除外
func (h *Hub) notifyHandledElsewhere(s *callSession, exceptDevice, reason string) {
	for deviceID := range s.delivered {
		if deviceID != exceptDevice && !s.legacyBusy(deviceID) {
			h.sendToCallDevice(s.calleeID, deviceID, handledElsewhereMessage(s, deviceID, reason))
		}
	}
}

// legacyBusy 旧版手机已经自动回绝，它可能正和别人通话。早期版本收到 call_hangup 不核对是谁、哪通，
// 会把正在进行的通话挂断，所以不再给它发这通电话的信令。
func (s *callSession) legacyBusy(deviceID string) bool {
	return deviceID == utils.DefaultDeviceID && s.declined[deviceID]
}

// handledElsewhereMessage 旧版客户端不认识 call_handled_elsewhere，改发主叫的 call_hangup
func handledElsewhereMessage(s *callSession, deviceID, reason string) *WebSocketMessage {
	msgType := MessageTypeCallHandledElsewhere
	if deviceID == utils.DefaultDeviceID {
		msgType, reason = MessageTypeCallHangup, ""
	}
	msg := serverCallSignal(msgType, s.calleeID, s.callID, reason)
	msg.FromUserID = s.callerID
	return msg
}

// serverCallSignal 服务器自己发的信令
func serverCallSignal(t MessageType, toUserID int64, callID, reason string) *WebSocketMessage {
	msg := &WebSocketMessage{Type: t, ToUserID: toUserID, Timestamp: time.Now().UnixMilli()}
	if callID != "" || reason != "" {
		msg.Metadata = map[string]interface{}{}
	}
	if callID != "" {
		msg.Metadata["call_id"] = callID
	}
	if reason != "" {
		msg.Metadata["reason"] = reason
	}
	return msg
}
