package websocket

import (
	"context"
	"sync"
	"sync/atomic"
	"time"

	"github.com/beego/beego/v2/core/logs"

	"secure-chat/models/auth"
	"secure-chat/models/social"
	"secure-chat/services/push"
	"secure-chat/utils"
)

// Hub WebSocket 连接管理中心（高并发优化）
type Hub struct {
	// 配置
	config *Config

	// 连接管理（分片锁优化并发）
	clients   map[int64]map[string]*Client // userID → deviceID → Client
	clientsMu sync.RWMutex                 // 读写锁

	// 通道（导出以便外部使用）
	Register   chan *Client
	Unregister chan *Client
	Broadcast  chan *WebSocketMessage

	// 离线消息队列
	offlineQueue *OfflineQueue

	// 推送服务
	pushManager *push.Manager

	// 离线来电暂存（等待接收方上线后转发）
	pendingCalls   map[int64]*PendingCall // toUserID → pending call
	pendingCallsMu sync.Mutex

	// 统计信息（原子操作）
	stats *ConnectionStats

	// 上下文控制
	ctx    context.Context
	cancel context.CancelFunc

	// 速率限制（Redis）
	rateLimiter *RateLimiter

	// 优雅停机：Run 协程完成 shutdown（关闭所有连接）后 close，供 Shutdown() 同步等待
	done chan struct{}

	// 最近一次上下线事件的时间戳（毫秒），只在 Run 协程里读写，见 nextPresenceTs
	lastPresenceTs int64
}

// PendingCall 暂存的离线来电
type PendingCall struct {
	Offer    *WebSocketMessage // 原始 callOffer
	CallerID int64             // 发起方 userID
	Timer    *time.Timer       // 超时定时器
}

// NewHub 创建新的 Hub
func NewHub(config *Config, pushManager *push.Manager, offlineQueue *OfflineQueue) *Hub {
	ctx, cancel := context.WithCancel(context.Background())

	return &Hub{
		config:       config,
		clients:      make(map[int64]map[string]*Client),
		Register:     make(chan *Client, 1000),            // 缓冲 1000 个注册请求
		Unregister:   make(chan *Client, 1000),            // 缓冲 1000 个注销请求
		Broadcast:    make(chan *WebSocketMessage, 10000), // 缓冲 10000 条消息
		offlineQueue: offlineQueue,
		pushManager:  pushManager,
		pendingCalls: make(map[int64]*PendingCall),
		stats:        &ConnectionStats{},
		ctx:          ctx,
		cancel:       cancel,
		rateLimiter:  NewRateLimiter(),
		done:         make(chan struct{}),
	}
}

// Run 运行 Hub（主事件循环）
func (h *Hub) Run() {
	logs.Info("[WebSocket Hub] 启动成功")

	// 启动统计协程
	utils.SafeGoResident("Hub.statsWorker", h.statsWorker)

	// 启动清理协程
	utils.SafeGoResident("Hub.cleanupWorker", h.cleanupWorker)

	for {
		select {
		case client := <-h.Register:
			h.registerClient(client)

		case client := <-h.Unregister:
			h.unregisterClient(client)

		case message := <-h.Broadcast:
			h.broadcastMessage(message)

		case <-h.ctx.Done():
			logs.Info("[WebSocket Hub] 正在关闭...")
			h.shutdown()
			close(h.done)
			return
		}
	}
}

// addClient 将客户端写入连接表（核心簿记，锁内完成），返回被同 deviceID 替换下来的旧客户端（无则 nil）。
func (h *Hub) addClient(client *Client) *Client {
	h.clientsMu.Lock()
	defer h.clientsMu.Unlock()

	// 获取或创建用户的设备map
	if h.clients[client.userID] == nil {
		h.clients[client.userID] = make(map[string]*Client)
	}

	replaced := h.clients[client.userID][client.deviceID]

	// 检查设备数量限制（同 deviceID 原地替换不增加设备数，跳过检查以免误踢其他设备）
	if replaced == nil && len(h.clients[client.userID]) >= h.config.MaxConnPerUser {
		logs.Warn("[WebSocket Hub] 用户设备数量超限: user=%d, max=%d", client.userID, h.config.MaxConnPerUser)
		// 移除最旧的连接
		h.removeOldestDevice(client.userID)
	}

	// 添加客户端
	h.clients[client.userID][client.deviceID] = client

	// 关闭被替换的旧连接；其 ReadPump 随后触发的迟到注销会因实例不匹配被 removeClient 忽略
	if replaced != nil {
		replaced.Close()
	}

	// 更新统计（原地替换时新旧连接一进一退，活跃数不变）
	atomic.AddInt64(&h.stats.TotalConnections, 1)
	if replaced == nil {
		atomic.AddInt64(&h.stats.ActiveConnections, 1)
	}

	// 更新峰值
	active := atomic.LoadInt64(&h.stats.ActiveConnections)
	peak := atomic.LoadInt64(&h.stats.PeakConnections)
	if active > peak {
		atomic.StoreInt64(&h.stats.PeakConnections, active)
	}

	return replaced
}

