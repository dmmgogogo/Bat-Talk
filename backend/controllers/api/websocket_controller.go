// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"fmt"
	"net/http"
	"strings"
	"sync/atomic"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
	"github.com/gorilla/websocket"

	"secure-chat/conf"
	"secure-chat/models/auth"
	ws "secure-chat/services/websocket"
	"secure-chat/utils"
)

// legacyWSRejected 本次启动以来拒绝旧版长连接的次数（按次数，不按用户）。没重启的旧版会反复重连，
// 只能从日志看出还剩多少。
var legacyWSRejected atomic.Int64

// WebSocketController WebSocket 控制器
type WebSocketController struct {
	web.Controller
}

// upgrader WebSocket 升级器配置
var upgrader = websocket.Upgrader{
	ReadBufferSize:  4096,
	WriteBufferSize: 4096,
	// 允许跨域（生产环境需要配置白名单）
	CheckOrigin: func(r *http.Request) bool {
		return true
	},
}

// Connect WebSocket 连接端点
// @Title WebSocket 连接
// @Description 建立 WebSocket 连接
// @Param token query string true "JWT Token"
// @Param call query string false "是否支持通话：1 支持（默认），0 不支持"
// @Success 101 "Switching Protocols"
// @Failure 400 "Bad Request"
// @Failure 401 "Unauthorized"
// @Failure 403 "设备待授权、客户端版本过低，或正文带业务码：2711 要先修改密码、2713 账号已被封禁"
// @router / [get]
func (c *WebSocketController) Connect() {
	// 1. 获取 Token
	token := c.GetString("token")
	if token == "" {
		// 从 Header 中获取
		token = c.Ctx.Request.Header.Get("Authorization")
		token = strings.TrimPrefix(token, "Bearer ")
	}

	if token == "" {
		logs.Error("[WebSocket] 缺少 token")
		c.writeHTTPError(http.StatusUnauthorized, "missing token")
		return
	}

	// 2. 验证 Token（解析 + 登出黑名单 + token_version，与 HTTP 入口共用同一套逻辑，
	//    否则已登出/改密码后的旧 token 仍能从 WebSocket 这条消息主通道进来）
	claims, err := ValidateTokenFully(token)
	if err != nil {
		logs.Warn("[WebSocket] Token 验证失败: error=%v", err)
		if revokedTokenCode(err, token) == conf.ACCOUNT_BANNED {
			c.writeHTTPError(http.StatusForbidden, accountErrorBody(conf.ACCOUNT_BANNED, "account banned"))
			return
		}
		c.writeHTTPError(http.StatusUnauthorized, "invalid token")
		return
	}

	if claims.MustChangePassword {
		logs.Warn("[WebSocket] 要先修改一次性密码: user=%d", claims.UserID)
		c.writeHTTPError(http.StatusForbidden, accountErrorBody(conf.MUST_CHANGE_PASSWORD, "password change required"))
		return
	}

	// 待授权的设备不能连：握手之后就能收到消息密文
	if claims.IsPending() {
		logs.Warn("[WebSocket] 拒绝待授权设备: user=%d, device=%s", claims.UserID, utils.ShortDeviceID(claims.DeviceID))
		c.writeHTTPError(http.StatusForbidden, "device not authorized")
		return
	}
	if err := CheckDeviceIDRequired(claims, c.Ctx.Request.URL.Path); err != nil {
		logs.Warn("[WebSocket] 拒绝未上报设备号的客户端: user=%d, 启动以来累计=%d 次, error=%v", claims.UserID, legacyWSRejected.Add(1), err)
		c.writeHTTPError(http.StatusForbidden, "client upgrade required")
		return
	}

	// 3. 升级到 WebSocket
	conn, err := upgrader.Upgrade(c.Ctx.ResponseWriter, c.Ctx.Request, nil)
	if err != nil {
		logs.Error("[WebSocket] 升级失败: error=%v", err)
		return
	}

	// 4. 获取 Hub
	hub := ws.GetHub()
	if hub == nil {
		logs.Error("[WebSocket] Hub 未初始化")
		conn.Close()
		return
	}

	// 5. 创建客户端
	client := ws.NewClient(hub, conn, claims.UserID, claims.DeviceID)
	client.SetCallCapable(c.GetString("call") != "0")
	client.SetSessionCheck(newSessionCheck(claims))

	// 6. 注册客户端
	hub.Register <- client

	logs.Info("[WebSocket] 新连接: user=%d, device=%s, ip=%s",
		claims.UserID, utils.ShortDeviceID(claims.DeviceID), c.Ctx.Request.RemoteAddr)

	// 7. 启动读写协程
	utils.SafeGo("Client.WritePump", client.WritePump)
	utils.SafeGo("Client.ReadPump", client.ReadPump)

	// 8. 阻止 Beego 尝试渲染响应（WebSocket 连接已接管）
	c.StopRun()
}

// isSessionCurrent 测试缝，用途同 getUserTokenVersion
var isSessionCurrent = auth.IsSessionCurrent

// newSessionCheck 连接登记到 Hub 之后的会话复核，见 Client.SetSessionCheck。
// 查询出错时放行，与 ValidateTokenFully 一致。
func newSessionCheck(claims *utils.Claims) func() bool {
	check := isSessionCurrent
	return func() bool {
		valid, err := check(claims.UserID, claims.TokenVersion, claims.DeviceID, claims.DeviceVersion)
		if err != nil {
			logs.Warn("[WebSocket] 复核会话失败，保守放行: user=%d, error=%v", claims.UserID, err)
			return true
		}
		return valid
	}
}

// accountErrorBody 握手被拒时带业务码的正文，与 HTTP 接口的格式一致
func accountErrorBody(code int64, msg string) string {
	return fmt.Sprintf(`{"code":%d,"msg":%q,"data":null}`, code, msg)
}

func (c *WebSocketController) writeHTTPError(status int, body string) {
	// 直接 WriteHeader 落地状态码；仅 Output.SetStatus 在直写 ResponseWriter 时不生效，会回落 200
	c.Ctx.ResponseWriter.WriteHeader(status)
	_, _ = c.Ctx.ResponseWriter.Write([]byte(body))
	c.StopRun()
}
