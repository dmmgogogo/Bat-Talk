package push

import (
	"fmt"
	"strings"

	"github.com/beego/beego/v2/core/logs"

	"secure-chat/models/auth"
	"secure-chat/utils"
)

// Manager 推送管理器（统一推送接口）
type Manager struct {
	enabled      bool
	apnsService  *APNsService
	fcmService   *FCMService
	jpushService *JPushService
}

var globalManager *Manager

// InitPushManager 初始化推送管理器
func InitPushManager(config *PushConfig) error {
	if !config.Enabled {
		logs.Info("[Push] 推送服务未启用")
		globalManager = &Manager{enabled: false}
		return nil
	}

	logs.Info("[Push] 正在初始化推送服务...")

	// 初始化 APNs 服务
	apnsService, err := NewAPNsService(config)
	if err != nil {
		logs.Error("[Push] APNs 服务初始化失败: %v", err)
		return err
	}

	// 初始化极光推送服务
	jpushService, err := NewJPushService(config)
	if err != nil {
		logs.Error("[Push] 极光推送服务初始化失败: %v", err)
		return err
	}

	// 初始化 FCM 推送服务
	fcmService, err := NewFCMService(config)
	if err != nil {
		logs.Error("[Push] FCM 服务初始化失败: %v", err)
		return err
	}

	globalManager = &Manager{
		enabled:      true,
		apnsService:  apnsService,
		fcmService:   fcmService,
		jpushService: jpushService,
	}

	logs.Info("[Push] 推送服务初始化成功 (APNs: %v, FCM: %v, JPush: %v)", apnsService.IsEnabled(), fcmService.IsEnabled(), jpushService.IsEnabled())
	return nil
}

// GetManager 获取推送管理器
func GetManager() *Manager {
	if globalManager == nil {
		globalManager = &Manager{enabled: false}
	}
	return globalManager
}

// IsEnabled 推送服务是否启用
func (m *Manager) IsEnabled() bool {
	return m.enabled
}

// SendToDevice 向指定设备发送推送
func (m *Manager) SendToDevice(deviceID, title, body string, data map[string]interface{}) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	// 获取设备信息
	device, err := auth.GetDeviceByID(deviceID)
	if err != nil {
		return fmt.Errorf("获取设备信息失败: %v", err)
	}

	if device.PushToken == "" {
		logs.Warn("[Push] 设备 %s (user=%d, type=%s) 没有推送 token，跳过推送", utils.ShortDeviceID(deviceID), device.UserID, device.DeviceType)
		return nil
	}

	return m.sendToDeviceRecord(device, title, body, data)
}

// SendToUser 向用户的所有设备发送推送
func (m *Manager) SendToUser(userID int64, title, body string, data map[string]interface{}) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	// 获取用户的所有设备
	devices, err := auth.GetUserDevices(userID)
	if err != nil {
		return fmt.Errorf("获取用户设备失败: %v", err)
	}

	if len(devices) == 0 {
		logs.Warn("[Push] 用户 %d 没有活跃设备", userID)
		return nil
	}

	var errors []string
	sent, skipped := 0, 0
	for _, device := range devices {
		// 没有 token 的设备以前是静默 continue，线上因此完全看不到"推送被跳过"的信号。
		// 这里是每条消息都会走的热路径，明细只打 Debug，汇总计数走下面的 Info。
		if device.PushToken == "" {
			skipped++
			logs.Debug("[Push] 用户 %d 的 %s 设备(%s) 没有推送 token，跳过推送", userID, device.DeviceType, utils.ShortDeviceID(device.DeviceID))
			continue
		}
		if err := m.sendToDeviceRecord(device, title, body, data); err != nil {
			errors = append(errors, fmt.Sprintf("%s(%s): %v", device.DeviceID, device.PushProvider, err))
			continue
		}
		sent++
	}

	if len(errors) > 0 {
		logs.Warn("[Push] 部分推送失败: %v", errors)
	}

	logs.Info("[Push] 向用户 %d 推送完成: 成功 %d, 跳过(无 token) %d, 失败 %d", userID, sent, skipped, len(errors))
	return nil
}

// SendMessageNotification 发送消息通知（兼容旧调用）
func (m *Manager) SendMessageNotification(toUserID int64, fromUsername, messagePreview string) error {
	return m.SendChatNotification(toUserID, 0, 0, fromUsername, messagePreview)
}

// SendCallNotification 发送来电推送通知
// data 携带 type=call，前端收到后只重连 WebSocket，不跳转聊天页
func (m *Manager) SendCallNotification(toUserID int64, callerUserID int64, callerName string) error {
	if !m.enabled {
		return nil
	}

	title, body := callNotificationText(callerName)
	data := map[string]interface{}{
		"type":         "call",
		"from_user_id": callerUserID,
	}

	return m.SendToUser(toUserID, title, body, data)
}