// removeClient 从连接表移除客户端（核心簿记，锁内完成）。
// 返回 removed（是否真的移除）与 lastDevice（移除后该用户是否已无在线设备）。
func (h *Hub) removeClient(client *Client) (removed bool, lastDevice bool) {
	h.clientsMu.Lock()
	defer h.clientsMu.Unlock()

	devices, ok := h.clients[client.userID]
	if !ok {
		return false, false
	}
	// 仅当连接表中记录的是同一个实例时才移除：
	// 同 deviceID 快速重连后，旧连接迟到的注销不能误删已顶替上来的新连接
	if existing, ok := devices[client.deviceID]; !ok || existing != client {
		return false, false
	}

	delete(devices, client.deviceID)

	// 更新统计
	atomic.AddInt64(&h.stats.ActiveConnections, -1)

	// 如果用户没有其他设备在线，删除用户
	if len(devices) == 0 {
		delete(h.clients, client.userID)
		return true, true
	}
	return true, false
}

// registerClient 注册客户端
func (h *Hub) registerClient(client *Client) {
	h.addClient(client)

	logs.Info("[WebSocket Hub] 客户端已注册: user=%d, device=%s, total=%d",
		client.userID, client.deviceID, atomic.LoadInt64(&h.stats.ActiveConnections))

	// 更新用户最后活跃时间
	utils.SafeGo("Hub.registerClient.updateDeviceLastSeen", func() { auth.UpdateDeviceLastSeen(client.userID) })

	// 推送离线消息
	utils.SafeGo("Hub.pushOfflineMessages", func() { h.pushOfflineMessages(client) })

	// 投递暂存的来电（用户从后台回来或点击推送后重连）
	utils.SafeGo("Hub.deliverPendingCall", func() { h.deliverPendingCall(client) })

	// 通知好友上线
	h.notifyOnlineStatus(client.userID, true)
}

// unregisterClient 注销客户端
func (h *Hub) unregisterClient(client *Client) {
	removed, lastDevice := h.removeClient(client)
	if !removed {
		return
	}

	// 记录最后在线时间
	utils.SafeGo("Hub.unregisterClient.updateDeviceLastSeen", func() { auth.UpdateDeviceLastSeen(client.userID) })

	// 通知好友离线
	if lastDevice {
		h.notifyOnlineStatus(client.userID, false)
	}

	logs.Info("[WebSocket Hub] 客户端已注销: user=%d, device=%s, active=%d",
		client.userID, client.deviceID, atomic.LoadInt64(&h.stats.ActiveConnections))
}

// removeOldestDevice 移除最旧的设备连接
func (h *Hub) removeOldestDevice(userID int64) {
	devices := h.clients[userID]

	var oldest *Client
	var oldestTime time.Time

	for _, client := range devices {
		info := client.GetInfo()
		if oldest == nil || info.ConnectedAt.Before(oldestTime) {
			oldest = client
			oldestTime = info.ConnectedAt
		}
	}

	if oldest != nil {
		logs.Info("[WebSocket Hub] 移除最旧设备: user=%d, device=%s", userID, oldest.deviceID)
		oldest.Close()
		delete(devices, oldest.deviceID)
		// 条目已直接删除，被踢连接迟到的注销不会再计数，活跃数在此递减
		atomic.AddInt64(&h.stats.ActiveConnections, -1)
	}
}

