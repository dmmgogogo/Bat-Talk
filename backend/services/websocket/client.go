// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package websocket

import (
	"encoding/json"
	"sync"
	"sync/atomic"
	"time"

	"github.com/beego/beego/v2/core/logs"
	"github.com/gorilla/websocket"

	auth "secure-chat/models/auth"
	"secure-chat/utils"
)

// Client WebSocket 客户端连接封装
type Client struct {
	hub      *Hub
	conn     *websocket.Conn
	send     chan *WebSocketMessage
	userID   int64
	deviceID string

	callCapable  bool        // 是否支持通话，注册之后不再改
	sessionValid func() bool // 登记后复核会话是否仍有效，nil 表示不复核，注册之后不再改

	// 连接信息
	connectedAt  time.Time
	lastPing     time.Time
	lastActiveAt time.Time // 最后一次写入 DB 的活跃时间（用于节流）

	// 并发安全
	mu      sync.RWMutex
	closed  bool
	revoked bool // 设备已被移除，写完 device_removed 就断开，期间不再收发，见 revoke
}

// NewClient 创建新的客户端连接
func NewClient(hub *Hub, conn *websocket.Conn, userID int64, deviceID string) *Client {
	now := time.Now()
	return &Client{
		hub:          hub,
		conn:         conn,
		send:         make(chan *WebSocketMessage, hub.config.MessageQueueSize),
		userID:       userID,
		deviceID:     deviceID,
		callCapable:  true,
		connectedAt:  now,
		lastPing:     now,
		lastActiveAt: now,
		closed:       false,
	}
}

// SetCallCapable 设置这条连接是否支持通话，默认支持。必须在注册到 Hub 之前调用。
func (c *Client) SetCallCapable(capable bool) {
	c.callCapable = capable
}

// SetSessionCheck 设置登记到 Hub 之后的会话复核，返回 false 就断开。必须在注册到 Hub 之前调用。
//
// 移除设备、改密码、重置身份都是先提交变更，再断开连接表里已有的连接。握手时通过了校验、
// 断开时却还没登记的连接会漏掉，所以登记之后要再查一次，而且必须读到已提交的新值，不能用缓存。
func (c *Client) SetSessionCheck(valid func() bool) {
	c.sessionValid = valid
}

// recheckSession 会查库，不能在 Hub 的 Run 协程里或持锁时调用
func (c *Client) recheckSession() {
	if c.sessionValid() {
		return
	}
	logs.Warn("[WebSocket] 登记后发现会话已失效，断开: user=%d, device=%s", c.userID, utils.ShortDeviceID(c.deviceID))
	c.Close()
}

// ReadPump 读取客户端消息（泵）
func (c *Client) ReadPump() {
	defer func() {
		c.hub.Unregister <- c
		c.Close()
	}()

	// 设置读取限制
	c.conn.SetReadLimit(c.hub.config.MaxMessageSize)
	c.conn.SetReadDeadline(time.Now().Add(c.hub.config.PongWait))

	// 设置 Pong 处理器
	c.conn.SetPongHandler(func(string) error {
		now := time.Now()
		c.mu.Lock()
		c.lastPing = now
		// 每 3 分钟更新一次用户最后活跃时间
		shouldUpdate := now.Sub(c.lastActiveAt) >= 3*time.Minute
		if shouldUpdate {
			c.lastActiveAt = now
		}
		c.mu.Unlock()
		c.conn.SetReadDeadline(now.Add(c.hub.config.PongWait))
		if shouldUpdate {
			utils.SafeGo("Client.updateUserLastActiveAt", func() {
				if err := auth.UpdateUserLastActiveAt(c.userID); err != nil {
					logs.Warn("[WebSocket] 更新用户最后活跃时间失败: user=%d, error=%v", c.userID, err)
				}
			})
		}
		return nil
	})

	for {
		// 读取消息
		_, message, err := c.conn.ReadMessage()
		if err != nil {
			if websocket.IsUnexpectedCloseError(err, websocket.CloseGoingAway, websocket.CloseAbnormalClosure) {
				logs.Error("[WebSocket] 连接异常关闭: user=%d, device=%s, error=%v", c.userID, utils.ShortDeviceID(c.deviceID), err)
			}
			break
		}

		// 解析消息
		var msg WebSocketMessage
		if err := json.Unmarshal(message, &msg); err != nil {
			logs.Error("[WebSocket] 消息解析失败: user=%d, error=%v", c.userID, err)
			c.SendError("invalid message format")
			continue
		}

		if c.isRevoked() {
			continue
		}

		// 填充发送方信息
		msg.FromUserID = c.userID
		msg.Timestamp = time.Now().UnixMilli()

		// 处理不同类型的消息
		switch msg.Type {
		case MessageTypePing:
			// 心跳响应
			c.SendPong()

		case MessageTypeText:
			// 转发到 Hub 处理
			c.hub.handleMessage(c, &msg)

		case MessageTypeRead, MessageTypeDelivery:
			// 已读/送达回执
			c.hub.handleReceipt(c, &msg)

		case MessageTypeTyping:
			// 正在输入状态
			c.hub.handleTyping(c, &msg)

		case MessageTypeCallOffer, MessageTypeCallAnswer,
			MessageTypeCallICE, MessageTypeCallHangup,
			MessageTypeCallRinging, MessageTypeCallBusy,
			MessageTypeCallReject, MessageTypeCallSAS:
			// WebRTC 通话信令，内容不解析，转给谁见 hub_calls.go
			c.hub.handleCallSignal(c, &msg)

		default:
			logs.Warn("[WebSocket] 未知消息类型: type=%s, user=%d", msg.Type, c.userID)
		}
	}
}

