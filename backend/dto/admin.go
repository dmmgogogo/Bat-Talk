// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package dto

// 管理后台的请求和响应。响应里不能出现密文、密钥、推送 token 和配置里的敏感项，所以不直接返回模型。

// AdminLoginReq 管理员登录
type AdminLoginReq struct {
	Password     string `json:"password"`
	RevokeOthers bool   `json:"revoke_others"` // 同时让以前的会话都失效
}

// AdminConfirmReq 写操作的确认，要再填一次管理员密码
type AdminConfirmReq struct {
	Confirm       bool   `json:"confirm"`
	AdminPassword string `json:"admin_password"`
}

// AdminUserItem 用户列表的一项，手机号打码
type AdminUserItem struct {
	ID                 int64  `json:"id"`
	Username           string `json:"username"`
	Phone              string `json:"phone"`
	CreatedAt          int64  `json:"created_at"`
	LastLoginAt        int64  `json:"last_login_at"` // 0 表示没有
	DeviceCount        int    `json:"device_count"`
	HasPassword        bool   `json:"has_password"`
	Banned             bool   `json:"banned"`
	MustChangePassword bool   `json:"must_change_password"`
}

// AdminUserSearchResp 查找用户
type AdminUserSearchResp struct {
	Users   []AdminUserItem `json:"users"`
	HasMore bool            `json:"has_more"` // 结果超过一页，要输入得更具体
}

// AdminUserDetail 用户详情，手机号完整
type AdminUserDetail struct {
	AdminUserItem
	BannedAt              int64 `json:"banned_at"`
	PasswordSetAt         int64 `json:"password_set_at"`
	TempPasswordExpiresAt int64 `json:"temp_password_expires_at"`
}

// AdminResetPasswordResp 一次性密码只在这次响应里出现
type AdminResetPasswordResp struct {
	TempPassword string `json:"temp_password"`
	ExpiresAt    int64  `json:"expires_at"`
}

// AdminOverviewResp 概况，只有数量
type AdminOverviewResp struct {
	TotalUsers    int64 `json:"total_users"`
	OnlineUsers   int   `json:"online_users"`
	MessagesToday int64 `json:"messages_today"` // 单聊加群聊，不含通话记录
	CallsToday    int64 `json:"calls_today"`
	DayStart      int64 `json:"day_start"` // 「今天」从什么时候算起，按服务器时区
}

// UpgradeSettings 版本升级设置，/api/health 原样下发
type UpgradeSettings struct {
	Force             bool   `json:"force"`
	MinIOSVersion     string `json:"min_ios_version"`
	MinAndroidVersion string `json:"min_android_version"`
	MinMacOSVersion   string `json:"min_macos_version"`
	AppStoreURL       string `json:"app_store_url"`
	PlayStoreURL      string `json:"play_store_url"`
	Message           string `json:"message"`
}

// ReleasedVersions 管理员填的各端已发布版本，只用来核对最低版本有没有填得过高，不下发给客户端。空串表示没填
type ReleasedVersions struct {
	IOS     string `json:"released_ios_version"`
	Android string `json:"released_android_version"`
	MacOS   string `json:"released_macos_version"`
}

// AdminUpgradeReq 保存升级设置。打开强制升级或提高最低版本时要填管理员密码
type AdminUpgradeReq struct {
	UpgradeSettings
	ReleasedVersions
	Confirm       bool   `json:"confirm"`
	AdminPassword string `json:"admin_password"`
	// ConfirmAboveReleased 最低版本高于已发布版本（或没填已发布版本）时，必须明确确认
	ConfirmAboveReleased bool `json:"confirm_above_released"`
}

// AdminUpgradeResp 升级设置和来源
type AdminUpgradeResp struct {
	UpgradeSettings
	ReleasedVersions
	FromDB bool `json:"from_db"` // false 表示没有保存过，用的是配置文件的值
}

// AdminAuditItem 一条操作记录
type AdminAuditItem struct {
	ID        int64  `json:"id"`
	Action    string `json:"action"`
	IP        string `json:"ip"`
	Target    string `json:"target"`
	Before    string `json:"before"` // JSON，没有为空串
	After     string `json:"after"`
	CreatedAt int64  `json:"created_at"`
}

// AdminAuditResp 操作记录，按时间倒序
type AdminAuditResp struct {
	Logs    []AdminAuditItem `json:"logs"`
	HasMore bool             `json:"has_more"`
}
