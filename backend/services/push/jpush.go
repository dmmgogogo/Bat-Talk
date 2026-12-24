// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package push

import (
	"encoding/json"
	"fmt"

	"github.com/beego/beego/v2/core/logs"
	jpushclient "github.com/ylywyn/jpush-api-go-client"

	"secure-chat/models/auth"
)

// JPushService 极光推送服务
type JPushService struct {
	enabled        bool
	client         *jpushclient.PushClient
	appKey         string
	masterSecret   string
	apnsProduction bool // iOS 推送走生产 APNs（true）还是沙箱（false），由配置决定
}

// NewJPushService 创建极光推送服务
func NewJPushService(config *PushConfig) (*JPushService, error) {
	if !config.JPushEnabled {
		logs.Info("[JPush] 未启用极光推送服务")
		return &JPushService{enabled: false}, nil
	}

	// 验证配置
	if config.JPushAppKey == "" || config.JPushMasterSecret == "" {
		return nil, fmt.Errorf("极光推送配置不完整")
	}

	// 创建客户端
	client := jpushclient.NewPushClient(config.JPushMasterSecret, config.JPushAppKey)

	logs.Info("[JPush] 极光推送服务初始化成功")
	return &JPushService{
		enabled:        true,
		client:         client,
		appKey:         config.JPushAppKey,
		masterSecret:   config.JPushMasterSecret,
		apnsProduction: config.APNsProduction,
	}, nil
}

// SendNotification 发送推送通知（通过设备别名）
func (s *JPushService) SendNotification(deviceToken, title, body string, data map[string]interface{}) error {
	if !s.enabled {
		return fmt.Errorf("极光推送服务未启用")
	}

	// 构建推送负载
	payload := jpushclient.NewPushPayLoad()
	
	// 设置平台（全平台）
	payload.SetPlatform(&jpushclient.Platform{
		Os: "all",
	})

	// 设置目标设备（使用 Registration ID）
	audience := &jpushclient.Audience{}
	audience.SetID([]string{deviceToken})
	payload.SetAudience(audience)

	// 设置通知
	notice := &jpushclient.Notice{
		Alert: body,
	}
	
	// Android 通知
	notice.Android = &jpushclient.AndroidNotice{
		Alert: body,
		Title: title,
	}
	if data != nil {
		notice.Android.Extras = data
	}

	// iOS 通知
	notice.IOS = &jpushclient.IOSNotice{
		Alert: body,
		Sound: "default",
		Badge: "+1",
	}
	if data != nil {
		notice.IOS.Extras = data
	}

	payload.SetNotice(notice)

	// 设置选项
	payload.SetOptions(&jpushclient.Option{
		TimeLive:       86400, // 24小时过期
		ApnsProduction: s.apnsProduction,
	})

	// 发送推送
	bytes, err := payload.ToBytes()
	if err != nil {
		logs.Error("[JPush] 构建推送消息失败: %v", err)
		return err
	}

	result, err := s.client.Send(bytes)
	if err != nil {
		logs.Error("[JPush] 发送推送失败: %v", err)
		return err
	}

	// 解析结果
	var resultMap map[string]interface{}
	err = json.Unmarshal([]byte(result), &resultMap)
	if err != nil {
		logs.Error("[JPush] 解析推送结果失败: %v, 原始结果: %s", err, result)
		return err
	}

	// 检查是否成功
	if msgID, ok := resultMap["msg_id"]; ok {
		logs.Info("[JPush] 推送成功: Token=%.8s, MsgID=%v", deviceToken, msgID)
		return nil
	}

	// 检查错误
	if errCode, ok := resultMap["error"]; ok {
		logs.Error("[JPush] 推送失败: %v", errCode)
		return fmt.Errorf("推送失败: %v", errCode)
	}

	logs.Info("[JPush] 推送完成: Token=%.8s, Result=%s", deviceToken, result)
	return nil
}

// SendToUser 向用户的所有 Android 设备发送推送
func (s *JPushService) SendToUser(userID int64, title, body string, data map[string]interface{}) error {
	if !s.enabled {
		return fmt.Errorf("极光推送服务未启用")
	}

	// 获取用户的所有设备
	devices, err := auth.GetUserDevices(userID)
	if err != nil {
		return fmt.Errorf("获取用户设备失败: %v", err)
	}

	// 筛选 Android 设备
	var androidTokens []string
	for _, device := range devices {
		if device.DeviceType == DeviceTypeAndroid && device.PushToken != "" {
			androidTokens = append(androidTokens, device.PushToken)
		}
	}

	if len(androidTokens) == 0 {
		logs.Warn("[JPush] 用户 %d 没有 Android 设备或没有推送 token", userID)
		return nil
	}

	// 批量推送
	payload := jpushclient.NewPushPayLoad()
	
	// 设置平台
	payload.SetPlatform(&jpushclient.Platform{
		Os: "all",
	})

	// 设置目标设备
	audience := &jpushclient.Audience{}
	audience.SetID(androidTokens)
	payload.SetAudience(audience)

	// 设置通知
	notice := &jpushclient.Notice{
		Alert: body,
	}
	
	// Android 通知
	notice.Android = &jpushclient.AndroidNotice{
		Alert: body,
		Title: title,
	}
	if data != nil {
		notice.Android.Extras = data
	}

	// iOS 通知
	notice.IOS = &jpushclient.IOSNotice{
		Alert: body,
		Sound: "default",
		Badge: "+1",
	}
	if data != nil {
		notice.IOS.Extras = data
	}

	payload.SetNotice(notice)

	// 设置选项
	payload.SetOptions(&jpushclient.Option{
		TimeLive:       86400,
		ApnsProduction: s.apnsProduction,
	})

	// 发送推送
	bytes, err := payload.ToBytes()
	if err != nil {
		logs.Error("[JPush] 构建推送消息失败: %v", err)
		return err
	}

	result, err := s.client.Send(bytes)
	if err != nil {
		logs.Error("[JPush] 发送推送失败: %v", err)
		return err
	}

	// 解析结果
	var resultMap map[string]interface{}
	err = json.Unmarshal([]byte(result), &resultMap)
	if err != nil {
		logs.Error("[JPush] 解析推送结果失败: %v", err)
		return err
	}

	// 检查是否成功
	if msgID, ok := resultMap["msg_id"]; ok {
		logs.Info("[JPush] 向用户 %d 推送完成，共 %d 个设备，MsgID=%v", userID, len(androidTokens), msgID)
		return nil
	}

	logs.Warn("[JPush] 推送结果: %s", result)
	return nil
}

// IsEnabled 是否启用推送服务
func (s *JPushService) IsEnabled() bool {
	return s.enabled
}