// isReliableForRequeue 判断消息是否为"必须可靠送达"类型：
// 1v1 与群消息、以及「对话被删除」通知在连接断开时需回退离线队列（漏掉删除通知，
// 对方本机缓存里被删的消息会复活）；typing/回执/心跳/上下线等瞬时消息不回退。
func isReliableForRequeue(t MessageType) bool {
	return t == MessageTypeText || t == MessageTypeGroupMessage || t == MessageTypeConversationCleared
}

// drainSend 遍历 send 通道里全部缓冲消息并交给 requeue 处理。
// 必须在 c.send 已被 close 之后调用（range 才会读完剩余元素后退出、不阻塞）。
func (c *Client) drainSend(requeue func(*WebSocketMessage)) {
	for msg := range c.send {
		requeue(msg)
	}
}

// requeueReliable 将一条未成功投递的可靠消息回退到离线队列，供接收方重连后补收，
// 避免连接断开瞬间 send 通道里缓冲/正在写的消息静默丢失。瞬时消息与无离线队列时忽略。
// 必须在 c.Close 之后调用，否则 QueueOfflineNotification 会以为这条连接还在线而不入队。
func (c *Client) requeueReliable(msg *WebSocketMessage) {
	if !isReliableForRequeue(msg.Type) {
		return
	}
	if c.hub == nil || c.hub.offlineQueue == nil {
		return
	}
	// 新版客户端重连后自己增量拉取，不用队列
	if c.deviceID != utils.DefaultDeviceID {
		return
	}
	// 已被同设备号的新连接顶替：新连接在线时不会入队，直接转给它
	if current := c.hub.legacyClient(c.userID); current != nil && current != c && current.Send(msg) {
		return
	}
	c.hub.QueueOfflineNotification(c.userID, msg)
}

// WritePump 向客户端写入消息（泵）
func (c *Client) WritePump() {
	ticker := time.NewTicker(c.hub.config.PingPeriod)
	defer func() {
		ticker.Stop()
		c.Close()
		// Close 已 close(send)，将未发出的缓冲可靠消息回退离线队列（断连瞬间不丢消息）
		c.drainSend(c.requeueReliable)
	}()

	for {
		select {
		case message, ok := <-c.send:
			c.conn.SetWriteDeadline(time.Now().Add(c.hub.config.WriteWait))

			if !ok {
				// Hub 关闭了发送通道
				c.conn.WriteMessage(websocket.CloseMessage, []byte{})
				return
			}

			// 序列化消息
			data, err := json.Marshal(message)
			if err != nil {
				logs.Error("[WebSocket] 消息序列化失败: error=%v", err)
				continue
			}

			// 发送消息
			if err := c.conn.WriteMessage(websocket.TextMessage, data); err != nil {
				logs.Error("[WebSocket] 发送消息失败: user=%d, error=%v", c.userID, err)
				// 当前消息写失败：先关闭再回退离线队列；通道里剩余的由 defer drainSend 处理
				c.Close()
				c.requeueReliable(message)
				return
			}

			// 统计（与 GetStats 的原子读配对，避免数据竞争）
			atomic.AddInt64(&c.hub.stats.MessagesSent, 1)

			// 移除通知已经写出，断开（见 revoke）
			if message.Type == MessageTypeDeviceRemoved {
				return
			}

		case <-ticker.C:
			// 发送心跳 Ping
			c.conn.SetWriteDeadline(time.Now().Add(c.hub.config.WriteWait))
			if err := c.conn.WriteMessage(websocket.PingMessage, nil); err != nil {
				return
			}
		}
	}
}