// snapshotDevices 持读锁复制指定用户的在线设备为切片，调用方在锁外遍历该切片。
// 避免"解锁后再遍历共享设备 map"——后者会与 register/unregister 的写操作并发，
// 触发 Go runtime 致命错误 "concurrent map iteration and map write"（不可 recover，整进程崩溃）。
func (h *Hub) snapshotDevices(userID int64) []*Client {
	h.clientsMu.RLock()
	defer h.clientsMu.RUnlock()

	devices, online := h.clients[userID]
	if !online || len(devices) == 0 {
		return nil
	}

	clients := make([]*Client, 0, len(devices))
	for _, c := range devices {
		clients = append(clients, c)
	}
	return clients
}

// isBlocked 测试缝：单测替换此变量注入桩，避免依赖真实数据库。
// 生产路径始终指向 social.IsBlocked，不要在非测试代码中改写。
var isBlocked = social.IsBlocked

// handleMessage 处理消息（不解密，只转发）
func (h *Hub) handleMessage(client *Client, msg *WebSocketMessage) {
	// 更新统计
	atomic.AddInt64(&h.stats.MessagesReceived, 1)

	// 1. 验证消息
	if msg.ToUserID == 0 || msg.Ciphertext == "" {
		client.SendError("invalid message: missing to_user_id or ciphertext")
		return
	}

	// 2. 检查速率限制
	if !h.rateLimiter.Allow(client.userID) {
		client.SendError("rate limit exceeded")
		return
	}

	// 3. 接收方已屏蔽发送方：不转发、不入队、不落库，回执 blocked 并提醒发送方
	if isBlocked(msg.ToUserID, client.userID) {
		client.SendAck(msg.MessageKey, "blocked")
		client.Send(&WebSocketMessage{
			Type:      MessageTypeMessageBlocked,
			ToUserID:  msg.ToUserID,
			Error:     "对方已屏蔽你的消息",
			Timestamp: time.Now().UnixMilli(),
		})
		return
	}

	// 4. 查找接收方（快照设备列表，避免解锁后遍历共享 map 触发并发读写）
	recipients := h.snapshotDevices(msg.ToUserID)

	if len(recipients) > 0 {
		// 接收方在线 - 直接转发（密文）
		sent := false
		for _, recipientClient := range recipients {
			// 如果指定了设备，只发给该设备
			if msg.ToDeviceID != "" && recipientClient.deviceID != msg.ToDeviceID {
				continue
			}

			if recipientClient.Send(msg) {
				sent = true
			}
		}

		if sent {
			// 发送送达回执
			client.SendAck(msg.MessageKey, "delivered")
		} else {
			// 所有设备都发送失败，加入离线队列
			h.offlineQueue.Push(msg.ToUserID, msg)
			client.SendAck(msg.MessageKey, "queued")
		}
	} else {
		// 接收方离线
		// 1. 存入离线队列
		h.offlineQueue.Push(msg.ToUserID, msg)
		atomic.AddInt64(&h.stats.MessagesQueued, 1)

		// 2. 触发推送通知
		if h.pushManager != nil && h.pushManager.IsEnabled() {
			utils.SafeGo("Hub.sendPushNotification", func() { h.sendPushNotification(msg) })
		}

		// 3. 发送回执
		client.SendAck(msg.MessageKey, "queued")
	}
}

// handleReceipt 处理已读/送达回执
func (h *Hub) handleReceipt(client *Client, msg *WebSocketMessage) {
	// 转发回执给发送方（快照设备列表，锁外遍历）
	for _, recipientClient := range h.snapshotDevices(msg.ToUserID) {
		recipientClient.Send(msg)
	}
}

// handleTyping 处理正在输入状态
func (h *Hub) handleTyping(client *Client, msg *WebSocketMessage) {
	// 直接转发给接收方（实时状态，快照设备列表，锁外遍历）
	for _, recipientClient := range h.snapshotDevices(msg.ToUserID) {
		recipientClient.Send(msg)
	}
}

// pendingCallTimeout 离线来电暂存超时时间
const pendingCallTimeout = 30 * time.Second

