// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package routers

import (
	"secure-chat/controllers/admin"
	"secure-chat/controllers/api"

	"github.com/beego/beego/v2/server/web"
)

func init() {
	// 页面路由
	web.Router("/privacy", &api.PageController{}, "get:Privacy")
	web.Router("/terms", &api.PageController{}, "get:Terms")

	// API 健康检查
	web.Router("/api/health", &api.DefaultController{}, "get:Get")

	// 管理后台：名单外的来源在 Prepare 里返回与不存在的路径相同的 404，见 docs/admin-console.md
	web.Router("/admin", &admin.PageController{}, "get:Index")
	web.Router("/admin/app.css", &admin.PageController{}, "get:CSS")
	web.Router("/admin/app.js", &admin.PageController{}, "get:JS")
	web.Router("/admin/api/login", &admin.AuthController{}, "post:Login")
	web.Router("/admin/api/logout", &admin.AuthController{}, "post:Logout")
	web.Router("/admin/api/logout-all", &admin.LogoutAllController{}, "post:LogoutAll")
	web.Router("/admin/api/overview", &admin.SystemController{}, "get:Overview")
	web.Router("/admin/api/upgrade", &admin.SystemController{}, "get:GetUpgrade;post:SaveUpgrade")
	web.Router("/admin/api/audit", &admin.SystemController{}, "get:AuditLogs")
	web.Router("/admin/api/users", &admin.UserController{}, "get:Search")
	web.Router("/admin/api/users/:id", &admin.UserController{}, "get:Detail")
	web.Router("/admin/api/users/:id/ban", &admin.UserController{}, "post:Ban")
	web.Router("/admin/api/users/:id/unban", &admin.UserController{}, "post:Unban")
	web.Router("/admin/api/users/:id/reset-password", &admin.UserController{}, "post:ResetPassword")

	// API 命名空间
	ns := web.NewNamespace("/api/v1",
		// 认证路由（无需 token）
		web.NSNamespace("/auth",
			web.NSRouter("/math-challenge", &api.AuthController{}, "post:MathChallenge"),
			web.NSRouter("/verify-sms", &api.AuthController{}, "post:VerifySMS"),
			web.NSRouter("/login", &api.AuthController{}, "post:Login"),
			web.NSRouter("/refresh-token", &api.AuthController{}, "post:RefreshToken"),
			web.NSRouter("/logout", &api.AuthController{}, "post:Logout"),
			// 旧版 token 换成带设备号的 token
			web.NSRouter("/device-session", &api.AuthController{}, "post:DeviceSession"),
			// 待授权设备转正：证明持有身份私钥
			web.NSRouter("/activate/challenge", &api.AuthActivateController{}, "post:Challenge"),
			web.NSRouter("/activate", &api.AuthActivateController{}, "post:Activate"),
			// 设置/修改密码：必须登录，不能加进 conf.NonLoginPathsBackend
			web.NSRouter("/password", &api.AuthController{}, "post:SetPassword"),
			web.NSRouter("/profile", &api.AuthController{}, "get:GetProfile;put:UpdateProfile"),
			web.NSRouter("/support/ios/verify", &api.AuthController{}, "post:VerifyIOSSupportPurchase"),
			web.NSRouter("/avatar", &api.AuthController{}, "post:UploadAvatar"),
			web.NSRouter("/account", &api.AuthController{}, "delete:DeleteAccount"),
		),

		// 密钥管理路由（Phase 2 - 已实现）
		web.NSNamespace("/keys",
			web.NSRouter("/identity", &api.KeyController{}, "post:UploadIdentityKey"),
			web.NSRouter("/prekeys", &api.KeyController{}, "post:UploadPreKeys"),
			web.NSRouter("/signed-prekey", &api.KeyController{}, "post:UploadSignedPreKey"),
			web.NSRouter("/prekey-bundle/:contact_user_id", &api.KeyController{}, "get:GetPreKeyBundle"),
			web.NSRouter("/identity-by-fp/:contact_user_id", &api.KeyController{}, "get:GetIdentityKeyByFingerprint"),
			web.NSRouter("/identity/lookup", &api.KeyLookupController{}, "post:LookupIdentityKeys"),
			web.NSRouter("/record-sync", &api.RecordSyncController{}, "get:GetRecordSync;put:PutRecordSync"),
			web.NSRouter("/status", &api.KeyController{}, "get:GetKeyStatus"),
		),

		// 消息路由（Phase 3 - 已实现）
		web.NSNamespace("/messages",
			web.NSRouter("/send", &api.MessageController{}, "post:SendMessage"),
			web.NSRouter("/upload", &api.MessageController{}, "post:UploadFile"),
			web.NSRouter("/conversations", &api.MessageController{}, "get:GetConversations"),
			web.NSRouter("/history", &api.MessageController{}, "get:GetMessages"),
			web.NSRouter("/status", &api.MessageController{}, "put:UpdateMessageStatus"),
			web.NSRouter("/conversation-read", &api.MessageController{}, "post:MarkConversationRead"),
			web.NSRouter("/pull", &api.MessageController{}, "get:PullNewMessages"),
			web.NSRouter("/delete", &api.MessageController{}, "post:DeleteMessage"),
			web.NSRouter("/delete-conversation", &api.MessageController{}, "post:DeleteConversation"),
			// 「删除对话」不勾选「为我和对方删除」：只为我删除，服务端记水位，对方不受影响
			web.NSRouter("/clear-conversation-for-me", &api.MessageController{}, "post:ClearConversationForMe"),
			// 旧版客户端（≤1.9.0 build 1）的「为我和对方删除」，只删我发的消息，行为不变
			web.NSRouter("/delete-my-messages", &api.MessageController{}, "post:DeleteMyConversationMessages"),
		),

		// Session 会话管理路由（Phase 3 - 已实现）
		web.NSNamespace("/sessions",
			web.NSRouter("/create", &api.SessionController{}, "post:CreateSession"),
			web.NSRouter("/get", &api.SessionController{}, "get:GetSession"),
			web.NSRouter("/update", &api.SessionController{}, "put:UpdateSession"),
			web.NSRouter("/delete", &api.SessionController{}, "post:DeleteSession"),
		),

		// 设备管理路由（Phase 4 - 已实现）
		web.NSNamespace("/devices",
			web.NSRouter("/register", &api.DeviceController{}, "post:RegisterDevice"),
			web.NSRouter("/push-token", &api.DeviceController{}, "put:UpdatePushToken"),
			web.NSRouter("/list", &api.DeviceController{}, "get:GetUserDevices"),
			web.NSRouter("/remove", &api.DeviceController{}, "post:RemoveDevice"),
			web.NSRouter("/:device_type/deactivate", &api.DeviceController{}, "post:DeactivateDevice"),
		),

		// 多设备消息同步路由
		web.NSNamespace("/sync",
			web.NSRouter("/events", &api.SyncController{}, "get:GetEvents"),
		),

		// 扫码授权路由
		web.NSNamespace("/pairing",
			web.NSRouter("/sessions", &api.PairingController{}, "post:CreateSession"),
			web.NSRouter("/sessions/:id", &api.PairingController{}, "get:GetSession"),
			web.NSRouter("/sessions/:id/received", &api.PairingController{}, "post:MarkReceived"),
			web.NSRouter("/sessions/:id/complete", &api.PairingController{}, "post:Complete"),
			web.NSRouter("/sessions/:id/peer", &api.PairingController{}, "get:GetPeer"),
			web.NSRouter("/sessions/:id/payload", &api.PairingController{}, "post:SubmitPayload"),
			web.NSRouter("/sessions/:id/cancel", &api.PairingController{}, "post:Cancel"),
		),

		// 通话路由
		web.NSNamespace("/call",
			web.NSRouter("/turn-credentials", &api.CallController{}, "get:GetTurnCredentials"),
			web.NSRouter("/diag", &api.CallController{}, "post:UploadDiagnostics"),
		),

		// 好友关系路由（Phase 5 - 已实现）
		web.NSNamespace("/friends",
			web.NSRouter("/request", &api.FriendController{}, "post:SendFriendRequest"),
			web.NSRouter("/accept", &api.FriendController{}, "post:AcceptFriendRequest"),
			web.NSRouter("/reject", &api.FriendController{}, "post:RejectFriendRequest"),
			web.NSRouter("/delete", &api.FriendController{}, "delete:DeleteFriend"),
			web.NSRouter("/block", &api.FriendController{}, "post:BlockFriend"),
			web.NSRouter("/unblock", &api.FriendController{}, "post:UnblockFriend"),
			web.NSRouter("/list", &api.FriendController{}, "get:GetFriendList"),
			web.NSRouter("/requests", &api.FriendController{}, "get:GetPendingRequests"),
			web.NSRouter("/status", &api.FriendController{}, "get:CheckFriendStatus"),
		),

		// 举报路由
		web.NSNamespace("/reports",
			web.NSRouter("/submit", &api.ReportController{}, "post:SubmitReport"),
		),

		// 群组路由（Phase 5 - 已实现）
		web.NSNamespace("/groups",
			// 群组管理
			web.NSRouter("/create", &api.GroupController{}, "post:CreateGroup"),
			web.NSRouter("/info", &api.GroupController{}, "get:GetGroup"),
			web.NSRouter("/update", &api.GroupController{}, "put:UpdateGroup"),
			web.NSRouter("/avatar", &api.GroupController{}, "post:UploadGroupAvatar"),
			web.NSRouter("/delete", &api.GroupController{}, "delete:DeleteGroup"),
			web.NSRouter("/list", &api.GroupController{}, "get:GetUserGroups"),
			// 群组成员
			web.NSRouter("/join", &api.GroupController{}, "post:JoinGroup"),
			web.NSRouter("/leave", &api.GroupController{}, "post:LeaveGroup"),
			web.NSRouter("/members", &api.GroupController{}, "get:GetGroupMembers"),
			web.NSRouter("/invite", &api.GroupController{}, "post:InviteMember"),
			web.NSRouter("/remove-member", &api.GroupController{}, "post:RemoveMember"),
			web.NSRouter("/update-role", &api.GroupController{}, "post:UpdateMemberRole"),
			web.NSRouter("/mute-member", &api.GroupController{}, "post:MuteMember"),
			web.NSRouter("/unmute-member", &api.GroupController{}, "post:UnmuteMember"),
			// 群组密钥
			web.NSRouter("/distribute-key", &api.GroupController{}, "post:DistributeGroupKey"),
			web.NSRouter("/fetch-key", &api.GroupController{}, "get:FetchGroupKey"),
			web.NSRouter("/key-status", &api.GroupController{}, "get:GetGroupKeyStatus"),
			web.NSRouter("/rerequest-key", &api.GroupController{}, "post:RerequestGroupKey"),
			// 群组消息
			web.NSRouter("/messages/send", &api.GroupController{}, "post:SendGroupMessage"),
			web.NSRouter("/messages/list", &api.GroupController{}, "get:GetGroupMessages"),
			web.NSRouter("/messages/recall", &api.GroupController{}, "post:RecallGroupMessage"),
			web.NSRouter("/messages/mark-read", &api.GroupController{}, "post:MarkGroupMessageAsRead"),
			web.NSRouter("/messages/mark-all-read", &api.GroupController{}, "post:MarkAllGroupMessagesRead"),
		),
	)

	web.AddNamespace(ns)

	// WebSocket 连接路由（独立路由，不在命名空间内），/ws 下只有这一个路由。
	// 在线状态只经 /friends/list 的 is_online 和 WS 上下线事件下发（口径见 GetUserIDsAcceptingFriend），
	// 不提供按 user_id 查在线、列全站在线用户、全站连接数统计的接口：那会绕过好友口径，任何登录用户都能查
	// 任意人（包括拉黑了自己的人）是否在线，或盯着全站连接数的加减推断对方何时上下线。
	// 连接统计只写服务端日志（Hub.statsWorker 每 30 秒一条）。
	web.Router("/api/v1/ws/connect", &api.WebSocketController{}, "get:Connect")
}
