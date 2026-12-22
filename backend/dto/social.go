package dto

// ============= 举报 =============

// ReportUserReq 举报用户请求
type ReportUserReq struct {
	ReportedUserID int64  `json:"reported_user_id" valid:"Required"`
	MessageID      *int64 `json:"message_id"`                                                    // 可选：关联消息ID
	Reason         string `json:"reason" valid:"Required;In(spam,harassment,inappropriate,other)"` // 举报原因
	Description    string `json:"description" valid:"MaxSize(500)"`                               // 详细描述
}

// ============= 好友管理 =============

// SendFriendRequestReq 发送好友请求
type SendFriendRequestReq struct {
	FriendID int64  `json:"friend_id" valid:"Required"`
	Message  string `json:"message" valid:"MaxSize(200)"`
}

// AcceptFriendRequestReq 接受好友请求
type AcceptFriendRequestReq struct {
	FriendID int64 `json:"friend_id" valid:"Required"`
}

// RejectFriendRequestReq 拒绝好友请求
type RejectFriendRequestReq struct {
	FriendID int64 `json:"friend_id" valid:"Required"`
}

// DeleteFriendReq 删除好友
type DeleteFriendReq struct {
	FriendID int64 `json:"friend_id" valid:"Required"`
}

// BlockFriendReq 屏蔽好友
type BlockFriendReq struct {
	FriendID int64 `json:"friend_id" valid:"Required"`
}

// FriendInfo 好友信息
type FriendInfo struct {
	UserID      int64  `json:"user_id"`
	Username    string `json:"username"`
	Nickname    string `json:"nickname,omitempty"`
	Avatar      string `json:"avatar,omitempty"`
	Status      string `json:"status"`       // pending, accepted, blocked, deleted
	IsInitiator bool   `json:"is_initiator"` // 是否是发起方
	Message     string `json:"message,omitempty"`
	CreatedAt   int64  `json:"created_at"`
}

// FriendListResp 好友列表响应
type FriendListResp struct {
	Friends []*FriendInfo `json:"friends"`
	Total   int           `json:"total"`
}

// ============= 群组管理 =============

// CreateGroupReq 创建群组请求
type CreateGroupReq struct {
	GroupName   string `json:"group_name" valid:"Required;MaxSize(100)"`
	Description string `json:"description" valid:"MaxSize(500)"`
	Avatar      string `json:"avatar" valid:"MaxSize(500)"`
	IsPrivate   bool   `json:"is_private"`
}

// UpdateGroupReq 更新群组请求
type UpdateGroupReq struct {
	GroupName   string `json:"group_name" valid:"MaxSize(100)"`
	Description string `json:"description" valid:"MaxSize(500)"`
	Avatar      string `json:"avatar" valid:"MaxSize(500)"`
}

// JoinGroupReq 加入群组请求
type JoinGroupReq struct {
	GroupID    int64  `json:"group_id" valid:"Required"`
	InviteCode string `json:"invite_code"` // 私密群组需要
}

// InviteMemberReq 邀请成员请求
type InviteMemberReq struct {
	GroupID int64   `json:"group_id" valid:"Required"`
	UserIDs []int64 `json:"user_ids" valid:"Required"`
}

// RemoveMemberReq 移除成员请求
type RemoveMemberReq struct {
	GroupID int64 `json:"group_id" valid:"Required"`
	UserID  int64 `json:"user_id" valid:"Required"`
}

// UpdateMemberRoleReq 更新成员角色请求
type UpdateMemberRoleReq struct {
	GroupID int64  `json:"group_id" valid:"Required"`
	UserID  int64  `json:"user_id" valid:"Required"`
	Role    string `json:"role" valid:"Required;In(admin,member)"` // admin, member (owner 不能更改)
}

// MuteMemberReq 禁言成员请求
type MuteMemberReq struct {
	GroupID  int64 `json:"group_id" valid:"Required"`
	UserID   int64 `json:"user_id" valid:"Required"`
	Duration int64 `json:"duration" valid:"Required;Min(60)"` // 禁言时长（秒）
}

// GroupInfo 群组信息
type GroupInfo struct {
	ID          int64  `json:"id"`
	GroupName   string `json:"group_name"`
	Description string `json:"description,omitempty"`
	Avatar      string `json:"avatar,omitempty"`
	OwnerID     int64  `json:"owner_id"`
	MemberCount int    `json:"member_count"`
	MaxMembers  int    `json:"max_members"`
	IsPrivate   bool   `json:"is_private"`
	InviteCode  string `json:"invite_code,omitempty"`
	MyRole      string `json:"my_role,omitempty"`      // 当前用户的角色
	IsMuted     bool   `json:"is_muted,omitempty"`     // 当前用户是否被禁言
	UnreadCount int64  `json:"unread_count,omitempty"` // 未读消息数
	CreatedAt   int64  `json:"created_at"`
}