// handleCallSignal 处理 WebRTC 通话信令
//
// 接收方在线：直接转发
// 接收方离线 + callOffer：暂存来电 30s，发推送通知，等接收方上线后转发
// 接收方离线 + 其他信令：丢弃（hangup/answer 等无需暂存）
func (h *Hub) handleCallSignal(client *Client, msg *WebSocketMessage) {
	if msg.ToUserID == 0 {
		client.SendError("invalid call signal: missing to_user_id")
		return
	}

	// 接收方已屏蔽发起方：来电不转发、不暂存、不推送，按忙线回给发起方（与消息通道的屏蔽口径一致）。
	// 只拦 call_offer：通话由它发起。其余信令属于一通已经建立的通话——
	// 屏蔽方主动打给被屏蔽方时，对方回来的 answer / ICE 不能在这里被拦掉。
	if msg.Type == MessageTypeCallOffer && isBlocked(msg.ToUserID, client.userID) {
		client.Send(&WebSocketMessage{
			Type:      MessageTypeCallBusy,
			ToUserID:  client.userID,
			Timestamp: msg.Timestamp,
		})
		return
	}

	// 语音呼叫发起时（call_offer）直接通知对方：
	// 不依赖在线状态判断，避免“假在线”导致漏通知。
	if msg.Type == MessageTypeCallOffer && h.pushManager != nil && h.pushManager.IsEnabled() {
		callerName, err := social.GetUsernameByID(client.userID)
		if err != nil || callerName == "" {
			callerName = "新联系人"
		}
		utils.SafeGo("Hub.SendCallNotification", func() {
			h.pushManager.SendCallNotification(
				msg.ToUserID,
				client.userID,
				callerName,
			)
		})
	}

	// 查找接收方（快照设备列表，避免解锁后遍历共享 map 触发并发读写）
	recipients := h.snapshotDevices(msg.ToUserID)

	if len(recipients) > 0 {
		// 接收方在线，转发信令到所有设备
		sent := false
		for _, recipientClient := range recipients {
			if recipientClient.Send(msg) {
				sent = true
			}
		}

		if !sent {
			// 所有设备发送失败
			client.Send(&WebSocketMessage{
				Type:      MessageTypeCallBusy,
				ToUserID:  client.userID,
				Timestamp: msg.Timestamp,
			})
		}
	} else if msg.Type == MessageTypeCallOffer {
		// ===== 接收方离线 + callOffer：暂存来电 =====
		h.pendingCallsMu.Lock()

		// 如果该用户已有 pending call，先清理旧的
		if old, exists := h.pendingCalls[msg.ToUserID]; exists {
			old.Timer.Stop()
			delete(h.pendingCalls, msg.ToUserID)
		}

		// 暂存来电，30s 后超时自动清理。AfterFunc 回调由 runtime 在独立 goroutine 执行，
		// 用 SafeGo 包一层保证 panic 不会拖垮进程（与其余后台 goroutine 一致）
		timer := time.AfterFunc(pendingCallTimeout, func() {
			utils.SafeGo("Hub.expirePendingCall", func() {
				h.expirePendingCall(msg.ToUserID, client)
			})
		})

		h.pendingCalls[msg.ToUserID] = &PendingCall{
			Offer:    msg,
			CallerID: client.userID,
			Timer:    timer,
		}
		h.pendingCallsMu.Unlock()

		// 告诉发起方"正在响铃"（而不是直接 offline）
		client.Send(&WebSocketMessage{
			Type:      MessageTypeCallRinging,
			ToUserID:  client.userID,
			Timestamp: msg.Timestamp,
		})

		logs.Info("[WebSocket Hub] 来电已暂存: from=%d, to=%d, timeout=%v", client.userID, msg.ToUserID, pendingCallTimeout)

	} else if msg.Type == MessageTypeCallHangup {
		// 发起方主动挂断，清理 pending call
		h.cancelPendingCall(msg.ToUserID, client.userID)
	}
	// 其他离线信令（answer/ICE/reject 等）直接丢弃

	logs.Debug("[WebSocket Hub] 通话信令: type=%s, from=%d, to=%d, online=%v", msg.Type, msg.FromUserID, msg.ToUserID, len(recipients) > 0)
}

// expirePendingCall 暂存来电超时，通知发起方对方不可达
func (h *Hub) expirePendingCall(toUserID int64, callerClient *Client) {
	h.pendingCallsMu.Lock()
	pc, exists := h.pendingCalls[toUserID]
	if exists {
		delete(h.pendingCalls, toUserID)
	}
	h.pendingCallsMu.Unlock()

	if !exists || pc == nil {
		return
	}

	logs.Info("[WebSocket Hub] 暂存来电超时: caller=%d, to=%d", pc.CallerID, toUserID)

	// 通知发起方：对方离线/未接听（快照设备列表，锁外遍历）
	for _, c := range h.snapshotDevices(pc.CallerID) {
		c.Send(&WebSocketMessage{
			Type:      MessageTypeCallBusy,
			ToUserID:  pc.CallerID,
			Timestamp: time.Now().Unix(),
			Metadata:  map[string]interface{}{"reason": "offline"},
		})
	}
}

