// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package push

import "fmt"

// PushService 推送服务接口
type PushService interface {
	// SendNotification 发送推送通知
	SendNotification(deviceToken, title, body string, data map[string]interface{}) error

	// SendToUser 向用户的所有设备发送推送
	SendToUser(userID int64, title, body string, data map[string]interface{}) error

	// IsEnabled 是否启用推送服务
	IsEnabled() bool
}

// PushNotification 推送通知结构
type PushNotification struct {
	Title string                 `json:"title"` // 通知标题
	Body  string                 `json:"body"`  // 通知内容
	Data  map[string]interface{} `json:"data"`  // 自定义数据
}

// CallPush 响铃来电推送的内容。没有名字、通话类型和密文
type CallPush struct {
	CallID   string // 32 位十六进制
	CallerID int64  // 主叫用户号
	CalleeID int64  // 被叫用户号。手机和当前登录的账号对不上就不响：token 可能还留在别的账号名下
	TTL      int    // 剩余响铃秒数，1 到 MaxCallPushTTL
}

// MaxCallPushTTL 剩余响铃秒数的上限，客户端把超出范围的推送当作不合规
const MaxCallPushTTL = 120

// validateTTL 到期的来电不能再发：苹果要求每条 VoIP 推送都上报来电，发出去就会响
func (c CallPush) validateTTL() error {
	if c.TTL < 1 || c.TTL > MaxCallPushTTL {
		return fmt.Errorf("剩余响铃秒数不合规: %d", c.TTL)
	}
	return nil
}

// PushConfig 推送服务配置
type PushConfig struct {
	Enabled bool `json:"enabled"` // 推送服务总开关

	// iOS APNs 配置
	APNsEnabled    bool   `json:"apns_enabled"`
	APNsKeyID      string `json:"apns_key_id"`
	APNsTeamID     string `json:"apns_team_id"`
	APNsKeyPath    string `json:"apns_key_path"`
	APNsBundleID   string `json:"apns_bundle_id"`
	APNsProduction bool   `json:"apns_production"`

	// 极光推送配置
	JPushEnabled      bool   `json:"jpush_enabled"`
	JPushAppKey       string `json:"jpush_app_key"`
	JPushMasterSecret string `json:"jpush_master_secret"`

	// Firebase Cloud Messaging 配置（HTTP v1）
	FCMEnabled            bool   `json:"fcm_enabled"`
	FCMProjectID          string `json:"fcm_project_id"`
	FCMServiceAccountPath string `json:"fcm_service_account_path"`

	// 来电推送开关，配置里默认都为 true
	CallVoIPEnabled bool `json:"call_voip_enabled"` // 关掉后无视 voip_token
	CallDataEnabled bool `json:"call_data_enabled"` // 关掉后无视 call_push
	CallFriendsOnly bool `json:"call_friends_only"` // 关掉后非好友的来电也响铃
}

// DeviceType 设备类型
const (
	DeviceTypeIOS     = "ios"
	DeviceTypeAndroid = "android"
)

// PushProvider 推送通道
const (
	PushProviderAuto  = "auto"
	PushProviderAPNS  = "apns"
	PushProviderFCM   = "fcm"
	PushProviderJPush = "jpush"
)

// PushPriority 推送优先级
const (
	PriorityHigh   = 10 // 高优先级（立即送达）
	PriorityNormal = 5  // 普通优先级
)