// GroupMemberInfo 群组成员信息
type GroupMemberInfo struct {
	UserID     int64  `json:"user_id"`
	Username   string `json:"username"`
	Nickname   string `json:"nickname,omitempty"` // 群昵称
	Avatar     string `json:"avatar,omitempty"`
	Role       string `json:"role"` // owner, admin, member
	JoinedAt   int64  `json:"joined_at"`
	MutedUntil *int64 `json:"muted_until,omitempty"` // 禁言截止时间
	IsMuted    bool   `json:"is_muted"`              // 是否被禁言
}

// GroupMemberListResp 群组成员列表响应
type GroupMemberListResp struct {
	Members []*GroupMemberInfo `json:"members"`
	Total   int                `json:"total"`
}

// ============= 群组密钥 =============

// DistributeGroupKeyReq 分发群密钥请求
type DistributeGroupKeyReq struct {
	GroupID    int64                    `json:"group_id" valid:"Required"`
	KeyVersion int                     `json:"key_version" valid:"Required;Min(1)"`
	Keys       []GroupKeyDistribution  `json:"keys" valid:"Required"`
}

// GroupKeyDistribution 单个成员的密钥分发记录
type GroupKeyDistribution struct {
	UserID       int64  `json:"user_id" valid:"Required"`
	EncryptedKey string `json:"encrypted_key" valid:"Required"`
}

// RerequestGroupKeyReq 重新申请群密钥请求
type RerequestGroupKeyReq struct {
	GroupID int64 `json:"group_id" valid:"Required"`
}

// GroupKeyRejection 没有保存的包裹
type GroupKeyRejection struct {
	UserID int64 `json:"user_id"`
	// Reason 取值：invalid、not_member、owner_only、overwrite_forbidden、save_failed
	Reason string `json:"reason"`
}

// DistributeGroupKeyResp 分发群密钥响应
type DistributeGroupKeyResp struct {
	Saved            []int64             `json:"saved"`
	Rejected         []GroupKeyRejection `json:"rejected"`
	DistributedCount int                 `json:"distributed_count"` // 旧版客户端读这个字段
}

// FetchGroupKeyResp 获取群密钥响应
type FetchGroupKeyResp struct {
	GroupID           int64  `json:"group_id"`
	EncryptedKey      string `json:"encrypted_key"`
	DistributorUserID int64  `json:"distributor_user_id"`
	KeyVersion        int    `json:"key_version"`
}

// GroupKeyStatusResp 群密钥状态响应
type GroupKeyStatusResp struct {
	GroupID            int64   `json:"group_id"`
	KeyVersion         int     `json:"key_version"`
	MembersWithoutKey  []int64 `json:"members_without_key"`
}

// ============= 群组消息 =============

// SendGroupMessageReq 发送群组消息请求
type SendGroupMessageReq struct {
	GroupID           int64  `json:"group_id" valid:"Required"`
	MessageType       int    `json:"message_type" valid:"Required;Range(1,6)"` // 1=文本, 2=图片, 3=文件, 4=语音, 5=视频, 6=系统消息
	Ciphertext        string `json:"ciphertext" valid:"Required"`              // Base64 编码的加密消息
	MessageKey        string `json:"message_key" valid:"Required"`
	EncryptedMetadata string `json:"encrypted_metadata"` // Base64 编码的加密元数据
}

// SendGroupMessageResp 发送群组消息响应
type SendGroupMessageResp struct {
	MessageID  int64  `json:"message_id"`
	MessageKey string `json:"message_key"`
	SentAt     int64  `json:"sent_at"`
	Status     string `json:"status"`
}

// GetGroupMessagesReq 获取群组消息请求
type GetGroupMessagesReq struct {
	GroupID int64 `json:"group_id" valid:"Required"`
	Limit   int   `json:"limit" valid:"Range(1,100)"`
	Offset  int   `json:"offset" valid:"Min(0)"`
}

// GroupMessageInfo 群组消息信息
type GroupMessageInfo struct {
	ID                int64  `json:"id"`
	GroupID           int64  `json:"group_id"`
	FromUserID        int64  `json:"from_user_id"`
	FromUsername      string `json:"from_username"`
	FromDisplayName   string `json:"from_display_name"`
	MessageType       int    `json:"message_type"`
	Ciphertext        string `json:"ciphertext"` // Base64 编码
	MessageKey        string `json:"message_key"`
	EncryptedMetadata string `json:"encrypted_metadata,omitempty"` // Base64 编码
	IsRecalled        bool   `json:"is_recalled"`
	ReadCount         int64  `json:"read_count,omitempty"` // 已读人数
	SentAt            int64  `json:"sent_at"`
}

// GroupMessageListResp 群组消息列表响应
type GroupMessageListResp struct {
	Messages []*GroupMessageInfo `json:"messages"`
	Total    int                 `json:"total"`
}

// RecallGroupMessageReq 撤回群组消息请求
type RecallGroupMessageReq struct {
	GroupID   int64 `json:"group_id" valid:"Required"`
	MessageID int64 `json:"message_id" valid:"Required"`
}

// MarkGroupMessageReadReq 标记群组消息已读请求
type MarkGroupMessageReadReq struct {
	GroupID   int64 `json:"group_id" valid:"Required"`
	MessageID int64 `json:"message_id" valid:"Required"`
}