// cancelPendingCall 取消暂存的来电（发起方挂断）。
// 只有这通来电的发起方能取消：暂存按被叫 ID 存，不比对发起方的话，
// 任何人给离线的被叫发一条 call_hangup 就能取消别人打给他的来电。
func (h *Hub) cancelPendingCall(toUserID, callerID int64) {
	h.pendingCallsMu.Lock()
	defer h.pendingCallsMu.Unlock()

	if pc, exists := h.pendingCalls[toUserID]; exists && pc.CallerID == callerID {
		pc.Timer.Stop()
		delete(h.pendingCalls, toUserID)
		logs.Info("[WebSocket Hub] 暂存来电已取消: to=%d", toUserID)
	}
}

// deliverPendingCall 用户上线后投递暂存的来电
func (h *Hub) deliverPendingCall(client *Client) {
	h.pendingCallsMu.Lock()
	pc, exists := h.pendingCalls[client.userID]
	if exists {
		pc.Timer.Stop()
		delete(h.pendingCalls, client.userID)
	}
	h.pendingCallsMu.Unlock()

	if !exists || pc == nil {
		return
	}

	// 转发来电 offer 给刚上线的用户
	if client.Send(pc.Offer) {
		logs.Info("[WebSocket Hub] 暂存来电已投递: from=%d, to=%d", pc.CallerID, client.userID)
	} else {
		// 投递失败，通知发起方（快照设备列表，锁外遍历）
		for _, c := range h.snapshotDevices(pc.CallerID) {
			c.Send(&WebSocketMessage{
				Type:      MessageTypeCallBusy,
				ToUserID:  pc.CallerID,
				Timestamp: time.Now().Unix(),
				Metadata:  map[string]interface{}{"reason": "offline"},
			})
		}
	}
}

// broadcastMessage 广播消息（用于系统通知）
func (h *Hub) broadcastMessage(msg *WebSocketMessage) {
	h.clientsMu.RLock()
	defer h.clientsMu.RUnlock()

	for _, devices := range h.clients {
		for _, client := range devices {
			client.Send(msg)
		}
	}
}

// pushOfflineMessages 推送离线消息（过滤掉被当前用户屏蔽的发送方消息）
func (h *Hub) pushOfflineMessages(client *Client) {
	messages := h.offlineQueue.Pop(client.userID)

	if len(messages) == 0 {
		return
	}

	var sent int
	for _, msg := range messages {
		if isBlocked(client.userID, msg.FromUserID) {
			continue
		}
		client.Send(msg)
		sent++
		time.Sleep(10 * time.Millisecond) // 避免消息过快
	}
	if sent > 0 {
		logs.Info("[WebSocket Hub] 推送离线消息: user=%d, sent=%d, dropped_blocked=%d", client.userID, sent, len(messages)-sent)
	}
}

// sendPushNotification 发送推送通知
func (h *Hub) sendPushNotification(msg *WebSocketMessage) {
	// 发送通用推送（不包含消息内容）
	err := h.pushManager.SendMessageNotification(
		msg.ToUserID,
		"新消息",
		"[加密消息]", // 不泄露内容
	)

	if err != nil {
		logs.Error("[WebSocket Hub] 推送通知失败: user=%d, error=%v", msg.ToUserID, err)
	}
}


// nextPresenceTs 返回严格递增的上下线事件时间戳（毫秒）。只在 Run 协程里调用（注册/注销都在那里处理）。
// 同一毫秒内先注销再注册时，两条事件若取到相同时间戳，客户端分不出先后，乱序到达就会选错。
func (h *Hub) nextPresenceTs() int64 {
	ts := time.Now().UnixMilli()
	if ts <= h.lastPresenceTs {
		ts = h.lastPresenceTs + 1
	}
	h.lastPresenceTs = ts
	return ts
}

