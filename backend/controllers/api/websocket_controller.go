package api

import (
	"net/http"
	"strings"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
	"github.com/gorilla/websocket"

	"secure-chat/conf"
	ws "secure-chat/services/websocket"
	"secure-chat/utils"
)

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
// @Success 101 "Switching Protocols"
// @Failure 400 "Bad Request"
// @Failure 401 "Unauthorized"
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
		c.writeHTTPError(http.StatusUnauthorized, "invalid token")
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

	// 6. 注册客户端
	hub.Register <- client

	logs.Info("[WebSocket] 新连接: user=%d, device=%s, ip=%s",
		claims.UserID, claims.DeviceID, c.Ctx.Request.RemoteAddr)

	// 7. 启动读写协程
	utils.SafeGo("Client.WritePump", client.WritePump)
	utils.SafeGo("Client.ReadPump", client.ReadPump)

	// 8. 阻止 Beego 尝试渲染响应（WebSocket 连接已接管）
	c.StopRun()
}

func (c *WebSocketController) writeHTTPError(status int, body string) {
	// 直接 WriteHeader 落地状态码；仅 Output.SetStatus 在直写 ResponseWriter 时不生效，会回落 200
	c.Ctx.ResponseWriter.WriteHeader(status)
	_, _ = c.Ctx.ResponseWriter.Write([]byte(body))
	c.StopRun()
}

// requireAuth 校验统计类 HTTP 端点的 JWT（与 Connect 相同的取 token 逻辑）。
// 未通过时写出 401 并终止请求，返回 ok=false。
func (c *WebSocketController) requireAuth() (int64, bool) {
	token := c.GetString("token")
	if token == "" {
		token = c.Ctx.Request.Header.Get("Authorization")
		token = strings.TrimPrefix(token, "Bearer ")
	}
	if token == "" {
		c.writeHTTPError(http.StatusUnauthorized, "missing token")
		return 0, false
	}
	claims, err := ValidateTokenFully(token)
	if err != nil {
		logs.Warn("[WebSocket] Token 验证失败: error=%v", err)
		c.writeHTTPError(http.StatusUnauthorized, "invalid token")
		return 0, false
	}
	return claims.UserID, true
}

// Stats 获取 WebSocket 统计信息
// @Title 获取统计信息
// @Description 获取 WebSocket 连接统计
// @Success 200 {object} dto.ApiResponse{data=websocket.ConnectionStats}
// @router /stats [get]
func (c *WebSocketController) Stats() {
	if _, ok := c.requireAuth(); !ok {
		return
	}
	hub := ws.GetHub()
	if hub == nil {
		c.Data["json"] = map[string]interface{}{
			"code": conf.SERVER_ERROR,
			"msg":  "Hub 未初始化",
		}
		c.ServeJSON()
		return
	}

	stats := hub.GetStats()

	c.Data["json"] = map[string]interface{}{
		"code": conf.SUCCESS,
		"msg":  "success",
		"data": stats,
	}
	c.ServeJSON()
}

// OnlineUsers 获取在线用户列表
// @Title 获取在线用户
// @Description 获取所有在线用户列表
// @Success 200 {object} dto.ApiResponse{data=[]int64}
// @router /online-users [get]
func (c *WebSocketController) OnlineUsers() {
	if _, ok := c.requireAuth(); !ok {
		return
	}
	hub := ws.GetHub()
	if hub == nil {
		c.Data["json"] = map[string]interface{}{
			"code": conf.SERVER_ERROR,
			"msg":  "Hub 未初始化",
		}
		c.ServeJSON()
		return
	}

	users := hub.GetOnlineUsers()

	c.Data["json"] = map[string]interface{}{
		"code": conf.SUCCESS,
		"msg":  "success",
		"data": map[string]interface{}{
			"count": len(users),
			"users": users,
		},
	}
	c.ServeJSON()
}

// CheckOnline 检查用户是否在线
// @Title 检查用户在线状态
// @Description 检查指定用户是否在线
// @Param user_id path int64 true "用户 ID"
// @Success 200 {object} dto.ApiResponse
// @router /check-online/:user_id [get]
func (c *WebSocketController) CheckOnline() {
	if _, ok := c.requireAuth(); !ok {
		return
	}
	userID, err := c.GetInt64(":user_id")
	if err != nil {
		c.Data["json"] = map[string]interface{}{
			"code": conf.PARAMS_ERROR,
			"msg":  "invalid user_id",
		}
		c.ServeJSON()
		return
	}

	hub := ws.GetHub()
	if hub == nil {
		c.Data["json"] = map[string]interface{}{
			"code": conf.SERVER_ERROR,
			"msg":  "Hub 未初始化",
		}
		c.ServeJSON()
		return
	}

	online := hub.IsUserOnline(userID)

	c.Data["json"] = map[string]interface{}{
		"code": conf.SUCCESS,
		"msg":  "success",
		"data": map[string]interface{}{
			"user_id": userID,
			"online":  online,
		},
	}
	c.ServeJSON()
}
