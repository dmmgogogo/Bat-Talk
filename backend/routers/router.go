package routers

import (
	"secure-chat/controllers/api"

	"github.com/beego/beego/v2/server/web"
)

func init() {
	web.Router("/", &api.DefaultController{}, "get:Get")

	// API 命名空间
	ns := web.NewNamespace("/api/v1",
		// 认证路由（无需 token）
		web.NSNamespace("/auth",
			web.NSRouter("/send-sms", &api.AuthController{}, "post:SendSMS"),
			web.NSRouter("/register", &api.AuthController{}, "post:Register"),
			web.NSRouter("/verify-sms", &api.AuthController{}, "post:VerifySMS"),
			web.NSRouter("/login", &api.AuthController{}, "post:Login"),
		),

		// 密钥管理路由（Phase 2 - 已实现）
		web.NSNamespace("/keys",
			// TODO: 添加认证中间件
			web.NSRouter("/identity", &api.KeyController{}, "post:UploadIdentityKey"),
			web.NSRouter("/prekeys", &api.KeyController{}, "post:UploadPreKeys"),
			web.NSRouter("/signed-prekey", &api.KeyController{}, "post:UploadSignedPreKey"),
			web.NSRouter("/prekey-bundle/:contact_user_id", &api.KeyController{}, "get:GetPreKeyBundle"),
			web.NSRouter("/status", &api.KeyController{}, "get:GetKeyStatus"),
		),

		// 消息路由（Phase 3 - 已实现）
		web.NSNamespace("/messages",
			// TODO: 添加认证中间件
			web.NSRouter("/send", &api.MessageController{}, "post:SendMessage"),
			web.NSRouter("/conversations", &api.MessageController{}, "get:GetConversations"),
			web.NSRouter("/history", &api.MessageController{}, "get:GetMessages"),
			web.NSRouter("/status", &api.MessageController{}, "put:UpdateMessageStatus"),
			web.NSRouter("/pull", &api.MessageController{}, "get:PullNewMessages"),
		),

		// Session 会话管理路由（Phase 3 - 已实现）
		web.NSNamespace("/sessions",
			// TODO: 添加认证中间件
			web.NSRouter("/create", &api.SessionController{}, "post:CreateSession"),
			web.NSRouter("/get", &api.SessionController{}, "get:GetSession"),
			web.NSRouter("/update", &api.SessionController{}, "put:UpdateSession"),
			web.NSRouter("/delete", &api.SessionController{}, "post:DeleteSession"),
		),

		// 设备管理路由（Phase 4 - 已实现）
		web.NSNamespace("/devices",
			// TODO: 添加认证中间件
			web.NSRouter("/register", &api.DeviceController{}, "post:RegisterDevice"),
			web.NSRouter("/push-token", &api.DeviceController{}, "put:UpdatePushToken"),
			web.NSRouter("/list", &api.DeviceController{}, "get:GetUserDevices"),
			web.NSRouter("/:device_id/deactivate", &api.DeviceController{}, "post:DeactivateDevice"),
		),

		// WebSocket 路由（Phase 4 - 已实现）
		web.NSNamespace("/ws",
			web.NSRouter("/stats", &api.WebSocketController{}, "get:Stats"),
			web.NSRouter("/online-users", &api.WebSocketController{}, "get:OnlineUsers"),
			web.NSRouter("/check-online/:user_id", &api.WebSocketController{}, "get:CheckOnline"),
		),

		// TODO: Phase 5+ 功能路由（待实现）
		// 用户路由（需要 token）
		// web.NSNamespace("/users",
		// 	web.NSRouter("/:user_id", &api.UserController{}, "get:GetUser"),
		// 	web.NSRouter("/:user_id", &api.UserController{}, "put:UpdateUser"),
		// ),

		// 群组路由
		// web.NSNamespace("/groups",
		// 	web.NSRouter("/", &api.GroupController{}, "post:CreateGroup"),
		// 	web.NSRouter("/:group_id", &api.GroupController{}, "get:GetGroup"),
		// 	web.NSRouter("/:group_id/messages", &api.GroupController{}, "get:GetGroupMessages"),
		// 	web.NSRouter("/:group_id/messages", &api.GroupController{}, "post:SendGroupMessage"),
		// ),
	)

	web.AddNamespace(ns)

	// WebSocket 连接路由（独立路由，不在命名空间内）
	web.Router("/api/v1/ws/connect", &api.WebSocketController{}, "get:Connect")
}
