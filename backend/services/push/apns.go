// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package push

import (
	"crypto/ecdsa"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"fmt"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/beego/beego/v2/core/logs"
	"github.com/golang-jwt/jwt/v4"
	"github.com/sideshow/apns2"
	"github.com/sideshow/apns2/payload"
	"github.com/sideshow/apns2/token"

	"secure-chat/models/auth"
	"secure-chat/utils"
)

// apnsTimeout 一条推送最多等多久。依赖库默认 60 秒，来电推送会拖住排在后面的「结束」推送
const apnsTimeout = 8 * time.Second

// ErrPushTokenInvalid 苹果说这个 token 已失效或不是它发的，再发也没有用
var ErrPushTokenInvalid = errors.New("推送 token 已失效")

// APNsService iOS APNs 推送服务
type APNsService struct {
	enabled    bool
	client     *apns2.Client
	bundleID   string
	production bool
}

// NewAPNsService 创建 APNs 推送服务
func NewAPNsService(config *PushConfig) (*APNsService, error) {
	if !config.APNsEnabled {
		logs.Info("[APNs] 未启用 APNs 推送服务")
		return &APNsService{enabled: false}, nil
	}

	// 验证配置
	if config.APNsKeyID == "" || config.APNsTeamID == "" || config.APNsKeyPath == "" || config.APNsBundleID == "" {
		return nil, fmt.Errorf("APNs 配置不完整")
	}

	// 读取 .p8 密钥文件
	authKey, err := token.AuthKeyFromFile(config.APNsKeyPath)
	if err != nil {
		return nil, fmt.Errorf("读取 APNs 密钥文件失败: %v", err)
	}

	// 创建 token
	authToken := &token.Token{
		AuthKey: authKey,
		KeyID:   config.APNsKeyID,
		TeamID:  config.APNsTeamID,
	}

	// 创建客户端
	var client *apns2.Client
	if config.APNsProduction {
		client = apns2.NewTokenClient(authToken).Production()
		logs.Info("[APNs] 使用生产环境")
	} else {
		client = apns2.NewTokenClient(authToken).Development()
		logs.Info("[APNs] 使用开发环境")
	}

	client.HTTPClient.Timeout = apnsTimeout

	logs.Info("[APNs] APNs 推送服务初始化成功")
	return &APNsService{
		enabled:    true,
		client:     client,
		bundleID:   config.APNsBundleID,
		production: config.APNsProduction,
	}, nil
}

// SendNotification 发送推送通知
func (s *APNsService) SendNotification(deviceToken, title, body string, data map[string]interface{}) error {
	if !s.enabled {
		return fmt.Errorf("APNs 推送服务未启用")
	}

	// 构建 payload
	pl := payload.NewPayload().
		AlertTitle(title).
		AlertBody(body).
		Sound("default").
		MutableContent().
		Badge(1)

	// 添加自定义数据
	if data != nil {
		for key, value := range data {
			pl.Custom(key, value)
		}
	}

	notification := &apns2.Notification{
		DeviceToken: deviceToken,
		Topic:       s.bundleID,
		Payload:     pl,
		PushType:    apns2.PushTypeAlert,
		Priority:    apns2.PriorityHigh,
		Expiration:  time.Now().Add(24 * time.Hour),
	}
	return s.push(notification)
}

// callRingSound 备选推送的长铃声，文件在 iOS 应用包里
const callRingSound = "call_ring.caf"

// SendVoIP 发送 VoIP 来电推送。voipToken 是 PushKit token，和普通推送 token 不通用
func (s *APNsService) SendVoIP(voipToken string, call CallPush) error {
	if !s.enabled {
		return fmt.Errorf("APNs 推送服务未启用")
	}
	if err := call.validateTTL(); err != nil {
		return err
	}
	return s.push(&apns2.Notification{
		DeviceToken: voipToken,
		Topic:       s.bundleID + ".voip",
		Payload: payload.NewPayload().
			Custom("t", "call").
			Custom("v", 1).
			Custom("call_id", call.CallID).
			Custom("from", call.CallerID).
			Custom("to", strconv.FormatInt(call.CalleeID, 10)).
			Custom("ttl", call.TTL),
		PushType:   apns2.PushTypeVOIP,
		Priority:   apns2.PriorityHigh,
		Expiration: time.Now().Add(time.Duration(call.TTL) * time.Second),
	})
}

// SendCallFallback 不用 VoIP 推送时的来电通知：长铃声、能穿过专注模式、响铃到期后不再送达。
// deviceToken 是普通推送 token
func (s *APNsService) SendCallFallback(deviceToken, title, body string, call CallPush) error {
	if !s.enabled {
		return fmt.Errorf("APNs 推送服务未启用")
	}
	if err := call.validateTTL(); err != nil {
		return err
	}
	pl := callFallbackPayload(title, body, call).
		Sound(callRingSound).
		InterruptionLevel(payload.InterruptionLevelTimeSensitive)
	return s.pushCallFallback(deviceToken, call.CallID, pl, time.Duration(call.TTL)*time.Second)
}

