package api

import (
	"secure-chat/conf"
	"secure-chat/models/auth"
	"secure-chat/models/social"
	"secure-chat/services/push"
	"secure-chat/services/websocket"
	"std-library-slim/json"
	"time"

	"github.com/beego/beego/v2/core/logs"
)

// FriendController 好友关系控制器
type FriendController struct {
	BaseController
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
	friendship, err := social.SendFriendRequest(userID, friendID, req.Message)
	if err != nil {
		logs.Error("[FriendController] 发送好友请求失败: %v", err)
		c.Error(conf.SERVER_ERROR, "发送好友请求失败")
		return
	}

	// 通过 WebSocket 通知对方有新的好友请求
	fromUsername, _ := social.GetUsernameByID(userID)
	if hub := websocket.GetHub(); hub != nil {
		wsMsg := &websocket.WebSocketMessage{
			Type:       websocket.MessageTypeFriendRequest,
			ToUserID:   friendID,
			FromUserID: userID,
			Timestamp:  time.Now().Unix(),
			Metadata: map[string]interface{}{
				"from_username": fromUsername,
				"message":       req.Message,
			},
		}
		if !hub.SendToUser(wsMsg) {
			// 用户离线，存入离线队列，上线后自动投递
			hub.QueueOfflineNotification(friendID, wsMsg)
			logs.Info("[FriendController] 好友请求通知已入离线队列: to=%d", friendID)

			pushManager := push.GetManager()
			if pushManager != nil && pushManager.IsEnabled() {
				pushErr := pushManager.SendFriendRequestNotification(friendID, userID, fromUsername)
				if pushErr != nil {
					logs.Error("[FriendController] 好友请求推送失败: %v", pushErr)
				}
			}
		}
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
	err := social.AcceptFriendRequest(userID, req.FriendID)
	if err != nil {
		logs.Error("[FriendController] 接受好友请求失败: %v", err)
		c.Error(conf.SERVER_ERROR, "接受好友请求失败")
		return
	}

	// 通过 WebSocket 通知对方好友请求已被接受
	acceptorUsername, _ := social.GetUsernameByID(userID)
	if hub := websocket.GetHub(); hub != nil {
		wsMsg := &websocket.WebSocketMessage{
			Type:       websocket.MessageTypeFriendAccepted,
			ToUserID:   req.FriendID,
			FromUserID: userID,
			Timestamp:  time.Now().Unix(),
			Metadata: map[string]interface{}{
				"from_username": acceptorUsername,
			},
		}
		if !hub.SendToUser(wsMsg) {
			hub.QueueOfflineNotification(req.FriendID, wsMsg)
			logs.Info("[FriendController] 好友接受通知已入离线队列: to=%d", req.FriendID)

			pushManager := push.GetManager()
			if pushManager != nil && pushManager.IsEnabled() {
				pushErr := pushManager.SendFriendAcceptedNotification(req.FriendID, userID, acceptorUsername)
				if pushErr != nil {
					logs.Error("[FriendController] 好友接受推送失败: %v", pushErr)
				}
			}
		}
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
	err := social.RejectFriendRequest(userID, req.FriendID)
	if err != nil {
		logs.Error("[FriendController] 拒绝好友请求失败: %v", err)
		c.Error(conf.SERVER_ERROR, "拒绝好友请求失败")
		return
	}

	// 通过 WebSocket 通知请求发起方：你的好友请求已被拒绝
	rejectorUsername, _ := social.GetUsernameByID(userID)
	if hub := websocket.GetHub(); hub != nil {
		wsMsg := &websocket.WebSocketMessage{
			Type:       websocket.MessageTypeFriendRejected,
			ToUserID:   req.FriendID,
			FromUserID: userID,
			Timestamp:  time.Now().Unix(),
			Metadata: map[string]interface{}{
				"from_username": rejectorUsername,
			},
		}
		if !hub.SendToUser(wsMsg) {
			hub.QueueOfflineNotification(req.FriendID, wsMsg)
			logs.Info("[FriendController] 好友拒绝通知已入离线队列: to=%d", req.FriendID)

			pushManager := push.GetManager()
			if pushManager != nil && pushManager.IsEnabled() {
				pushErr := pushManager.SendFriendRejectedNotification(req.FriendID, userID, rejectorUsername)
				if pushErr != nil {
					logs.Error("[FriendController] 好友拒绝推送失败: %v", pushErr)
				}
			}
		}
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

	logs.Debug("userID: %d, friendships: %v", userID, json.String(friendships))

	// 组装返回数据，包含用户信息（含昵称、头像）
	var result []map[string]interface{}
	for _, friend := range friendships {
		user, err := auth.GetUserByID(friend.FriendID)
		username := ""
		nickname := ""
		avatar := ""
		if err == nil && user != nil {
			username = user.Username
			if user.Nickname != "" {
				nickname = user.Nickname
			}
			if user.AvatarURL != "" {
				avatar = user.AvatarURL
			}
		} else {
			username, _ = social.GetUsernameByID(friend.FriendID)
		}

		result = append(result, map[string]interface{}{
			"user_id":      friend.FriendID,
			"username":     username,
			"nickname":     nickname,
			"avatar":       avatar,
			"status":       friend.Status,
			"is_initiator": friend.InitiatorID == userID,
			"message":      friend.Message,
			"created_at":   friend.CreatedAt.Unix(),
		})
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

	logs.Debug("userID: %d, requests: %v", userID, json.String(requests))

	// 组装返回数据，包含用户信息（含昵称、头像）
	var result []map[string]interface{}
	for _, req := range requests {
		user, err := auth.GetUserByID(req.FriendID)
		username := ""
		nickname := ""
		avatar := ""
		if err == nil && user != nil {
			username = user.Username
			if user.Nickname != "" {
				nickname = user.Nickname
			}
			if user.AvatarURL != "" {
				avatar = user.AvatarURL
			}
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
