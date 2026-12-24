// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"secure-chat/conf"
	"secure-chat/models/auth"
	"secure-chat/models/social"
	"secure-chat/pkg/jsonx"
	"secure-chat/services/push"
	"secure-chat/services/websocket"
	"secure-chat/utils"
	"time"

	"github.com/beego/beego/v2/core/logs"
)

// FriendController 好友关系控制器
type FriendController struct {
	BaseController
}

// notifyFriendEvent 统一处理好友事件通知：
// 1) 先尝试 WebSocket 实时投递
// 2) 交给 QueueOfflineNotification，由它判断要不要入离线队列
// 3) 无论 WS 是否成功，都尝试 Push 兜底
func (c *FriendController) notifyFriendEvent(
	toUserID, fromUserID int64,
	fromUsername string,
	wsType websocket.MessageType,
	wsMetadata map[string]interface{},
	logLabel string,
	pushSender func(*push.Manager) error,
) {
	// 对方已屏蔽我：好友事件不通知对方（不走 WS、不入离线队列、不推送）。
	// 关系本身照常变更，只是被屏蔽的人不能借好友接口给屏蔽方推通知。
	if social.IsBlocked(toUserID, fromUserID) {
		return
	}

	wsDelivered := false

	if hub := websocket.GetHub(); hub != nil {
		wsMsg := &websocket.WebSocketMessage{
			Type:       wsType,
			ToUserID:   toUserID,
			FromUserID: fromUserID,
			Timestamp:  time.Now().Unix(),
			Metadata:   wsMetadata,
		}

		wsDelivered = hub.SendToUser(wsMsg)
		hub.QueueOfflineNotification(toUserID, wsMsg)
	}

	pushManager := push.GetManager()
	if pushManager != nil && pushManager.IsEnabled() {
		utils.SafeGo("FriendController.pushNotify", func() {
			if err := pushSender(pushManager); err != nil {
				logs.Error("[FriendController] %s推送失败: %v", logLabel, err)
			} else {
				logs.Info("[FriendController] %s推送已发送: to=%d, ws_delivered=%v", logLabel, toUserID, wsDelivered)
			}
		})
	}
}

// SendFriendRequest 发送好友请求
// @Title 发送好友请求
// @Description 向指定用户发送好友请求（支持用户名或用户ID）
// @Param body body object true "请求参数 {friend_id: int64, friend_username: string, message: string}"
// @Success 200 {object} map[string]interface{} "发送成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/friends/request [post]
func (c *FriendController) SendFriendRequest() {
	var req struct {
		FriendID       int64  `json:"friend_id"`       // 好友 ID（可选）
		FriendUsername string `json:"friend_username"` // 好友用户名（可选）
		Message        string `json:"message"`
	}

	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 如果提供了用户名，通过用户名查找用户 ID
	var friendID int64
	if req.FriendUsername != "" {
		// 通过用户名查找用户
		user, err := social.GetUserByUsername(req.FriendUsername)
		if err != nil {
			logs.Error("[FriendController] 用户不存在: %v", err)
			c.Error(conf.PARAMS_ERROR, "用户不存在")
			return
		}
		friendID = user.ID
	} else if req.FriendID != 0 {
		friendID = req.FriendID
	} else {
		c.Error(conf.PARAMS_ERROR, "请提供用户名或用户ID")
		return
	}

	if userID == friendID {
		c.Error(conf.PARAMS_ERROR, "不能添加自己为好友")
		return
	}

	// 发送好友请求
	friendship, created, err := social.SendFriendRequest(userID, friendID, req.Message)
	if err == social.ErrBlockedByTarget {
		// 对方已屏蔽我：不建请求、不发通知（与发消息被屏蔽时的口径一致）
		c.Error(conf.FORBIDDEN, "对方已屏蔽你，无法发送好友请求")
		return
	}
	if err != nil {
		logs.Error("[FriendController] 发送好友请求失败: %v", err)
		c.Error(conf.SERVER_ERROR, "发送好友请求失败")
		return
	}

	// 只在这次调用真的建立（或重新发起）了请求时通知对方：
	// 关系已存在时接口照常返回成功，但不能让重复调用反复给对方推通知。
	if created {
		fromUsername, _ := social.GetUsernameByID(userID)
		c.notifyFriendEvent(
			friendID,
			userID,
			fromUsername,
			websocket.MessageTypeFriendRequest,
			map[string]interface{}{
				"from_username": fromUsername,
				"message":       req.Message,
			},
			"好友请求",
			func(pm *push.Manager) error {
				return pm.SendFriendRequestNotification(friendID, userID, fromUsername)
			},
		)
	}

	c.Success(map[string]interface{}{
		"friendship": friendship,
	})
}

