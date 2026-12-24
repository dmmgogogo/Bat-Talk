// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package push

import (
	"bytes"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/beego/beego/v2/core/logs"

	"secure-chat/models/auth"
)

const (
	fcmScope = "https://www.googleapis.com/auth/firebase.messaging"
)

type serviceAccount struct {
	ProjectID   string `json:"project_id"`
	ClientEmail string `json:"client_email"`
	PrivateKey  string `json:"private_key"`
	TokenURI    string `json:"token_uri"`
}

type fcmV1Message struct {
	Message struct {
		Token        string            `json:"token"`
		Notification map[string]string `json:"notification,omitempty"`
		Data         map[string]string `json:"data,omitempty"`
		Android      map[string]interface{} `json:"android,omitempty"`
	} `json:"message"`
}

type fcmAccessTokenResp struct {
	AccessToken string `json:"access_token"`
	ExpiresIn   int64  `json:"expires_in"`
	TokenType   string `json:"token_type"`
}

// FCMService Firebase Cloud Messaging 推送服务（HTTP v1）
type FCMService struct {
	enabled    bool
	projectID  string
	tokenURI   string
	clientMail string
	privateKey *rsa.PrivateKey

	httpClient *http.Client

	mu           sync.Mutex
	cachedToken  string
	tokenExpires time.Time
}

// NewFCMService 创建 FCM 推送服务
func NewFCMService(config *PushConfig) (*FCMService, error) {
	if !config.FCMEnabled {
		logs.Info("[FCM] 未启用 FCM 推送服务")
		return &FCMService{enabled: false}, nil
	}

	if config.FCMServiceAccountPath == "" {
		return nil, fmt.Errorf("FCM 配置不完整：缺少 fcm_service_account_path")
	}

	raw, err := os.ReadFile(config.FCMServiceAccountPath)
	if err != nil {
		return nil, fmt.Errorf("读取 FCM service account 失败: %v", err)
	}

	var sa serviceAccount
	if err := json.Unmarshal(raw, &sa); err != nil {
		return nil, fmt.Errorf("解析 FCM service account 失败: %v", err)
	}

	projectID := strings.TrimSpace(config.FCMProjectID)
	if projectID == "" {
		projectID = strings.TrimSpace(sa.ProjectID)
	}
	if projectID == "" || sa.ClientEmail == "" || sa.PrivateKey == "" {
		return nil, fmt.Errorf("FCM 配置不完整：project_id/client_email/private_key 缺失")
	}

	tokenURI := strings.TrimSpace(sa.TokenURI)
	if tokenURI == "" {
		tokenURI = "https://oauth2.googleapis.com/token"
	}

	pk, err := parseRSAPrivateKeyFromPEM(sa.PrivateKey)
	if err != nil {
		return nil, fmt.Errorf("解析 FCM 私钥失败: %v", err)
	}

	logs.Info("[FCM] FCM v1 推送服务初始化成功: project=%s", projectID)
	return &FCMService{
		enabled:      true,
		projectID:    projectID,
		tokenURI:     tokenURI,
		clientMail:   sa.ClientEmail,
		privateKey:   pk,
		httpClient:   &http.Client{Timeout: 10 * time.Second},
		tokenExpires: time.Time{},
	}, nil
}

// SendNotification 发送单设备推送
func (s *FCMService) SendNotification(deviceToken, title, body string, data map[string]interface{}) error {
	if !s.enabled {
		return fmt.Errorf("FCM 推送服务未启用")
	}
	// FCM v1 API 要求 data 所有 value 必须是 string
	strData := make(map[string]string, len(data))
	for k, v := range data {
		strData[k] = fmt.Sprintf("%v", v)
	}

	var payload fcmV1Message
	payload.Message.Token = deviceToken
	payload.Message.Notification = map[string]string{
		"title": title,
		"body":  body,
	}
	payload.Message.Data = strData
	payload.Message.Android = map[string]interface{}{
		"priority": "HIGH",
	}
	return s.send(payload)
}

// SendData 发送只带数据的高优先级消息，由应用自己处理，系统不弹通知。ttl 过后不再送达，不足 1 秒的不发
func (s *FCMService) SendData(deviceToken string, data map[string]string, ttl time.Duration) error {
	if !s.enabled {
		return fmt.Errorf("FCM 推送服务未启用")
	}
	if ttl < time.Second {
		return fmt.Errorf("存活时间不合规: %v", ttl)
	}

	var payload fcmV1Message
	payload.Message.Token = deviceToken
	payload.Message.Data = data
	payload.Message.Android = map[string]interface{}{
		"priority": "HIGH",
		"ttl":      fmt.Sprintf("%ds", int(ttl.Seconds())),
	}
	return s.send(payload)
}