// notifyOnlineStatus 通知在线好友上线/离线状态
func (h *Hub) notifyOnlineStatus(userID int64, online bool) {
	// 时间戳在这里取（Run 单协程按发生顺序处理注册/注销），不能等协程查完好友再取：
	// 同一用户先后两次上下线的协程可能乱序完成，客户端靠这个时间戳丢弃后到的旧事件。
	ts := h.nextPresenceTs()
	utils.SafeGo("Hub.notifyOnlineStatus", func() {
		// 查询已接受的好友列表
		friendships, err := social.GetFriendList(userID, social.FriendshipAccepted)
		if err != nil {
			logs.Warn("[WebSocket Hub] 查询好友列表失败: user=%d, error=%v", userID, err)
			return
		}
		if len(friendships) == 0 {
			return
		}

		msgType := MessageTypeOnline
		if !online {
			msgType = MessageTypeOffline
		}

		msg := &WebSocketMessage{
			Type:       msgType,
			FromUserID: userID,
			Timestamp:  ts,
		}

		h.clientsMu.RLock()
		defer h.clientsMu.RUnlock()

		for _, f := range friendships {
			devices, ok := h.clients[f.FriendID]
			if !ok || len(devices) == 0 {
				continue
			}
			for _, client := range devices {
				client.Send(msg)
			}
		}

		logs.Info("[WebSocket Hub] 已通知好友%s: user=%d, friends=%d",
			map[bool]string{true: "上线", false: "离线"}[online], userID, len(friendships))
	})
}

// SendToUser 发送消息给指定用户的所有设备
// 返回是否成功发送（用户在线且至少一个设备收到）
func (h *Hub) SendToUser(msg *WebSocketMessage) bool {
	h.clientsMu.RLock()
	defer h.clientsMu.RUnlock()

	devices, online := h.clients[msg.ToUserID]
	if !online || len(devices) == 0 {
		return false
	}

	sent := false
	for deviceID, client := range devices {
		// 如果指定了设备，只发给该设备
		if msg.ToDeviceID != "" && deviceID != msg.ToDeviceID {
			continue
		}
		if client.Send(msg) {
			sent = true
		}
	}

	if sent {
		atomic.AddInt64(&h.stats.MessagesSent, 1)
	}
	return sent
}

// DisconnectUser 强制断开指定用户当前全部 WebSocket 连接，返回被关闭的连接数。
// 用于改密码后踢下线：WS 只在握手时校验 token，已建立的长连接不会再复检 token_version，
// 不主动断开的话，旧设备上已经开着的那条连接仍能照常收发消息。
//
// 这里先 snapshotDevices 取快照、再在锁外 Close：Close 会做网络系统调用，
// 不宜在持锁期间执行（与 SendToUser 持读锁快速投递 channel 的场景不同）。
// 连接表条目不在此处删除，交由各连接 ReadPump 退出后的正常注销流程处理
// （unregisterClient 会一并维护活跃连接数与好友离线通知）；
// 这期间 Send 会因 client.closed 直接返回 false，消息自动回落离线队列，不会丢。
func (h *Hub) DisconnectUser(userID int64) int {
	clients := h.snapshotDevices(userID)
	if len(clients) == 0 {
		return 0
	}

	for _, client := range clients {
		client.Close()
	}

	logs.Info("[WebSocket Hub] 已强制断开用户全部连接: user=%d, count=%d", userID, len(clients))
	return len(clients)
}

// QueueOfflineNotification 将通知类消息（好友请求/接受/拒绝等）存入离线队列
// 用户上线后会自动投递
func (h *Hub) QueueOfflineNotification(userID int64, msg *WebSocketMessage) {
	if h.offlineQueue != nil {
		h.offlineQueue.Push(userID, msg)
		atomic.AddInt64(&h.stats.MessagesQueued, 1)
	}
}

// IsUserOnline 检查用户是否在线
func (h *Hub) IsUserOnline(userID int64) bool {
	h.clientsMu.RLock()
	defer h.clientsMu.RUnlock()

	devices, ok := h.clients[userID]
	return ok && len(devices) > 0
}

// GetStats 获取统计信息
func (h *Hub) GetStats() *ConnectionStats {
	return &ConnectionStats{
		TotalConnections:  atomic.LoadInt64(&h.stats.TotalConnections),
		ActiveConnections: atomic.LoadInt64(&h.stats.ActiveConnections),
		MessagesSent:      atomic.LoadInt64(&h.stats.MessagesSent),
		MessagesReceived:  atomic.LoadInt64(&h.stats.MessagesReceived),
		MessagesQueued:    atomic.LoadInt64(&h.stats.MessagesQueued),
		PeakConnections:   atomic.LoadInt64(&h.stats.PeakConnections),
		LastUpdated:       time.Now().Unix(),
	}
}