// AcceptFriendRequest 接受好友请求
// @Title 接受好友请求
// @Description 接受指定用户的好友请求
// @Param body body object true "请求参数 {friend_id: int64}"
// @Success 200 {object} map[string]interface{} "接受成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/friends/accept [post]
func (c *FriendController) AcceptFriendRequest() {
	var req struct {
		FriendID int64 `json:"friend_id" valid:"Required"`
	}

	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 接受好友请求
	changed, err := social.AcceptFriendRequest(userID, req.FriendID)
	if err == social.ErrFriendRequestNotAcceptable {
		// 不存在的请求、非 pending、或发起方尝试接受自己发的请求（越权）
		c.Error(conf.FORBIDDEN, "无法接受该好友请求")
		return
	}
	if err != nil {
		logs.Error("[FriendController] 接受好友请求失败: %v", err)
		c.Error(conf.SERVER_ERROR, "接受好友请求失败")
		return
	}

	// 只在这次调用真的接受了一条请求时通知对方，重复接受不再通知（同 RejectFriendRequest）
	if changed {
		acceptorUsername, _ := social.GetUsernameByID(userID)
		c.notifyFriendEvent(
			req.FriendID,
			userID,
			acceptorUsername,
			websocket.MessageTypeFriendAccepted,
			map[string]interface{}{
				"from_username": acceptorUsername,
			},
			"好友接受",
			func(pm *push.Manager) error {
				return pm.SendFriendAcceptedNotification(req.FriendID, userID, acceptorUsername)
			},
		)
	}

	c.Success(map[string]interface{}{
		"msg": "已接受好友请求",
	})
}

// RejectFriendRequest 拒绝好友请求
// @Title 拒绝好友请求
// @Description 拒绝指定用户的好友请求
// @Param body body object true "请求参数 {friend_id: int64}"
// @Success 200 {object} map[string]interface{} "拒绝成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/friends/reject [post]
func (c *FriendController) RejectFriendRequest() {
	var req struct {
		FriendID int64 `json:"friend_id" valid:"Required"`
	}

	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 拒绝好友请求
	changed, err := social.RejectFriendRequest(userID, req.FriendID)
	if err == social.ErrFriendRequestNotRejectable {
		// 不存在的请求、非 pending、或发起方尝试拒绝自己发的请求
		c.Error(conf.FORBIDDEN, "无法拒绝该好友请求")
		return
	}
	if err != nil {
		logs.Error("[FriendController] 拒绝好友请求失败: %v", err)
		c.Error(conf.SERVER_ERROR, "拒绝好友请求失败")
		return
	}

	// 只在这次调用真的拒绝了一条请求时通知对方：重复拒绝不再通知，
	// 更不能让任何人凭一个 friend_id 就给对方发"好友拒绝"的通知和推送。
	if changed {
		rejectorUsername, _ := social.GetUsernameByID(userID)
		c.notifyFriendEvent(
			req.FriendID,
			userID,
			rejectorUsername,
			websocket.MessageTypeFriendRejected,
			map[string]interface{}{
				"from_username": rejectorUsername,
			},
			"好友拒绝",
			func(pm *push.Manager) error {
				return pm.SendFriendRejectedNotification(req.FriendID, userID, rejectorUsername)
			},
		)
	}

	c.Success(map[string]interface{}{
		"msg": "已拒绝好友请求",
	})
}

// DeleteFriend 删除好友
// @Title 删除好友
// @Description 删除指定好友
// @Param friend_id query int64 true "好友ID"
// @Success 200 {object} map[string]interface{} "删除成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/friends/delete [delete]
func (c *FriendController) DeleteFriend() {
	friendID, err := c.GetInt64("friend_id")
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 删除好友
	err = social.DeleteFriend(userID, friendID)
	if err != nil {
		logs.Error("[FriendController] 删除好友失败: %v", err)
		c.Error(conf.SERVER_ERROR, "删除好友失败")
		return
	}

	c.Success(map[string]interface{}{
		"msg": "已删除好友",
	})
}