// Send 发送消息到客户端
func (c *Client) Send(msg *WebSocketMessage) bool {
	c.mu.RLock()
	defer c.mu.RUnlock()

	if c.closed || c.revoked {
		return false
	}

	select {
	case c.send <- msg:
		return true
	default:
		// 积压这么多说明对端收不动或已经断了。只丢这一条的话连接还在，客户端不知道漏了，
		// 要到下次重连才补得回来；断开它，重连后按游标补齐
		logs.Warn("[WebSocket] 发送队列已满，断开让客户端重连补拉: user=%d, device=%s", c.userID, utils.ShortDeviceID(c.deviceID))
		utils.SafeGo("Client.closeOverflowed", c.Close) // 这里持着读锁，Close 要写锁
		return false
	}
}

// SendError 发送错误消息
func (c *Client) SendError(errMsg string) {
	c.Send(&WebSocketMessage{
		Type:      MessageTypeError,
		Error:     errMsg,
		Timestamp: time.Now().UnixMilli(),
	})
}

// SendAck 发送确认消息
func (c *Client) SendAck(messageKey, status string) {
	c.Send(&WebSocketMessage{
		Type:       MessageTypeAck,
		MessageKey: messageKey,
		Status:     status,
		Timestamp:  time.Now().UnixMilli(),
	})
}

// SendPong 发送 Pong 响应
func (c *Client) SendPong() {
	c.Send(&WebSocketMessage{
		Type:      MessageTypePong,
		Timestamp: time.Now().UnixMilli(),
	})
}

// Close 关闭连接
func (c *Client) Close() {
	c.mu.Lock()
	defer c.mu.Unlock()

	if !c.closed {
		c.closed = true
		close(c.send)
		c.conn.Close()
		logs.Info("[WebSocket] 连接已关闭: user=%d, device=%s, duration=%v",
			c.userID, utils.ShortDeviceID(c.deviceID), time.Since(c.connectedAt))
	}
}

// revokeFlushWait 移除设备时，最多等 device_removed 写出多久
const revokeFlushWait = 2 * time.Second

// revoke 发出 msg（device_removed）后断开连接，返回这条连接此前是否还开着。
// 不能直接 Send 再 Close：Close 会立刻关掉底层连接，缓冲里的通知多半写不出去。
// 所以这里只停止收发，由 WritePump 写完通知后关闭；对端不收数据时到时强制关闭。
func (c *Client) revoke(msg *WebSocketMessage) bool {
	c.mu.Lock()
	if c.closed || c.revoked {
		c.mu.Unlock()
		return false
	}
	c.revoked = true
	queued := false
	select {
	case c.send <- msg:
		queued = true
	default:
	}
	c.mu.Unlock()

	if queued {
		time.AfterFunc(revokeFlushWait, c.Close)
	} else {
		c.Close()
	}
	return true
}

func (c *Client) isRevoked() bool {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.revoked
}

// isOpen 连接是否还能收发
func (c *Client) isOpen() bool {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return !c.closed && !c.revoked
}

// canAccept 连接开着，并且发送队列没满（满了 Send 会丢弃）
func (c *Client) canAccept() bool {
	return c.isOpen() && len(c.send) < cap(c.send)
}

// IsClosed 检查连接是否已关闭
func (c *Client) IsClosed() bool {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.closed
}

// GetInfo 获取客户端信息
func (c *Client) GetInfo() *ClientInfo {
	c.mu.RLock()
	defer c.mu.RUnlock()

	return &ClientInfo{
		UserID:      c.userID,
		DeviceID:    c.deviceID,
		ConnectedAt: c.connectedAt,
		LastPing:    c.lastPing,
	}
}