// statsWorker 统计信息工作协程
func (h *Hub) statsWorker() {
	ticker := time.NewTicker(30 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-ticker.C:
			stats := h.GetStats()
			logs.Info("[WebSocket Hub] 统计: active=%d, peak=%d, sent=%d, received=%d, queued=%d",
				stats.ActiveConnections, stats.PeakConnections, stats.MessagesSent,
				stats.MessagesReceived, stats.MessagesQueued)

		case <-h.ctx.Done():
			return
		}
	}
}

// cleanupWorker 清理工作协程
func (h *Hub) cleanupWorker() {
	ticker := time.NewTicker(5 * time.Minute)
	defer ticker.Stop()

	for {
		select {
		case <-ticker.C:
			// 清理超时连接
			h.cleanupStaleConnections()

		case <-h.ctx.Done():
			return
		}
	}
}

// cleanupStaleConnections 清理超时连接
// 只关连接、把它交给 Run 协程走正常注销（unregisterClient），不自己删条目：删条目、减活跃数、
// 写最后在线时间、按是否最后一台设备通知好友离线都在那里统一完成，上下线事件的时间戳也因此
// 只在 Run 协程里按发生顺序取（见 nextPresenceTs）。若在这里直接删条目，迟到的注销会被 removeClient
// 判为实例不匹配而忽略，好友端收不到 offline；在锁外补发 offline 又会和 Run 协程处理的重新注册抢时间戳，
// 把实际在线的人显示成离线。被清理连接的 ReadPump 退出时还会再投一次注销，第二次在 removeClient 里是空操作。
// 代价：Run 积压时条目要等它处理到才删，这段时间 IsUserOnline 仍为 true（已关闭的连接 Send 直接返回 false）。
func (h *Hub) cleanupStaleConnections() {
	timeout := time.Now().Add(-2 * h.config.PongWait)

	// 读锁下只收集：Close 会做网络系统调用，不宜持锁执行（同 DisconnectUser）
	var stale []*Client
	h.clientsMu.RLock()
	for _, devices := range h.clients {
		for _, client := range devices {
			if client.GetInfo().LastPing.Before(timeout) {
				stale = append(stale, client)
			}
		}
	}
	h.clientsMu.RUnlock()

	for _, client := range stale {
		logs.Warn("[WebSocket Hub] 清理超时连接: user=%d, device=%s", client.userID, client.deviceID)
		client.Close()
		select {
		case h.Unregister <- client:
		case <-h.ctx.Done():
			return
		}
	}
}

// Shutdown 关闭 Hub
func (h *Hub) Shutdown() {
	h.cancel()
	// 等待 Run 协程完成 shutdown（关闭所有连接、尽力发送 WebSocket CloseMessage 帧）后再返回，
	// 避免调用方（优雅停机）过早 os.Exit 导致部分客户端收不到正常关闭帧、退化为 TCP RST
	select {
	case <-h.done:
	case <-time.After(5 * time.Second):
		logs.Warn("[WebSocket Hub] shutdown 等待超时，强制返回")
	}
}

// shutdown 内部关闭逻辑
func (h *Hub) shutdown() {
	h.clientsMu.Lock()
	defer h.clientsMu.Unlock()

	// 关闭所有客户端连接
	for _, devices := range h.clients {
		for _, client := range devices {
			client.Close()
		}
	}

	logs.Info("[WebSocket Hub] 已关闭，总连接数: %d", atomic.LoadInt64(&h.stats.TotalConnections))
}

// RateLimiter 简单的速率限制器
type RateLimiter struct {
	mu     sync.RWMutex
	limits map[int64]int
}

// NewRateLimiter 创建速率限制器
func NewRateLimiter() *RateLimiter {
	limiter := &RateLimiter{
		limits: make(map[int64]int),
	}

	// 定期清理
	utils.SafeGoResident("RateLimiter.cleanup", func() {
		ticker := time.NewTicker(time.Second)
		defer ticker.Stop()

		for range ticker.C {
			limiter.mu.Lock()
			limiter.limits = make(map[int64]int)
			limiter.mu.Unlock()
		}
	})

	return limiter
}

// Allow 检查是否允许
func (r *RateLimiter) Allow(userID int64) bool {
	r.mu.Lock()
	defer r.mu.Unlock()

	count := r.limits[userID]
	if count >= 100 { // 每秒最多 100 条消息
		return false
	}

	r.limits[userID] = count + 1
	return true
}