// BlockFriend 屏蔽好友
// @Title 屏蔽好友
// @Description 屏蔽指定好友
// @Param body body object true "请求参数 {friend_id: int64}"
// @Success 200 {object} map[string]interface{} "屏蔽成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/friends/block [post]
func (c *FriendController) BlockFriend() {
	var req struct {
		FriendID int64 `json:"friend_id" valid:"Required"`
	}

	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 屏蔽好友
	err := social.BlockFriend(userID, req.FriendID)
	if err != nil {
		logs.Error("[FriendController] 屏蔽好友失败: %v", err)
		c.Error(conf.SERVER_ERROR, "屏蔽好友失败")
		return
	}

	c.Success(map[string]interface{}{
		"msg": "已屏蔽好友",
	})
}

// UnblockFriend 取消屏蔽好友
// @Title 取消屏蔽好友
// @Description 取消屏蔽指定好友
// @Param body body object true "请求参数 {friend_id: int64}"
// @Success 200 {object} map[string]interface{} "取消屏蔽成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/friends/unblock [post]
func (c *FriendController) UnblockFriend() {
	var req struct {
		FriendID int64 `json:"friend_id" valid:"Required"`
	}

	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 取消屏蔽好友
	err := social.UnblockFriend(userID, req.FriendID)
	if err != nil {
		logs.Error("[FriendController] 取消屏蔽失败: %v", err)
		c.Error(conf.SERVER_ERROR, "取消屏蔽失败")
		return
	}

	c.Success(map[string]interface{}{
		"msg": "已取消屏蔽好友",
	})
}

// GetFriendList 获取好友列表
// @Title 获取好友列表
// @Description 获取当前用户的好友列表
// @Param status query string false "好友状态(pending/accepted/blocked/deleted)"
// @Success 200 {object} map[string]interface{} "好友列表"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/friends/list [get]
func (c *FriendController) GetFriendList() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	status := c.GetString("status", "")
	var friendStatus social.FriendshipStatus
	if status != "" {
		friendStatus = social.FriendshipStatus(status)
	}

	// 获取好友列表
	friendships, err := social.GetFriendList(userID, friendStatus)
	if err != nil {
		logs.Error("[FriendController] 获取好友列表失败: %v", err)
		c.Error(conf.SERVER_ERROR, "获取好友列表失败")
		return
	}

	logs.Debug("userID: %d, friendships: %v", userID, jsonx.String(friendships))

	// 批量获取用户信息与最后在线时间，避免逐个查询的 N+1
	friendIDs := make([]int64, 0, len(friendships))
	for _, friend := range friendships {
		friendIDs = append(friendIDs, friend.FriendID)
	}
	userMap, err := auth.GetUsersByIDs(friendIDs)
	if err != nil {
		logs.Error("[FriendController] 批量获取好友用户信息失败: %v", err)
		c.Error(conf.SERVER_ERROR, "获取好友列表失败")
		return
	}
	// 在线状态（last_seen_at、is_online）只给对方那一侧也是 accepted 的好友，口径与 WS 上下线事件的扇出一致
	// （见 GetUserIDsAcceptingFriend）。拉黑或删除了我的人，其上下线事件本就不推给我，最后在线时间也不能给：
	// 否则被拉黑方仍能看到拉黑者的精确活动时间，客户端还会把 2 分钟内的 last_seen_at 推算成「在线」。
	// 查不出可见范围就整个请求失败（与上面查用户信息失败一致）：退回全量返回会泄露；当成全不可见返回也不行，
	// 客户端会把这份快照当成更新的数据，盖掉已收到的 WS 上下线事件，全部好友显示「最近在线」直到下一次对齐。
	presenceVisible, err := social.GetUserIDsAcceptingFriend(userID, friendIDs)
	if err != nil {
		logs.Error("[FriendController] 查询在线状态可见范围失败: %v", err)
		c.Error(conf.SERVER_ERROR, "获取好友列表失败")
		return
	}
	// 不可见的人连最后在线时间都不查
	visibleIDs := make([]int64, 0, len(presenceVisible))
	for _, id := range friendIDs {
		if presenceVisible[id] {
			visibleIDs = append(visibleIDs, id)
		}
	}
	lastSeenMap, err := auth.GetUsersLastSeenAt(visibleIDs)
	if err != nil {
		// 非致命：last_seen 缺失不影响列表展示
		logs.Error("[FriendController] 批量获取最后在线时间失败: %v", err)
		lastSeenMap = map[int64]*time.Time{}
	}
	// is_online 是 WS 实时上下线事件的基线：last_seen_at 只在连上/断开时写，
	// 区分不了「10 分钟前连上、现在还在线」和「10 分钟前断开」。hub 未初始化时不带该字段，客户端退回 last_seen_at 推算。
	hub := websocket.GetHub()

	// 组装返回数据，包含用户信息（含昵称、头像）
	var result []map[string]interface{}
	for _, friend := range friendships {
		username := ""
		nickname := ""
		avatar := ""
		if user, ok := userMap[friend.FriendID]; ok && user != nil {
			username = user.Username
			nickname = user.Nickname
			avatar = user.AvatarURL
		} else {
			username, _ = social.GetUsernameByID(friend.FriendID)
		}

		var lastSeenAt int64 // 不可见时保持 0，客户端 Friend.fromJson 解析为 null
		if ts, ok := lastSeenMap[friend.FriendID]; ok && ts != nil && presenceVisible[friend.FriendID] {
			lastSeenAt = ts.Unix()
		}

		item := map[string]interface{}{
			"user_id":      friend.FriendID,
			"username":     username,
			"nickname":     nickname,
			"avatar":       avatar,
			"status":       friend.Status,
			"is_initiator": friend.InitiatorID == userID,
			"message":      friend.Message,
			"created_at":   friend.CreatedAt.Unix(),
			"last_seen_at": lastSeenAt,
		}
		if hub != nil && presenceVisible[friend.FriendID] {
			item["is_online"] = hub.IsUserOnline(friend.FriendID)
		}
		result = append(result, item)
	}

	c.Success(map[string]interface{}{
		"friends": result,
		"total":   len(result),
	})
}