// SendCallFallbackEnded 来电结束后用同一个折叠号替换掉 SendCallFallback 那条通知，没有声音。不看 call.TTL
func (s *APNsService) SendCallFallbackEnded(deviceToken, title, body string, call CallPush) error {
	if !s.enabled {
		return fmt.Errorf("APNs 推送服务未启用")
	}
	return s.pushCallFallback(deviceToken, call.CallID, callFallbackPayload(title, body, call), 24*time.Hour)
}

func callFallbackPayload(title, body string, call CallPush) *payload.Payload {
	return payload.NewPayload().
		AlertTitle(title).
		AlertBody(body).
		MutableContent().
		Badge(1).
		Custom("type", "call").
		Custom("call_id", call.CallID).
		Custom("from_user_id", call.CallerID).
		Custom("to", strconv.FormatInt(call.CalleeID, 10))
}

func (s *APNsService) pushCallFallback(deviceToken, callID string, pl *payload.Payload, ttl time.Duration) error {
	return s.push(&apns2.Notification{
		DeviceToken: deviceToken,
		Topic:       s.bundleID,
		CollapseID:  callID,
		Payload:     pl,
		PushType:    apns2.PushTypeAlert,
		Priority:    apns2.PriorityHigh,
		Expiration:  time.Now().Add(ttl),
	})
}

// push 发送并检查结果，日志和错误里不带完整的推送 token
func (s *APNsService) push(notification *apns2.Notification) error {
	deviceToken := notification.DeviceToken
	if deviceToken == "" {
		return fmt.Errorf("设备 token 为空")
	}

	// 发送推送
	res, err := s.client.Push(notification)
	if err != nil {
		// 网络错误的文本里带请求地址，地址末尾是完整的推送 token
		err = errors.New(strings.ReplaceAll(err.Error(), deviceToken, "<token>"))
		logs.Error("[APNs] 发送推送失败: %v", err)
		return err
	}

	// 检查结果
	if res.StatusCode != 200 {
		logs.Error("[APNs] 推送失败，状态码: %d, 原因: %s", res.StatusCode, res.Reason)
		if res.StatusCode == http.StatusGone || res.Reason == apns2.ReasonBadDeviceToken {
			return fmt.Errorf("%w: %s", ErrPushTokenInvalid, res.Reason)
		}
		return fmt.Errorf("推送失败: %s", res.Reason)
	}

	logs.Info("[APNs] 推送成功: Token=%.8s, ApnsID=%s", deviceToken, res.ApnsID)
	return nil
}

// SendToUser 向用户的所有 iOS 设备发送推送
func (s *APNsService) SendToUser(userID int64, title, body string, data map[string]interface{}) error {
	if !s.enabled {
		return fmt.Errorf("APNs 推送服务未启用")
	}

	// 获取用户的所有设备
	devices, err := auth.GetUserDevices(userID)
	if err != nil {
		return fmt.Errorf("获取用户设备失败: %v", err)
	}

	// 筛选 iOS 设备
	var errors []string
	successCount := 0

	for _, device := range devices {
		if device.DeviceType != DeviceTypeIOS {
			continue
		}

		if device.PushToken == "" {
			logs.Warn("[APNs] 设备 %s 没有推送 token，跳过", utils.ShortDeviceID(device.DeviceID))
			continue
		}

		err := s.SendNotification(device.PushToken, title, body, data)
		if err != nil {
			errors = append(errors, fmt.Sprintf("设备 %s: %v", device.DeviceID, err))
		} else {
			successCount++
		}
	}

	if len(errors) > 0 {
		logs.Warn("[APNs] 部分设备推送失败: %v", errors)
	}

	logs.Info("[APNs] 向用户 %d 推送完成，成功 %d 个设备", userID, successCount)
	return nil
}

// IsEnabled 是否启用推送服务
func (s *APNsService) IsEnabled() bool {
	return s.enabled
}

// parseP8Key 解析 .p8 密钥文件（备用方法）
func parseP8Key(keyPath string) (*ecdsa.PrivateKey, error) {
	keyData, err := os.ReadFile(keyPath)
	if err != nil {
		return nil, err
	}

	block, _ := pem.Decode(keyData)
	if block == nil {
		return nil, fmt.Errorf("无法解析 PEM 格式")
	}

	key, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, err
	}

	ecdsaKey, ok := key.(*ecdsa.PrivateKey)
	if !ok {
		return nil, fmt.Errorf("密钥不是 ECDSA 私钥")
	}

	return ecdsaKey, nil
}

// generateJWT 生成 APNs JWT token（备用方法）
func generateJWT(keyID, teamID string, authKey *ecdsa.PrivateKey) (string, error) {
	claims := jwt.MapClaims{
		"iss": teamID,
		"iat": time.Now().Unix(),
	}

	token := jwt.NewWithClaims(jwt.SigningMethodES256, claims)
	token.Header["kid"] = keyID

	return token.SignedString(authKey)
}
