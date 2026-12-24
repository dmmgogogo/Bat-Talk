// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"encoding/json"
	"fmt"
	callModel "secure-chat/models/call"
	"strings"
	"time"

	"secure-chat/conf"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
)

// CallController 通话相关控制器
type CallController struct {
	BaseController
}

type CallDiagBatchReq struct {
	SessionID string          `json:"session_id"`
	Events    []CallDiagEvent `json:"events"`
}

type CallDiagEvent struct {
	CallID       string                 `json:"call_id"`
	Event        string                 `json:"event"`
	Stage        string                 `json:"stage"`
	TsMs         int64                  `json:"ts_ms"`
	AppVersion   string                 `json:"app_version"`
	DeviceID     string                 `json:"device_id"`
	DeviceModel  string                 `json:"device_model"`
	OS           string                 `json:"os"`
	OSVersion    string                 `json:"os_version"`
	NetworkType  string                 `json:"network_type"`
	PublicIPHint string                 `json:"public_ip_hint"`
	Payload      map[string]interface{} `json:"payload"`
}

// GetTurnCredentials 获取临时 TURN 凭证（短期有效）
// @Title 获取临时 TURN 凭证
// @Description 用于 WebRTC 通话时动态获取短期 TURN 账号密码
// @Success 200 {object} map[string]interface{}
// @Failure 401 {object} map[string]interface{}
// @Failure 500 {object} map[string]interface{}
// @router /api/v1/call/turn-credentials [get]
func (c *CallController) GetTurnCredentials() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	enabled := web.AppConfig.DefaultBool("turn::enabled", false)
	ttlSeconds := web.AppConfig.DefaultInt("turn::ttl_seconds", 600)
	if ttlSeconds <= 0 {
		ttlSeconds = 600
	}

	logs.Info("[CallController] GetTurnCredentials: user=%d enabled=%v ttl_seconds=%d", userID, enabled, ttlSeconds)

	stunURLs := splitCSV(web.AppConfig.DefaultString("turn::stun_urls", "stun:stun.l.google.com:19302"))
	turnURLs := splitCSV(web.AppConfig.DefaultString("turn::urls", ""))
	authSecret := strings.TrimSpace(web.AppConfig.DefaultString("turn::auth_secret", ""))

	iceServers := make([]map[string]interface{}, 0, 2)
	if len(stunURLs) > 0 {
		iceServers = append(iceServers, map[string]interface{}{
			"urls": stunURLs,
		})
	}

	// 未开启 TURN 或配置不完整：仅返回 STUN，前端可降级工作
	if !enabled || len(turnURLs) == 0 || authSecret == "" {
		logs.Warn("[CallController] TURN 未启用或配置不完整，降级为 STUN: user=%d enabled=%v turn_urls=%d secret_set=%v",
			userID, enabled, len(turnURLs), authSecret != "")
		c.Success(map[string]interface{}{
			"ice_servers": iceServers,
			"expires_in":  0,
			"expires_at":  0,
			"mode":        "stun_only",
		})
		return
	}

	expiresAt := time.Now().Unix() + int64(ttlSeconds)
	// coturn use-auth-secret 约定: username 一般用 "timestamp:userid"
	username := fmt.Sprintf("%d:%d", expiresAt, userID)

	mac := hmac.New(sha1.New, []byte(authSecret))
	mac.Write([]byte(username))
	credential := base64.StdEncoding.EncodeToString(mac.Sum(nil))

	iceServers = append(iceServers, map[string]interface{}{
		"urls":       turnURLs,
		"username":   username,
		"credential": credential,
	})

	logs.Info("[CallController] 下发临时 TURN 凭证: user=%d expires_at=%d ttl=%d", userID, expiresAt, ttlSeconds)
	c.Success(map[string]interface{}{
		"ice_servers": iceServers,
		"expires_in":  ttlSeconds,
		"expires_at":  expiresAt,
		"mode":        "turn_ephemeral",
	})
}

func splitCSV(raw string) []string {
	items := strings.Split(raw, ",")
	out := make([]string, 0, len(items))
	for _, item := range items {
		v := strings.TrimSpace(item)
		if v == "" {
			continue
		}
		out = append(out, v)
	}
	return out
}

// UploadDiagnostics 接收客户端异步批量通话诊断日志
// @Title 上传通话诊断日志
// @Description 客户端将通话关键阶段、ICE 状态和错误码异步批量上报用于问题分析
// @Success 200 {object} map[string]interface{}
// @Failure 400 {object} map[string]interface{}
// @Failure 401 {object} map[string]interface{}
// @router /api/v1/call/diag [post]
func (c *CallController) UploadDiagnostics() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	var req CallDiagBatchReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "invalid request body")
		return
	}
	if len(req.Events) == 0 {
		c.Error(conf.PARAMS_ERROR, "events is empty")
		return
	}
	if len(req.Events) > 200 {
		c.Error(conf.PARAMS_ERROR, "too many events")
		return
	}

	clientIP := c.Ctx.Input.IP()
	accepted := 0
	records := make([]*callModel.DiagEvent, 0, len(req.Events))
	for _, evt := range req.Events {
		if strings.TrimSpace(evt.CallID) == "" ||
			strings.TrimSpace(evt.Event) == "" ||
			strings.TrimSpace(evt.Stage) == "" {
			continue
		}

		payload, _ := json.Marshal(evt.Payload)
		payloadStr := string(payload)
		payloadStr = truncate(payloadStr, 4096)

		records = append(records, &callModel.DiagEvent{
			UserID:       userID,
			SessionID:    truncate(strings.TrimSpace(req.SessionID), 64),
			CallID:       truncate(strings.TrimSpace(evt.CallID), 64),
			Event:        truncate(strings.TrimSpace(evt.Event), 64),
			Stage:        truncate(strings.TrimSpace(evt.Stage), 64),
			TsMs:         evt.TsMs,
			AppVersion:   truncate(strings.TrimSpace(evt.AppVersion), 32),
			DeviceID:     truncate(strings.TrimSpace(evt.DeviceID), 128),
			DeviceModel:  truncate(strings.TrimSpace(evt.DeviceModel), 128),
			OS:           truncate(strings.TrimSpace(evt.OS), 32),
			OSVersion:    truncate(strings.TrimSpace(evt.OSVersion), 128),
			NetworkType:  truncate(strings.TrimSpace(evt.NetworkType), 32),
			PublicIPHint: truncate(strings.TrimSpace(evt.PublicIPHint), 64),
			ClientIP:     truncate(clientIP, 64),
			PayloadJSON:  payloadStr,
		})
		accepted++
	}

	if accepted > 0 {
		if _, err := callModel.BatchInsertDiagEvents(records); err != nil {
			logs.Error("[CallDiag] 批量入库失败: user=%d session=%s err=%v", userID, req.SessionID, err)
			c.Error(conf.SERVER_ERROR, "save diagnostics failed")
			return
		}
	}

	logs.Info("[CallDiag] 批量接收成功: user=%d ip=%s session=%s accepted=%d dropped=%d",
		userID, clientIP, req.SessionID, accepted, len(req.Events)-accepted)

	c.Success(map[string]interface{}{
		"accepted": accepted,
		"dropped":  len(req.Events) - accepted,
	})
}

func truncate(s string, n int) string {
	if n <= 0 || len(s) <= n {
		return s
	}
	return s[:n]
}