// GetPendingRequests 获取待处理的好友请求
// @Title 获取待处理的好友请求
// @Description 获取收到的待处理好友请求
// @Success 200 {object} map[string]interface{} "好友请求列表"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/friends/requests [get]
func (c *FriendController) GetPendingRequests() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 获取待处理的好友请求
	requests, err := social.GetPendingRequests(userID)
	if err != nil {
		logs.Error("[FriendController] 获取好友请求失败: %v", err)
		c.Error(conf.SERVER_ERROR, "获取好友请求失败")
		return
	}

	logs.Debug("userID: %d, requests: %v", userID, jsonx.String(requests))

	// 批量获取请求发起方用户信息，避免逐个查询的 N+1
	requestIDs := make([]int64, 0, len(requests))
	for _, req := range requests {
		requestIDs = append(requestIDs, req.FriendID)
	}
	userMap, err := auth.GetUsersByIDs(requestIDs)
	if err != nil {
		logs.Error("[FriendController] 批量获取好友请求用户信息失败: %v", err)
		c.Error(conf.SERVER_ERROR, "获取好友请求失败")
		return
	}

	// 组装返回数据，包含用户信息（含昵称、头像）
	var result []map[string]interface{}
	for _, req := range requests {
		username := ""
		nickname := ""
		avatar := ""
		if user, ok := userMap[req.FriendID]; ok && user != nil {
			username = user.Username
			nickname = user.Nickname
			avatar = user.AvatarURL
		} else {
			username, _ = social.GetUsernameByID(req.FriendID)
		}

		result = append(result, map[string]interface{}{
			"user_id":      req.FriendID,
			"username":     username,
			"nickname":     nickname,
			"avatar":       avatar,
			"status":       req.Status,
			"is_initiator": req.InitiatorID == userID,
			"message":      req.Message,
			"created_at":   req.CreatedAt.Unix(),
		})
	}

	c.Success(map[string]interface{}{
		"requests": result,
		"total":    len(result),
	})
}

// CheckFriendStatus 检查好友关系状态
// @Title 检查好友关系状态
// @Description 检查与指定用户的好友关系状态
// @Param friend_id query int64 true "好友ID"
// @Success 200 {object} map[string]interface{} "好友状态"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/friends/status [get]
func (c *FriendController) CheckFriendStatus() {
	friendID, err := c.GetInt64("friend_id")
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 获取好友状态
	status, err := social.GetFriendshipStatus(userID, friendID)
	if err != nil {
		logs.Error("[FriendController] 获取好友状态失败: %v", err)
		c.Error(conf.SERVER_ERROR, "获取好友状态失败")
		return
	}

	isFriend := social.IsFriend(userID, friendID)

	c.Success(map[string]interface{}{
		"status":    status,
		"is_friend": isFriend,
	})
}
