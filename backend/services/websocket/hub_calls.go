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
// 查库和推送必须在锁外做，回来后重新确认记录还在。

const (
	callRingTimeout   = 30 * time.Second // 响铃多久没人接算超时
	callResumeTimeout = 60 * time.Second // 通话中的设备断线后，等它重连多久
	callMaxDuration   = 4 * time.Hour    // 已接听记录最多保留多久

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

	delivered   map[string]*Client // 已向它投递过 offer 的被叫设备，值是当时的连接
	confirmed   map[string]bool    // 有过回应、确定收到了的被叫设备
	declined    map[string]bool    // 自动回绝的被叫设备
	lastDecline *WebSocketMessage  // 最后一条自动回绝

	answeredBy string // 接听的那台

	timer       *time.Timer // 响铃时是响铃超时，接听后是最长保留时间
	callerGrace *time.Timer // 接听后 callerDevice 断线的宽限，nil 表示没有断线
	calleeGrace *time.Timer // 接听后 answeredBy 断线的宽限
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

	offersPerCallee, offersPerCaller *ratelimit.Limiter

	// 时限只在测试里改短
	ringTimeout, resumeTimeout, maxDuration time.Duration
}

func newCallRegistry() *callRegistry {
	return &callRegistry{
		ringing:         make(map[int64]*callSession),
		answered:        make(map[callPair][]*callSession),
		offersPerCallee: ratelimit.New(callOffersPerCallee, time.Minute),
		offersPerCaller: ratelimit.New(callOffersPerCaller, time.Minute),
		ringTimeout:     callRingTimeout,
		resumeTimeout:   callResumeTimeout,
		maxDuration:     callMaxDuration,
	}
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

// phoneDeviceIDs 该用户能收到来电推送的手机的设备号，旧版行算 default-device。测试缝，用途同 isBlocked。
var phoneDeviceIDs = func(userID int64) ([]string, error) {
	devices, err := auth.GetUserDevices(userID)
	if err != nil {
		return nil, err
	}
	var ids []string
	for _, d := range devices {
		if d.PushToken == "" || (d.DeviceType != push.DeviceTypeIOS && d.DeviceType != push.DeviceTypeAndroid) {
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

// sendCallPush 给被叫全部在用的手机推送来电，不看是否在线：连接在线不代表手机在前台。测试缝，用途同 isBlocked。
var sendCallPush = func(h *Hub, calleeID, callerID int64) {
	if h.pushManager == nil || !h.pushManager.IsEnabled() {
		return
	}
	utils.SafeGo("Hub.SendCallNotification", func() {
		callerName, err := social.GetUsernameByID(callerID)
		if err != nil || callerName == "" {
			callerName = "新联系人"
		}
		h.pushManager.SendCallNotification(calleeID, callerID, callerName)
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
		return
	}
	sendCallPush(h, msg.ToUserID, client.userID)
}

// startRinging 建响铃记录并投递 offer。被叫正在为另一个人响铃时返回 false。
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
		confirmed:    make(map[string]bool),
		declined:     make(map[string]bool),
	}
	if old := r.ringing[s.calleeID]; old != nil {
		if old.callerID != s.callerID {
			return false
		}
		r.remove(old)
		// 主叫没挂断就重拨（应用重启、换了一台设备）：旧记录一删就没人通知这些设备停止响铃了，
		// 它们还会因为正在响铃而给新的来电回忙线
		if old.callID != "" && s.callID != "" && old.callID != s.callID {
			hangup := serverCallSignal(MessageTypeCallHangup, old.calleeID, old.callID, "")
			hangup.FromUserID = old.callerID
			h.sendToCallees(old, hangup)
		}
	}

	r.ringing[s.calleeID] = s
	for _, c := range h.callClients(s.calleeID) {
		s.deliverOffer(c)
	}
	s.timer = callTimer("Hub.expireRinging", r.ringTimeout, func() { h.expireRinging(s) })

	// 没有设备在线：告诉发起方正在响铃，等推送把手机唤醒。
	// 带上标记，客户端才不会显示成对方已经在响；旧版客户端不认识，照旧显示
	if len(s.delivered) == 0 {
		ringing := serverCallSignal(MessageTypeCallRinging, s.callerID, s.callID, "")
		if ringing.Metadata == nil {
			ringing.Metadata = map[string]interface{}{}
		}
		ringing.Metadata[callCalleeOffline] = 1
		client.Send(ringing)
	}
	logs.Info("[WebSocket Hub] 来电响铃: from=%d, to=%d, delivered=%d", s.callerID, s.calleeID, len(s.delivered))
	return true
}

func (s *callSession) deliverOffer(c *Client) {
	if c.Send(s.offer) {
		s.delivered[c.deviceID] = c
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
			r.remove(s)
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
		s.confirmed[client.deviceID] = true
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
	}
	return false
}

// answerCall 第一台接听的设备：记录移到已接听表，其他设备停止响铃
func (h *Hub) answerCall(s *callSession, client *Client, msg *WebSocketMessage) {
	r := h.calls
	r.remove(s)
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
	s.offer, s.lastDecline, s.delivered, s.confirmed, s.declined = nil, nil, nil, nil, nil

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
			h.calls.remove(s)
		}
	}
}

// finishIfAllDeclined 被叫的设备都自动回绝了，才把最后一条转给主叫并结束，否则等其他设备或到期。
// 要等的设备：能收到推送的手机，加上当前在线的连接。
func (h *Hub) finishIfAllDeclined(s *callSession) {
	phones, err := phoneDeviceIDs(s.calleeID)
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
}

// forwardCallSignal 没有通话记录（已过期，或服务重启过）：转给对方全部支持通话的连接，不在线就丢弃
func (h *Hub) forwardCallSignal(client *Client, msg *WebSocketMessage) {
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
	logs.Info("[WebSocket Hub] 来电超时: from=%d, to=%d", s.callerID, s.calleeID)
}

func (h *Hub) dropAnsweredCall(s *callSession) {
	h.calls.mu.Lock()
	defer h.calls.mu.Unlock()
	h.calls.remove(s)
}

// callDeviceConnected 支持通话的设备连上：补投还没回应过的来电；正在通话的取消断线宽限
func (h *Hub) callDeviceConnected(client *Client) {
	r := h.calls
	r.mu.Lock()
	defer r.mu.Unlock()

	// 同一条连接已经投过的不重复投：offer 可能正好在它登记之后、走到这里之前到达
	if s := r.ringing[client.userID]; s != nil && !s.confirmed[client.deviceID] && s.delivered[client.deviceID] != client {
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
				h.sendToCallDevice(s.calleeID, s.answeredBy, hangup(s, s.calleeID))
			case s.calleeID == userID && revoked(s.answeredBy):
				h.sendToCallDevice(s.callerID, s.callerDevice, hangup(s, s.callerID))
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