func (s *FCMService) send(payload fcmV1Message) error {
	deviceToken := payload.Message.Token
	if strings.TrimSpace(deviceToken) == "" {
		return fmt.Errorf("设备 token 为空")
	}

	accessToken, err := s.getAccessToken()
	if err != nil {
		return fmt.Errorf("获取 FCM access token 失败: %v", err)
	}

	endpoint := fmt.Sprintf("https://fcm.googleapis.com/v1/projects/%s/messages:send", s.projectID)

	reqBody, err := json.Marshal(payload)
	if err != nil {
		return fmt.Errorf("构建 FCM 请求失败: %v", err)
	}

	req, err := http.NewRequest(http.MethodPost, endpoint, bytes.NewReader(reqBody))
	if err != nil {
		return fmt.Errorf("创建 FCM 请求失败: %v", err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+accessToken)

	resp, err := s.httpClient.Do(req)
	if err != nil {
		return fmt.Errorf("发送 FCM 请求失败: %v", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		var errBody map[string]interface{}
		_ = json.NewDecoder(resp.Body).Decode(&errBody)
		// 响应可能回显请求内容，错误会进日志，不能带完整的推送 token
		return errors.New(strings.ReplaceAll(fmt.Sprintf("FCM 响应异常: status=%d body=%v", resp.StatusCode, errBody), deviceToken, "<token>"))
	}

	return nil
}

// SendToUser 向用户所有 FCM 设备推送
func (s *FCMService) SendToUser(userID int64, title, body string, data map[string]interface{}) error {
	if !s.enabled {
		return fmt.Errorf("FCM 推送服务未启用")
	}

	devices, err := auth.GetUserDevices(userID)
	if err != nil {
		return fmt.Errorf("获取用户设备失败: %v", err)
	}

	var errors []string
	success := 0
	for _, device := range devices {
		if normalizeProvider(device.DeviceType, device.PushProvider) != PushProviderFCM {
			continue
		}
		if strings.TrimSpace(device.PushToken) == "" {
			continue
		}
		if err := s.SendNotification(device.PushToken, title, body, data); err != nil {
			errors = append(errors, fmt.Sprintf("%s: %v", device.DeviceID, err))
		} else {
			success++
		}
	}

	if len(errors) > 0 {
		logs.Warn("[FCM] 部分推送失败: user=%d, errors=%v", userID, errors)
	}
	logs.Info("[FCM] 用户 %d 推送完成，成功 %d", userID, success)
	return nil
}

// IsEnabled 是否启用推送服务
func (s *FCMService) IsEnabled() bool {
	return s.enabled
}

func (s *FCMService) getAccessToken() (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.cachedToken != "" && time.Now().Before(s.tokenExpires.Add(-60*time.Second)) {
		return s.cachedToken, nil
	}

	assertion, err := s.buildJWTAssertion()
	if err != nil {
		return "", err
	}

	form := url.Values{}
	form.Set("grant_type", "urn:ietf:params:oauth:grant-type:jwt-bearer")
	form.Set("assertion", assertion)

	req, err := http.NewRequest(http.MethodPost, s.tokenURI, strings.NewReader(form.Encode()))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")

	resp, err := s.httpClient.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		var errBody map[string]interface{}
		_ = json.NewDecoder(resp.Body).Decode(&errBody)
		return "", fmt.Errorf("token endpoint 返回异常: status=%d body=%v", resp.StatusCode, errBody)
	}

	var tokenResp fcmAccessTokenResp
	if err := json.NewDecoder(resp.Body).Decode(&tokenResp); err != nil {
		return "", err
	}
	if tokenResp.AccessToken == "" {
		return "", fmt.Errorf("token endpoint 未返回 access_token")
	}

	s.cachedToken = tokenResp.AccessToken
	s.tokenExpires = time.Now().Add(time.Duration(tokenResp.ExpiresIn) * time.Second)
	return s.cachedToken, nil
}

func (s *FCMService) buildJWTAssertion() (string, error) {
	header := map[string]string{
		"alg": "RS256",
		"typ": "JWT",
	}
	now := time.Now().Unix()
	claims := map[string]interface{}{
		"iss":   s.clientMail,
		"scope": fcmScope,
		"aud":   s.tokenURI,
		"iat":   now,
		"exp":   now + 3600,
	}

	headerJSON, _ := json.Marshal(header)
	claimsJSON, _ := json.Marshal(claims)
	signingInput := base64URLEncode(headerJSON) + "." + base64URLEncode(claimsJSON)

	hash := sha256.Sum256([]byte(signingInput))
	signature, err := rsa.SignPKCS1v15(rand.Reader, s.privateKey, crypto.SHA256, hash[:])
	if err != nil {
		return "", err
	}
	return signingInput + "." + base64URLEncode(signature), nil
}

func parseRSAPrivateKeyFromPEM(raw string) (*rsa.PrivateKey, error) {
	block, _ := pem.Decode([]byte(raw))
	if block == nil {
		return nil, fmt.Errorf("PEM 解码失败")
	}

	key, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		// 兼容 PKCS1
		k, err2 := x509.ParsePKCS1PrivateKey(block.Bytes)
		if err2 != nil {
			return nil, err
		}
		return k, nil
	}
	rsaKey, ok := key.(*rsa.PrivateKey)
	if !ok {
		return nil, fmt.Errorf("不是 RSA 私钥")
	}
	return rsaKey, nil
}

func base64URLEncode(b []byte) string {
	return strings.TrimRight(base64.URLEncoding.EncodeToString(b), "=")
}
