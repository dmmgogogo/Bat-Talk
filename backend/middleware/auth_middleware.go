package middleware

import (
	"net/http"
	"strings"

	"secure-chat/utils"

	"github.com/beego/beego/v2/server/web/context"
)

// AuthMiddleware JWT 认证中间件
func AuthMiddleware(ctx *context.Context) {
	// 从 Header 获取 token
	authHeader := ctx.Input.Header("Authorization")
	if authHeader == "" {
		ctx.Output.SetStatus(http.StatusUnauthorized)
		ctx.Output.JSON(map[string]interface{}{
			"error": "Missing authorization header",
		}, false, false)
		return
	}

	// 解析 Bearer token
	parts := strings.SplitN(authHeader, " ", 2)
	if len(parts) != 2 || parts[0] != "Bearer" {
		ctx.Output.SetStatus(http.StatusUnauthorized)
		ctx.Output.JSON(map[string]interface{}{
			"error": "Invalid authorization header format",
		}, false, false)
		return
	}

	tokenString := parts[1]

	// 验证 token
	valid, claims := utils.ValidateToken(tokenString)
	if !valid || claims == nil {
		ctx.Output.SetStatus(http.StatusUnauthorized)
		ctx.Output.JSON(map[string]interface{}{
			"error": "Invalid or expired token",
		}, false, false)
		return
	}

	// 将用户信息存储到 context
	ctx.Input.SetData("user_id", claims.UserID)
	ctx.Input.SetData("device_id", claims.DeviceID)
}

// GetUserID 从 context 获取用户 ID
func GetUserID(ctx *context.Context) (int64, bool) {
	userID, ok := ctx.Input.GetData("user_id").(int64)
	return userID, ok
}

// GetDeviceID 从 context 获取设备 ID
func GetDeviceID(ctx *context.Context) (string, bool) {
	deviceID, ok := ctx.Input.GetData("device_id").(string)
	return deviceID, ok
}
