package api

import (
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"fmt"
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
