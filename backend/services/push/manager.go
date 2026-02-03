package push

import (
	"fmt"

	"github.com/beego/beego/v2/core/logs"

	"secure-chat/models/auth"
)

// Manager 推送管理器（统一推送接口）
type Manager struct {
	enabled      bool
	apnsService  *APNsService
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

	globalManager = &Manager{
		enabled:      true,
		apnsService:  apnsService,
		jpushService: jpushService,
	}

	logs.Info("[Push] 推送服务初始化成功 (APNs: %v, JPush: %v)", apnsService.IsEnabled(), jpushService.IsEnabled())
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
		logs.Warn("[Push] 设备 %s 没有推送 token，跳过推送", deviceID)
		return nil
	}

	// 根据设备类型选择推送服务
	switch device.DeviceType {
	case DeviceTypeIOS:
		if m.apnsService != nil && m.apnsService.IsEnabled() {
			return m.apnsService.SendNotification(device.PushToken, title, body, data)
		}
		logs.Warn("[Push] APNs 服务未启用")

	case DeviceTypeAndroid:
		if m.jpushService != nil && m.jpushService.IsEnabled() {
			return m.jpushService.SendNotification(device.PushToken, title, body, data)
		}
		logs.Warn("[Push] 极光推送服务未启用")

	default:
		return fmt.Errorf("不支持的设备类型: %s", device.DeviceType)
	}

	return nil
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

	// 分别向 iOS 和 Android 设备推送
	var errors []string

	// iOS 设备推送
	if m.apnsService != nil && m.apnsService.IsEnabled() {
		err := m.apnsService.SendToUser(userID, title, body, data)
		if err != nil {
			errors = append(errors, fmt.Sprintf("APNs: %v", err))
		}
	}

	// Android 设备推送
	if m.jpushService != nil && m.jpushService.IsEnabled() {
		err := m.jpushService.SendToUser(userID, title, body, data)
		if err != nil {
			errors = append(errors, fmt.Sprintf("JPush: %v", err))
		}
	}

	if len(errors) > 0 {
		logs.Warn("[Push] 部分推送失败: %v", errors)
	}

	logs.Info("[Push] 向用户 %d 推送完成", userID)
	return nil
}

// SendMessageNotification 发送消息通知（专门用于聊天消息）
func (m *Manager) SendMessageNotification(toUserID int64, fromUsername, messagePreview string) error {
	if !m.enabled {
		logs.Debug("[Push] 推送服务未启用，跳过推送")
		return nil
	}

	// 构建推送内容
	title := "新消息"
	body := fmt.Sprintf("%s: %s", fromUsername, messagePreview)

	// 自定义数据
	data := map[string]interface{}{
		"type":          "message",
		"from_username": fromUsername,
	}

	return m.SendToUser(toUserID, title, body, data)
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

// CheckOnlineStatus 检查用户是否在线（通过最后活跃时间判断）
func (m *Manager) CheckOnlineStatus(userID int64) (bool, error) {
	devices, err := auth.GetUserDevices(userID)
	if err != nil {
		return false, err
	}

	// 如果有任何设备在 5 分钟内活跃，则认为在线
	for _, device := range devices {
		if device.LastSeenAt != nil {
			// TODO: 实现更精确的在线判断逻辑
			// 这里可以结合 WebSocket 连接状态
			logs.Debug("[Push] 设备 %s 最后活跃时间: %v", device.DeviceID, device.LastSeenAt)
		}
	}

	return false, nil
}