// callNotificationText 来电推送的标题和正文。服务器不知道是语音还是视频，正文不写类型
func callNotificationText(callerName string) (title, body string) {
	if strings.TrimSpace(callerName) == "" {
		callerName = "新联系人"
	}
	return "来电", fmt.Sprintf("%s 邀请你通话", callerName)
}

// SendChatNotification 发送聊天通知（包含跳转元数据）
func (m *Manager) SendChatNotification(
	toUserID int64,
	fromUserID int64,
	conversationID int64,
	fromUsername,
	messagePreview string,
) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	var title, body string
	if auth.IsNotificationPreviewEnabled(toUserID) {
		title = fromUsername
		body = messagePreview
	} else {
		title = "新消息"
		body = "您收到一条新消息"
	}

	// 自定义数据
	data := map[string]interface{}{
		"type":          "message",
		"from_username": fromUsername,
	}
	if fromUserID > 0 {
		data["from_user_id"] = fromUserID
	}
	if conversationID > 0 {
		data["conversation_id"] = conversationID
	}

	return m.SendToUser(toUserID, title, body, data)
}

// SendFriendRequestNotification 发送好友请求推送
func (m *Manager) SendFriendRequestNotification(toUserID, fromUserID int64, fromUsername string) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	title := "新的好友请求"
	body := fmt.Sprintf("%s 请求添加你为好友", fromUsername)
	data := map[string]interface{}{
		"type":          "friend_request",
		"from_user_id":  fromUserID,
		"from_username": fromUsername,
	}

	return m.SendToUser(toUserID, title, body, data)
}

// SendFriendAcceptedNotification 发送好友请求被接受推送
func (m *Manager) SendFriendAcceptedNotification(toUserID, fromUserID int64, fromUsername string) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	title := "好友请求已通过"
	body := fmt.Sprintf("%s 已同意你的好友请求", fromUsername)
	data := map[string]interface{}{
		"type":          "friend_accepted",
		"from_user_id":  fromUserID,
		"from_username": fromUsername,
	}

	return m.SendToUser(toUserID, title, body, data)
}

// SendFriendRejectedNotification 发送好友请求被拒绝推送
func (m *Manager) SendFriendRejectedNotification(toUserID, fromUserID int64, fromUsername string) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	title := "好友请求被拒绝"
	body := fmt.Sprintf("%s 拒绝了你的好友请求", fromUsername)
	data := map[string]interface{}{
		"type":          "friend_rejected",
		"from_user_id":  fromUserID,
		"from_username": fromUsername,
	}

	return m.SendToUser(toUserID, title, body, data)
}

// SendGroupMessageNotification 发送群消息推送
func (m *Manager) SendGroupMessageNotification(toUserID, fromUserID, groupID int64, fromUsername string) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	var title, body string
	if auth.IsNotificationPreviewEnabled(toUserID) {
		title = "群消息"
		body = fmt.Sprintf("%s 在群里发来新消息", fromUsername)
	} else {
		title = "新消息"
		body = "您收到一条新消息"
	}
	data := map[string]interface{}{
		"type":          "group_message",
		"group_id":      groupID,
		"from_user_id":  fromUserID,
		"from_username": fromUsername,
	}

	return m.SendToUser(toUserID, title, body, data)
}

func (m *Manager) sendToDeviceRecord(device *auth.Device, title, body string, data map[string]interface{}) error {
	provider := normalizeProvider(device.DeviceType, device.PushProvider)
	switch provider {
	case PushProviderAPNS:
		if m.apnsService != nil && m.apnsService.IsEnabled() {
			return m.apnsService.SendNotification(device.PushToken, title, body, data)
		}
		return fmt.Errorf("APNs 服务未启用")
	case PushProviderJPush:
		if m.jpushService != nil && m.jpushService.IsEnabled() {
			return m.jpushService.SendNotification(device.PushToken, title, body, data)
		}
		return fmt.Errorf("JPush 服务未启用")
	case PushProviderFCM:
		if m.fcmService != nil && m.fcmService.IsEnabled() {
			return m.fcmService.SendNotification(device.PushToken, title, body, data)
		}
		return fmt.Errorf("FCM 服务未启用")
	default:
		return fmt.Errorf("不支持的推送通道: %s", provider)
	}
}

func normalizeProvider(deviceType, provider string) string {
	p := strings.ToLower(strings.TrimSpace(provider))
	if p == "" || p == PushProviderAuto {
		switch strings.ToLower(strings.TrimSpace(deviceType)) {
		case DeviceTypeIOS:
			return PushProviderAPNS
		case DeviceTypeAndroid:
			return PushProviderFCM
		default:
			return PushProviderJPush
		}
	}
	return p
}

// SendSystemNotification 发送系统通知
func (m *Manager) SendSystemNotification(userID int64, title, body string) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	data := map[string]interface{}{
		"type": "system",
	}

	return m.SendToUser(userID, title, body, data)
}
