package websocket

import (
	"time"
)

// MessageType 消息类型
type MessageType string

const (
	MessageTypeText     MessageType = "message"  // 普通消息
	MessageTypeTyping   MessageType = "typing"   // 正在输入
	MessageTypeRead     MessageType = "read"     // 已读回执
	MessageTypeDelivery MessageType = "delivery" // 送达回执
	MessageTypeAck      MessageType = "ack"      // 服务器确认
	MessageTypePing     MessageType = "ping"     // 心跳 Ping
	MessageTypePong     MessageType = "pong"     // 心跳 Pong
	MessageTypeError    MessageType = "error"    // 错误消息
	MessageTypeOnline         MessageType = "online"          // 上线通知
	MessageTypeOffline        MessageType = "offline"         // 离线通知
	MessageTypeFriendRequest   MessageType = "friend_request"   // 好友请求通知
	MessageTypeFriendAccepted  MessageType = "friend_accepted" // 好友请求已接受通知
	MessageTypeFriendRejected  MessageType = "friend_rejected"  // 好友请求已拒绝通知
	MessageTypeGroupMessage         MessageType = "group_message"          // 群组消息通知
	MessageTypeGroupMemberJoined    MessageType = "group_member_joined"    // 群组新成员加入
	MessageTypeGroupMemberRemoved   MessageType = "group_member_removed"   // 群组成员被移除
	MessageTypeGroupKeyDistributed  MessageType = "group_key_distributed"  // 群密钥已分发
	MessageTypeGroupDissolved       MessageType = "group_dissolved"        // 群组已解散
	MessageTypeMessageDeleted       MessageType = "message_deleted"        // 消息已删除
	MessageTypeConversationCleared  MessageType = "conversation_cleared"   // 会话消息已清除
	MessageTypeMessageBlocked       MessageType = "message_blocked"        // 对方已屏蔽你，消息被拦截

	// WebRTC 通话信令类型
	MessageTypeCallOffer   MessageType = "call_offer"   // 通话 SDP Offer
	MessageTypeCallAnswer  MessageType = "call_answer"  // 通话 SDP Answer
	MessageTypeCallICE     MessageType = "call_ice"     // ICE 候选
	MessageTypeCallSAS     MessageType = "call_sas"     // 主叫揭示校验码随机数（密文）
	MessageTypeCallHangup  MessageType = "call_hangup"  // 挂断
	MessageTypeCallRinging MessageType = "call_ringing" // 振铃
	MessageTypeCallBusy    MessageType = "call_busy"    // 忙线
	MessageTypeCallReject  MessageType = "call_reject"  // 拒接
)

// WebSocketMessage WebSocket 消息结构（传输层，不解密）
type WebSocketMessage struct {
	Type            MessageType            `json:"type"`                        // 消息类型
	ToUserID        int64                  `json:"to_user_id,omitempty"`        // 接收方用户 ID
	ToDeviceID      string                 `json:"to_device_id,omitempty"`      // 接收方设备 ID（可选）
	FromUserID      int64                  `json:"from_user_id,omitempty"`      // 发送方用户 ID（服务器填充）
	Ciphertext      string                 `json:"ciphertext,omitempty"`        // Signal 加密后的密文（Base64）
	MessageKey      string                 `json:"message_key,omitempty"`       // 消息唯一标识（去重）
	IsPreKey        bool                   `json:"is_prekey,omitempty"`         // 是否包含 PreKey Bundle
	ChatMessageType int                    `json:"chat_message_type,omitempty"` // 聊天消息类型: 1=文本 2=图片 3=视频 4=文件 5=音频
	Timestamp       int64                  `json:"timestamp"`                   // 时间戳
	Status          string                 `json:"status,omitempty"`            // 消息状态
	Error           string                 `json:"error,omitempty"`             // 错误信息
	Metadata        map[string]interface{} `json:"metadata,omitempty"`          // 加密的元数据
}

// ClientInfo 客户端连接信息
type ClientInfo struct {
	UserID      int64     // 用户 ID
	DeviceID    string    // 设备 ID
	ConnectedAt time.Time // 连接时间
	LastPing    time.Time // 最后心跳时间
}

// OfflineMessage 离线消息
type OfflineMessage struct {
	Message   *WebSocketMessage `json:"message"`
	QueuedAt  int64             `json:"queued_at"`
	ExpiresAt int64             `json:"expires_at"`
}

// ConnectionStats 连接统计
type ConnectionStats struct {
	TotalConnections  int64 // 总连接数
	ActiveConnections int64 // 活跃连接数
	MessagesSent      int64 // 发送消息数
	MessagesReceived  int64 // 接收消息数
	MessagesQueued    int64 // 排队消息数
	AverageLatency    int64 // 平均延迟（毫秒）
	PeakConnections   int64 // 峰值连接数
	LastUpdated       int64 // 最后更新时间
}

// Config WebSocket 配置
type Config struct {
	ReadBufferSize    int           // 读缓冲区大小
	WriteBufferSize   int           // 写缓冲区大小
	MaxMessageSize    int64         // 最大消息大小
	WriteWait         time.Duration // 写超时
	PongWait          time.Duration // Pong 超时
	PingPeriod        time.Duration // Ping 间隔
	MaxConnPerUser    int           // 每个用户最大连接数
	MessageQueueSize  int           // 消息队列大小
	OfflineExpiration time.Duration // 离线消息过期时间
	EnableCompression bool          // 是否启用压缩
}

// DefaultConfig 默认配置（优化为高并发）
func DefaultConfig() *Config {
	return &Config{
		ReadBufferSize:    4096,
		WriteBufferSize:   4096,
		MaxMessageSize:    512 * 1024, // 512KB
		WriteWait:         10 * time.Second,
		PongWait:          60 * time.Second,
		PingPeriod:        50 * time.Second,
		MaxConnPerUser:    5,                  // 每个用户最多 5 个设备
		MessageQueueSize:  256,                // 每个连接 256 条消息缓冲
		OfflineExpiration: 7 * 24 * time.Hour, // 离线消息保留 7 天
		EnableCompression: false,              // 禁用压缩提升性能
	}
}
