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

	// 连接信息
	connectedAt  time.Time
	lastPing     time.Time
	lastActiveAt time.Time // 最后一次写入 DB 的活跃时间（用于节流）

	// 并发安全
	mu     sync.RWMutex
	closed bool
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
		connectedAt:  now,
		lastPing:     now,
		lastActiveAt: now,
		closed:       false,
	}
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
				logs.Error("[WebSocket] 连接异常关闭: user=%d, device=%s, error=%v", c.userID, c.deviceID, err)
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
			MessageTypeCallReject:
			// WebRTC 通话信令 - 纯转发
			c.hub.handleCallSignal(c, &msg)

		default:
			logs.Warn("[WebSocket] 未知消息类型: type=%s, user=%d", msg.Type, c.userID)
		}
	}
}

// WritePump 向客户端写入消息（泵）
func (c *Client) WritePump() {
	ticker := time.NewTicker(c.hub.config.PingPeriod)
	defer func() {
		ticker.Stop()
		c.Close()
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
				return
			}

			// 统计（与 GetStats 的原子读配对，避免数据竞争）
			atomic.AddInt64(&c.hub.stats.MessagesSent, 1)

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

	if c.closed {
		return false
	}

	select {
	case c.send <- msg:
		return true
	default:
		// 发送队列已满，丢弃消息
		logs.Warn("[WebSocket] 发送队列已满: user=%d, device=%s", c.userID, c.deviceID)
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
			c.userID, c.deviceID, time.Since(c.connectedAt))
	}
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
