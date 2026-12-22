package api

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/auth"
	"secure-chat/models/social"
	syncevent "secure-chat/models/sync"
	"secure-chat/services/push"
	"secure-chat/services/ratelimit"
	"secure-chat/services/websocket"
	"secure-chat/utils"
	"strings"
	"time"

	"github.com/beego/beego/v2/core/logs"
)

// 重新申请群密钥：每个账号每小时的上限
const rerequestKeyMaxPerHour = 20

var rerequestKeyLimiter = ratelimit.New(rerequestKeyMaxPerHour, time.Hour)

// GroupController 群组控制器
type GroupController struct {
	BaseController
}

// CreateGroup 创建群组
// @Title 创建群组
// @Description 创建新群组
// @Param body body object true "请求参数 {group_name: string, description: string, avatar: string, is_private: bool}"
// @Success 200 {object} map[string]interface{} "创建成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/create [post]
func (c *GroupController) CreateGroup() {
	var req struct {
		GroupName   string `json:"group_name" valid:"Required"`
		Description string `json:"description"`
		Avatar      string `json:"avatar"`
		IsPrivate   bool   `json:"is_private"`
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

	// 创建群组
	group, err := social.CreateGroup(userID, req.GroupName, req.Description, req.Avatar, req.IsPrivate)
	if err != nil {
		logs.Error("[GroupController] 创建群组失败: %v", err)
		c.Error(conf.SERVER_ERROR, "创建群组失败")
		return
	}

	c.Success(map[string]interface{}{
		"group_id": group.ID,
		"group":    group,
	})
}

// GetGroup 获取群组信息
// @Title 获取群组信息
// @Description 获取指定群组的详细信息
// @Param group_id query int64 true "群组ID"
// @Success 200 {object} map[string]interface{} "群组信息"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/info [get]
func (c *GroupController) GetGroup() {
	groupID, err := c.GetInt64("group_id")
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 检查是否是群组成员
	if !social.IsGroupMember(groupID, userID) {
		c.Error(conf.FORBIDDEN, "无权查看此群组")
		return
	}

	// 获取群组信息
	group, err := social.GetGroupByID(groupID)
	if err != nil {
		logs.Error("[GroupController] 获取群组信息失败: %v", err)
		c.Error(conf.SERVER_ERROR, "获取群组信息失败")
		return
	}

	// 查询当前用户在群组中的角色
	var myRole string
	member, _ := social.GetGroupMember(groupID, userID)
	if member != nil {
		myRole = string(member.Role)
	}

	groupResp := map[string]interface{}{
		"id":           group.ID,
		"group_name":   group.GroupName,
		"description":  group.Description,
		"avatar":       group.Avatar,
		"owner_id":     group.OwnerID,
		"member_count": social.GetGroupMemberCount(group.ID),
		"max_members":  group.MaxMembers,
		"is_private":   group.IsPrivate,
		"invite_code":  group.InviteCode,
		"my_role":      myRole,
		"created_at":   group.CreatedAt,
		"updated_at":   group.UpdatedAt,
	}

	c.Success(map[string]interface{}{
		"group": groupResp,
	})
}

// UpdateGroup 更新群组信息
// @Title 更新群组信息
// @Description 更新群组名称、描述或头像
// @Param body body object true "请求参数 {group_id: int64, group_name: string, description: string, avatar: string}"
// @Success 200 {object} map[string]interface{} "更新成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 403 {object} map[string]interface{} "无权限"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/update [put]
func (c *GroupController) UpdateGroup() {
	var req struct {
		GroupID     int64  `json:"group_id" valid:"Required"`
		GroupName   string `json:"group_name"`
		Description string `json:"description"`
		Avatar      string `json:"avatar"`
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

	// 检查是否是管理员
	if !social.IsGroupAdmin(req.GroupID, userID) {
		c.Error(conf.FORBIDDEN, "仅管理员可以修改群组信息")
		return
	}

	// 更新群组信息
	err := social.UpdateGroup(req.GroupID, req.GroupName, req.Description, req.Avatar)
	if err != nil {
		logs.Error("[GroupController] 更新群组失败: %v", err)
		c.Error(conf.SERVER_ERROR, "更新群组失败")
		return
	}

	c.Success(map[string]interface{}{
		"msg": "群组信息已更新",
	})
}

// UploadGroupAvatar 上传群组头像
// @Title 上传群组头像
// @Description 上传群组头像文件，返回 avatar 路径；需随后调用 update 接口更新群组 avatar 字段
// @Param group_id formData int true "群组ID"
// @Param avatar formData file true "头像文件"
// @Success 200 {object} map[string]interface{} "上传成功，返回 avatar"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 403 {object} map[string]interface{} "无权限"
// @router /api/v1/groups/avatar [post]
func (c *GroupController) UploadGroupAvatar() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	groupID, err := c.GetInt64("group_id")
	if err != nil || groupID <= 0 {
		c.Error(conf.PARAMS_ERROR, "请提供群组ID")
		return
	}

	if !social.IsGroupAdmin(groupID, userID) {
		c.Error(conf.FORBIDDEN, "仅管理员可设置群头像")
		return
	}

	file, header, err := c.GetFile("avatar")
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "请上传头像文件")
		return
	}
	defer file.Close()

	const maxAvatarSize = 5 * 1024 * 1024 // 5MB
	if header.Size <= 0 {
		c.Error(conf.PARAMS_ERROR, "头像文件不能为空")
		return
	}
	if header.Size > maxAvatarSize {
		c.Error(conf.PARAMS_ERROR, "头像文件不能超过5MB")
		return
	}

	ext := strings.ToLower(filepath.Ext(header.Filename))
	switch ext {
	case ".jpg", ".jpeg", ".png", ".webp":
	default:
		c.Error(conf.PARAMS_ERROR, "仅支持 jpg/jpeg/png/webp 格式")
		return
	}

	dir := filepath.Join("uploads", "avatars", "groups")
	if err := os.MkdirAll(dir, 0755); err != nil {
		logs.Error("[UploadGroupAvatar] 创建目录失败: %v", err)
		c.Error(conf.SERVER_ERROR, "创建上传目录失败")
		return
	}

	randomBytes := make([]byte, 8)
	if _, err := rand.Read(randomBytes); err != nil {
		logs.Error("[UploadGroupAvatar] 生成随机文件名失败: %v", err)
		c.Error(conf.SERVER_ERROR, "生成文件名失败")
		return
	}

	filename := fmt.Sprintf("%d_%d_%s%s", groupID, time.Now().Unix(), hex.EncodeToString(randomBytes), ext)
	savePath := filepath.Join(dir, filename)

	dst, err := os.Create(savePath)
	if err != nil {
		logs.Error("[UploadGroupAvatar] 创建文件失败: %v", err)
		c.Error(conf.SERVER_ERROR, "保存头像失败")
		return
	}
	defer dst.Close()

	if _, err := io.Copy(dst, file); err != nil {
		logs.Error("[UploadGroupAvatar] 写入文件失败: %v", err)
		c.Error(conf.SERVER_ERROR, "写入头像失败")
		return
	}

	scheme := "http"
	if c.Ctx.Request.TLS != nil || strings.EqualFold(c.Ctx.Input.Header("X-Forwarded-Proto"), "https") {
		scheme = "https"
	}
	avatarPath := "/uploads/avatars/groups/" + filename
	avatarURL := fmt.Sprintf("%s://%s%s", scheme, c.Ctx.Request.Host, avatarPath)

	c.Success(map[string]interface{}{
		"avatar": avatarURL,
	})
}

// DeleteGroup 解散群组
// @Title 解散群组
// @Description 删除群组（仅群主可操作）
// @Param body body object true "请求参数 {group_id: int64}"
// @Success 200 {object} map[string]interface{} "删除成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 403 {object} map[string]interface{} "无权限"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/delete [delete]
func (c *GroupController) DeleteGroup() {
	var req struct {
		GroupID int64 `json:"group_id" valid:"Required"`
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

	// 检查是否是群主
	if !social.IsGroupOwner(req.GroupID, userID) {
		c.Error(conf.FORBIDDEN, "仅群主可以解散群组")
		return
	}

	// 获取群组信息（用于通知）
	group, _ := social.GetGroupByID(req.GroupID)
	groupName := ""
	if group != nil {
		groupName = group.GroupName
	}

	// 先获取成员列表（删除后无法获取）
	members, _ := social.GetGroupMembers(req.GroupID)

	// 删除群组（含消息、成员、密钥）
	err := social.DeleteGroup(req.GroupID)
	if err != nil {
		logs.Error("[GroupController] 删除群组失败: %v", err)
		c.Error(conf.SERVER_ERROR, "删除群组失败")
		return
	}

	// 通知所有成员群组已解散
	utils.SafeGo("GroupController.dissolveGroup.notify", func() {
		hub := websocket.GetHub()
		if hub == nil || members == nil {
			return
		}
		for _, member := range members {
			wsMsg := &websocket.WebSocketMessage{
				Type:       websocket.MessageTypeGroupDissolved,
				ToUserID:   member.UserID,
				FromUserID: userID,
				Timestamp:  time.Now().Unix(),
				Metadata: map[string]interface{}{
					"group_id":   req.GroupID,
					"group_name": groupName,
				},
			}
			hub.SendToUser(wsMsg)
		}
	})

	c.Success(map[string]interface{}{
		"msg": "群组已解散",
	})
}

// GetUserGroups 获取用户加入的群组列表
// @Title 获取用户群组列表
// @Description 获取当前用户加入的所有群组
// @Success 200 {object} map[string]interface{} "群组列表"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/list [get]
func (c *GroupController) GetUserGroups() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 获取用户群组列表
	groups, err := social.GetUserGroups(userID)
	if err != nil {
		logs.Error("[GroupController] 获取用户群组失败: %v", err)
		c.Error(conf.SERVER_ERROR, "获取用户群组失败")
		return
	}

	// 批量查询各群成员数与未读数，避免逐群 N+1 查询。
	// map 缺键时取零值 0，与原先 GetGroupMemberCount/GetUnreadGroupMessagesCount 返回 0 一致。
	groupIDs := make([]int64, 0, len(groups))
	for _, group := range groups {
		groupIDs = append(groupIDs, group.ID)
	}
	memberCounts := social.GetGroupMemberCounts(groupIDs)
	unreadCounts := social.GetUnreadGroupMessagesCounts(groupIDs, userID)
	lastMessageTimes := social.GetGroupLastMessageTimes(groupIDs)

	// 为每个群组附加 member_count 和 unread_count
	groupsResp := make([]map[string]interface{}, 0, len(groups))
	for _, group := range groups {
		item := map[string]interface{}{
			"id":           group.ID,
			"group_name":   group.GroupName,
			"description":  group.Description,
			"avatar":       group.Avatar,
			"owner_id":     group.OwnerID,
			"member_count": memberCounts[group.ID],
			"max_members":  group.MaxMembers,
			"is_private":   group.IsPrivate,
			"invite_code":  group.InviteCode,
			"unread_count": unreadCounts[group.ID],
			"created_at":   group.CreatedAt,
			"updated_at":   group.UpdatedAt,
		}
		// 最后一条聊天消息的时间，客户端据此把最活跃的群排在上面；没有消息时为 null
		item["last_message_at"] = nil
		if t, ok := lastMessageTimes[group.ID]; ok {
			item["last_message_at"] = t
		}
		groupsResp = append(groupsResp, item)
	}

	c.Success(map[string]interface{}{
		"groups": groupsResp,
		"total":  len(groupsResp),
	})
}

// JoinGroup 加入群组
// @Title 加入群组
// @Description 通过邀请码加入群组
// @Param body body object true "请求参数 {invite_code: string} 或 {group_id: int64}"
// @Success 200 {object} map[string]interface{} "加入成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/join [post]
func (c *GroupController) JoinGroup() {
	var req struct {
		GroupID    int64  `json:"group_id"`
		InviteCode string `json:"invite_code"`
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

	// 优先通过邀请码查找群组
	groupID := req.GroupID
	usedInviteCode := false
	if req.InviteCode != "" {
		group, err := social.GetGroupByInviteCode(req.InviteCode)
		if err != nil {
			logs.Error("[GroupController] 通过邀请码查询群组失败: %v", err)
			c.Error(conf.SERVER_ERROR, "查询群组失败")
			return
		}
		if group == nil {
			c.Error(conf.PARAMS_ERROR, "邀请码无效，找不到对应群组")
			return
		}
		groupID = group.ID
		usedInviteCode = true // 邀请码本身即授权，可加入私有群
	}

	if groupID == 0 {
		c.Error(conf.PARAMS_ERROR, "请提供邀请码或群组ID")
		return
	}

	// 检查是否已是群成员
	if social.IsGroupMember(groupID, userID) {
		c.Success(map[string]interface{}{
			"msg":      "你已经是该群成员",
			"group_id": groupID,
		})
		return
	}

	// 未通过有效邀请码（即凭 group_id 直接加入）时，私有群必须凭邀请码，禁止潜入
	if !usedInviteCode {
		joinable, err := social.IsGroupPubliclyJoinable(groupID)
		if err != nil {
			c.Error(conf.GROUP_NOT_FOUND, "群组不存在")
			return
		}
		if !joinable {
			c.Error(conf.GROUP_PERMISSION_DENIED, "私有群需要邀请码才能加入")
			return
		}
	}

	// 添加成员
	err := social.AddGroupMember(groupID, userID, social.RoleMember, "")
	if err != nil {
		logs.Error("[GroupController] 加入群组失败: %v", err)
		c.Error(conf.SERVER_ERROR, "加入群组失败")
		return
	}

	// 持久化系统通知到群消息历史
	utils.SafeGo("GroupController.joinGroup.systemNotice", func() {
		// 优先从成员列表取 DisplayName（群昵称 > 全局昵称 > username）
		displayName := ""
		if members, mErr := social.GetGroupMembers(groupID); mErr == nil {
			for _, m := range members {
				if m.UserID == userID {
					displayName = m.DisplayName
					break
				}
			}
		}
		if displayName == "" {
			if u, uErr := auth.GetUserByID(userID); uErr == nil {
				if u.Nickname != "" {
					displayName = u.Nickname
				} else {
					displayName = u.Username
				}
			}
		}
		noticeJSON, _ := json.Marshal(map[string]interface{}{
			"action": "joined",
			"name":   displayName,
		})
		_ = social.CreateSystemNotice(groupID, string(noticeJSON))
	})

	// 通知所有在线群成员（含加入者本人）：有新成员加入
	utils.SafeGo("GroupController.joinGroup.memberNotify", func() {
		hub := websocket.GetHub()
		if hub == nil {
			return
		}
		members, mErr := social.GetGroupMembers(groupID)
		if mErr != nil {
			return
		}
		// 从成员列表取加入者的显示名（群昵称 > 全局昵称 > username）
		newDisplayName := ""
		for _, m := range members {
			if m.UserID == userID {
				newDisplayName = m.DisplayName
				break
			}
		}
		if newDisplayName == "" {
			if u, uErr := auth.GetUserByID(userID); uErr == nil {
				if u.Nickname != "" {
					newDisplayName = u.Nickname
				} else {
					newDisplayName = u.Username
				}
			}
		}
		groupName := ""
		if g, gErr := social.GetGroupByID(groupID); gErr == nil {
			groupName = g.GroupName
		}
		for _, member := range members {
			wsMsg := &websocket.WebSocketMessage{
				Type:       websocket.MessageTypeGroupMemberJoined,
				ToUserID:   member.UserID,
				FromUserID: userID,
				Timestamp:  time.Now().Unix(),
				Metadata: map[string]interface{}{
					"group_id":      groupID,
					"group_name":    groupName,
					"new_user_id":   userID,
					"new_username":  newDisplayName,
					"is_self_added": member.UserID == userID,
					"join_reason":   "self",
				},
			}
			hub.SendToUser(wsMsg)
		}
	})

	c.Success(map[string]interface{}{
		"msg":      "已加入群组",
		"group_id": groupID,
	})
}

// LeaveGroup 退出群组
// @Title 退出群组
// @Description 退出指定群组
// @Param body body object true "请求参数 {group_id: int64}"
// @Success 200 {object} map[string]interface{} "退出成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/leave [post]
func (c *GroupController) LeaveGroup() {
	var req struct {
		GroupID int64 `json:"group_id" valid:"Required"`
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

	// 群主不能退出群组，需要先转让群主或解散群组
	if social.IsGroupOwner(req.GroupID, userID) {
		c.Error(conf.GROUP_OWNER_CANNOT_LEAVE, "请先转让群主或解散群组")
		return
	}

	// 移除成员并清理其群密钥（事务，避免成员已移除但密钥残留）
	err := social.RemoveGroupMemberAndKey(req.GroupID, userID)
	if err != nil {
		logs.Error("[GroupController] 退出群组失败: %v", err)
		c.Error(conf.SERVER_ERROR, "退出群组失败")
		return
	}

	// 持久化系统通知
	utils.SafeGo("GroupController.leaveGroup.systemNotice", func() {
		displayName := ""
		if u, uErr := auth.GetUserByID(userID); uErr == nil {
			if u.Nickname != "" {
				displayName = u.Nickname
			} else {
				displayName = u.Username
			}
		}
		noticeJSON, _ := json.Marshal(map[string]interface{}{
			"action": "left",
			"name":   displayName,
		})
		_ = social.CreateSystemNotice(req.GroupID, string(noticeJSON))
	})

	// 通知在线群成员：有成员退出（用于触发密钥轮换）
	utils.SafeGo("GroupController.leaveGroup.memberNotify", func() {
		hub := websocket.GetHub()
		if hub == nil {
			return
		}
		members, mErr := social.GetGroupMembers(req.GroupID)
		if mErr != nil {
			return
		}
		removedUsername := ""
		if u, uErr := auth.GetUserByID(userID); uErr == nil {
			if u.Nickname != "" {
				removedUsername = u.Nickname
			} else {
				removedUsername = u.Username
			}
		}
		for _, member := range members {
			wsMsg := &websocket.WebSocketMessage{
				Type:       websocket.MessageTypeGroupMemberRemoved,
				ToUserID:   member.UserID,
				FromUserID: userID,
				Timestamp:  time.Now().Unix(),
				Metadata: map[string]interface{}{
					"group_id":         req.GroupID,
					"removed_user_id":  userID,
					"removed_username": removedUsername,
					"reason":           "left",
				},
			}
			hub.SendToUser(wsMsg)
		}
	})

	c.Success(map[string]interface{}{
		"msg": "已退出群组",
	})
}

// GetGroupMembers 获取群组成员列表
// @Title 获取群组成员列表
// @Description 获取指定群组的所有成员
// @Param group_id query int64 true "群组ID"
// @Success 200 {object} map[string]interface{} "成员列表"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/members [get]
func (c *GroupController) GetGroupMembers() {
	groupID, err := c.GetInt64("group_id")
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 检查是否是群组成员
	if !social.IsGroupMember(groupID, userID) {
		c.Error(conf.FORBIDDEN, "无权查看群组成员")
		return
	}

	// 获取群组成员
	members, err := social.GetGroupMembers(groupID)
	if err != nil {
		logs.Error("[GroupController] 获取群组成员失败: %v", err)
		c.Error(conf.SERVER_ERROR, "获取群组成员失败")
		return
	}

	c.Success(map[string]interface{}{
		"members": members,
		"total":   len(members),
	})
}

// InviteMember 邀请成员加入群组
// @Title 邀请成员
// @Description 邀请用户加入群组
// @Param body body object true "请求参数 {group_id: int64, user_id: int64}"
// @Success 200 {object} map[string]interface{} "邀请成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 403 {object} map[string]interface{} "无权限"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/invite [post]
func (c *GroupController) InviteMember() {
	var req struct {
		GroupID int64   `json:"group_id" valid:"Required"`
		UserID  int64   `json:"user_id"`
		UserIDs []int64 `json:"user_ids"`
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

	if !social.IsGroupMember(req.GroupID, userID) {
		c.Error(conf.FORBIDDEN, "无权邀请成员")
		return
	}

	// 兼容单个和批量邀请
	inviteIDs := req.UserIDs
	if len(inviteIDs) == 0 && req.UserID > 0 {
		inviteIDs = []int64{req.UserID}
	}
	if len(inviteIDs) == 0 {
		c.Error(conf.PARAMS_ERROR, "请提供要邀请的用户")
		return
	}

	successCount := 0
	var addedUserIDs []int64
	for _, inviteeID := range inviteIDs {
		if social.IsGroupMember(req.GroupID, inviteeID) {
			continue
		}
		err := social.AddGroupMember(req.GroupID, inviteeID, social.RoleMember, "")
		if err != nil {
			logs.Error("[GroupController] 邀请成员失败: user=%d, err=%v", inviteeID, err)
			continue
		}
		successCount++
		addedUserIDs = append(addedUserIDs, inviteeID)
	}

	// 持久化系统通知到群消息历史
	if len(addedUserIDs) > 0 {
		utils.SafeGo("GroupController.inviteMembers.systemNotice", func() {
			// 从成员列表取 DisplayName（群昵称 > 全局昵称 > username）
			members, _ := social.GetGroupMembers(req.GroupID)
			memberMap := make(map[int64]string, len(members))
			for _, m := range members {
				memberMap[m.UserID] = m.DisplayName
			}
			inviterName := memberMap[userID]
			if inviterName == "" {
				if u, uErr := auth.GetUserByID(userID); uErr == nil {
					if u.Nickname != "" {
						inviterName = u.Nickname
					} else {
						inviterName = u.Username
					}
				}
			}
			var names []string
			for _, id := range addedUserIDs {
				if dn, ok := memberMap[id]; ok {
					names = append(names, dn)
				} else if u, uErr := auth.GetUserByID(id); uErr == nil {
					if u.Nickname != "" {
						names = append(names, u.Nickname)
					} else {
						names = append(names, u.Username)
					}
				}
			}
			noticeJSON, _ := json.Marshal(map[string]interface{}{
				"action":  "invited",
				"names":   names,
				"inviter": inviterName,
			})
			_ = social.CreateSystemNotice(req.GroupID, string(noticeJSON))
		})
	}

	// 通知所有在线群成员（包括新成员自己，让新成员客户端刷新群组列表）
	if len(addedUserIDs) > 0 {
		utils.SafeGo("GroupController.inviteMembers.memberNotify", func() {
			hub := websocket.GetHub()
			if hub == nil {
				return
			}
			members, mErr := social.GetGroupMembers(req.GroupID)
			if mErr != nil {
				return
			}
			newIDSet := make(map[int64]bool, len(addedUserIDs))
			for _, id := range addedUserIDs {
				newIDSet[id] = true
			}
			// 从成员列表构建 ID → DisplayName 映射（群昵称 > 全局昵称 > username）
			memberDisplayMap := make(map[int64]string, len(members))
			for _, m := range members {
				memberDisplayMap[m.UserID] = m.DisplayName
			}
			newUsernames := make(map[int64]string, len(addedUserIDs))
			for _, id := range addedUserIDs {
				if dn, ok := memberDisplayMap[id]; ok {
					newUsernames[id] = dn
				} else if u, uErr := auth.GetUserByID(id); uErr == nil {
					if u.Nickname != "" {
						newUsernames[id] = u.Nickname
					} else {
						newUsernames[id] = u.Username
					}
				}
			}
			inviterUsername := ""
			if dn, ok := memberDisplayMap[userID]; ok {
				inviterUsername = dn
			} else if u, uErr := auth.GetUserByID(userID); uErr == nil {
				if u.Nickname != "" {
					inviterUsername = u.Nickname
				} else {
					inviterUsername = u.Username
				}
			}
			groupName := ""
			if g, err := social.GetGroupByID(req.GroupID); err == nil {
				groupName = g.GroupName
			}
			for _, member := range members {
				wsMsg := &websocket.WebSocketMessage{
					Type:       websocket.MessageTypeGroupMemberJoined,
					ToUserID:   member.UserID,
					FromUserID: userID,
					Timestamp:  time.Now().Unix(),
					Metadata: map[string]interface{}{
						"group_id":          req.GroupID,
						"group_name":        groupName,
						"new_user_ids":      addedUserIDs,
						"new_usernames":     newUsernames,
						"is_self_added":     newIDSet[member.UserID],
						"join_reason":       "invited",
						"inviter_username":  inviterUsername,
					},
				}
				hub.SendToUser(wsMsg)
			}
		})
	}

	c.Success(map[string]interface{}{
		"msg":            fmt.Sprintf("已邀请 %d 位成员加入群组", successCount),
		"success_count":  successCount,
		"added_user_ids": addedUserIDs,
	})
}

// RemoveMember 移除群组成员
// @Title 移除群组成员
// @Description 移除指定成员（管理员权限）
// @Param body body object true "请求参数 {group_id: int64, user_id: int64}"
// @Success 200 {object} map[string]interface{} "移除成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 403 {object} map[string]interface{} "无权限"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/remove-member [post]
func (c *GroupController) RemoveMember() {
	var req struct {
		GroupID int64 `json:"group_id" valid:"Required"`
		UserID  int64 `json:"user_id" valid:"Required"`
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

	// 检查是否是管理员
	if !social.IsGroupAdmin(req.GroupID, userID) {
		c.Error(conf.FORBIDDEN, "仅管理员可以移除成员")
		return
	}

	// 禁止移除群主
	targetMember, _ := social.GetGroupMember(req.GroupID, req.UserID)
	if targetMember != nil && targetMember.Role == social.RoleOwner {
		c.Error(conf.FORBIDDEN, "无法移除群主")
		return
	}

	// 移除成员并清理其群密钥（事务，避免成员已移除但密钥残留）
	err := social.RemoveGroupMemberAndKey(req.GroupID, req.UserID)
	if err != nil {
		logs.Error("[GroupController] 移除成员失败: %v", err)
		c.Error(conf.SERVER_ERROR, "移除成员失败")
		return
	}

	// 持久化系统通知
	utils.SafeGo("GroupController.removeMember.systemNotice", func() {
		// 被移除者已不在成员列表，用全局昵称
		removedName := ""
		if u, uErr := auth.GetUserByID(req.UserID); uErr == nil {
			if u.Nickname != "" {
				removedName = u.Nickname
			} else {
				removedName = u.Username
			}
		}
		// 操作者仍在群中，优先从成员列表取 DisplayName
		operatorName := ""
		if members, mErr := social.GetGroupMembers(req.GroupID); mErr == nil {
			for _, m := range members {
				if m.UserID == userID {
					operatorName = m.DisplayName
					break
				}
			}
		}
		if operatorName == "" {
			if u, uErr := auth.GetUserByID(userID); uErr == nil {
				if u.Nickname != "" {
					operatorName = u.Nickname
				} else {
					operatorName = u.Username
				}
			}
		}
		noticeJSON, _ := json.Marshal(map[string]interface{}{
			"action":   "kicked",
			"name":     removedName,
			"operator": operatorName,
		})
		_ = social.CreateSystemNotice(req.GroupID, string(noticeJSON))
	})

	// 通知在线群成员：有成员被移除（用于触发密钥轮换）
	utils.SafeGo("GroupController.removeMember.memberNotify", func() {
		hub := websocket.GetHub()
		if hub == nil {
			return
		}
		members, mErr := social.GetGroupMembers(req.GroupID)
		if mErr != nil {
			return
		}
		// 获取被移除用户的显示名（已不在成员列表，用全局昵称 > username）
		removedUsername := ""
		if u, uErr := auth.GetUserByID(req.UserID); uErr == nil {
			if u.Nickname != "" {
				removedUsername = u.Nickname
			} else {
				removedUsername = u.Username
			}
		}
		// 获取操作者的显示名（群昵称 > 全局昵称 > username）
		operatorUsername := ""
		for _, m := range members {
			if m.UserID == userID {
				operatorUsername = m.DisplayName
				break
			}
		}
		if operatorUsername == "" {
			if u, uErr := auth.GetUserByID(userID); uErr == nil {
				if u.Nickname != "" {
					operatorUsername = u.Nickname
				} else {
					operatorUsername = u.Username
				}
			}
		}
		for _, member := range members {
			wsMsg := &websocket.WebSocketMessage{
				Type:       websocket.MessageTypeGroupMemberRemoved,
				ToUserID:   member.UserID,
				FromUserID: userID,
				Timestamp:  time.Now().Unix(),
				Metadata: map[string]interface{}{
					"group_id":          req.GroupID,
					"removed_user_id":   req.UserID,
					"removed_username":  removedUsername,
					"operator_username": operatorUsername,
					"reason":            "kicked",
				},
			}
			hub.SendToUser(wsMsg)
		}
		// 也通知被移除的用户本人
		wsMsg := &websocket.WebSocketMessage{
			Type:       websocket.MessageTypeGroupMemberRemoved,
			ToUserID:   req.UserID,
			FromUserID: userID,
			Timestamp:  time.Now().Unix(),
			Metadata: map[string]interface{}{
				"group_id":          req.GroupID,
				"removed_user_id":   req.UserID,
				"removed_username":  removedUsername,
				"operator_username": operatorUsername,
				"reason":            "kicked",
			},
		}
		hub.SendToUser(wsMsg)
	})

	c.Success(map[string]interface{}{
		"msg": "已移除群组成员",
	})
}

// UpdateMemberRole 更新成员角色
// @Title 更新成员角色
// @Description 设置成员角色（群主/管理员/普通成员）
// @Param body body object true "请求参数 {group_id: int64, user_id: int64, role: string}"
// @Success 200 {object} map[string]interface{} "更新成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 403 {object} map[string]interface{} "无权限"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/update-role [post]
func (c *GroupController) UpdateMemberRole() {
	var req struct {
		GroupID int64  `json:"group_id" valid:"Required"`
		UserID  int64  `json:"user_id" valid:"Required"`
		Role    string `json:"role" valid:"Required"`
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

	// 仅群主可以设置角色
	if !social.IsGroupOwner(req.GroupID, userID) {
		c.Error(conf.FORBIDDEN, "仅群主可以设置成员角色")
		return
	}

	// 只能设为管理员或普通成员：设出第二个群主，群主密钥包裹「只能群主自己写」的检查就不可靠了
	role := social.MemberRole(req.Role)
	if role != social.RoleAdmin && role != social.RoleMember {
		c.Error(conf.PARAMS_ERROR, "无效的成员角色")
		return
	}

	// 目标是群主时拒绝，包括群主改自己：降级后群里没有群主，
	// 群主密钥包裹「只能群主自己写」的检查也就失效了
	if social.IsGroupOwner(req.GroupID, req.UserID) {
		c.Error(conf.FORBIDDEN, "不能修改群主的角色")
		return
	}

	// 更新成员角色
	err := social.UpdateMemberRole(req.GroupID, req.UserID, role)
	if err != nil {
		logs.Error("[GroupController] 更新成员角色失败: %v", err)
		c.Error(conf.SERVER_ERROR, "更新成员角色失败")
		return
	}

	c.Success(map[string]interface{}{
		"msg": "已更新成员角色",
	})
}

// MuteMember 禁言成员
// @Title 禁言成员
// @Description 禁言群组成员指定时长（管理员权限）
// @Param body body object true "请求参数 {group_id: int64, user_id: int64, duration_minutes: int}"
// @Success 200 {object} map[string]interface{} "禁言成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 403 {object} map[string]interface{} "无权限"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/mute-member [post]
func (c *GroupController) MuteMember() {
	var req struct {
		GroupID         int64 `json:"group_id" valid:"Required"`
		UserID          int64 `json:"user_id" valid:"Required"`
		DurationMinutes int   `json:"duration_minutes" valid:"Required"`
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

	// 检查是否是管理员
	if !social.IsGroupAdmin(req.GroupID, userID) {
		c.Error(conf.FORBIDDEN, "仅管理员可以禁言成员")
		return
	}

	// 计算禁言结束时间
	mutedUntil := time.Now().Add(time.Duration(req.DurationMinutes) * time.Minute)

	// 禁言成员
	err := social.MuteGroupMember(req.GroupID, req.UserID, mutedUntil)
	if err != nil {
		logs.Error("[GroupController] 禁言成员失败: %v", err)
		c.Error(conf.SERVER_ERROR, "禁言成员失败")
		return
	}

	c.Success(map[string]interface{}{
		"msg":         "已禁言成员",
		"muted_until": mutedUntil,
	})
}

// UnmuteMember 取消禁言
// @Title 取消禁言
// @Description 取消成员禁言状态
// @Param body body object true "请求参数 {group_id: int64, user_id: int64}"
// @Success 200 {object} map[string]interface{} "取消禁言成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 403 {object} map[string]interface{} "无权限"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/unmute-member [post]
func (c *GroupController) UnmuteMember() {
	var req struct {
		GroupID int64 `json:"group_id" valid:"Required"`
		UserID  int64 `json:"user_id" valid:"Required"`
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

	// 检查是否是管理员
	if !social.IsGroupAdmin(req.GroupID, userID) {
		c.Error(conf.FORBIDDEN, "仅管理员可以取消禁言")
		return
	}

	// 取消禁言
	err := social.UnmuteGroupMember(req.GroupID, req.UserID)
	if err != nil {
		logs.Error("[GroupController] 取消禁言失败: %v", err)
		c.Error(conf.SERVER_ERROR, "取消禁言失败")
		return
	}

	c.Success(map[string]interface{}{
		"msg": "已取消禁言",
	})
}

// SendGroupMessage 发送群组消息
// @Title 发送群组消息
// @Description 向群组发送加密消息
// @Param body body object true "请求参数 {group_id: int64, message_type: int, encrypted_content: string, encrypted_metadata: string}"
// @Success 200 {object} map[string]interface{} "发送成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 403 {object} map[string]interface{} "无权限"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/messages/send [post]
func (c *GroupController) SendGroupMessage() {
	var req struct {
		GroupID           int64  `json:"group_id" valid:"Required"`
		MessageType       int    `json:"message_type" valid:"Required"`
		EncryptedContent  string `json:"encrypted_content"`
		Ciphertext        string `json:"ciphertext"`
		EncryptedMetadata string `json:"encrypted_metadata"`
		ClientMsgID       string `json:"client_msg_id"` // 可选，同私聊的 dto.SendMessageReq
	}

	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}
	if req.ClientMsgID != "" && !clientMsgIDPattern.MatchString(req.ClientMsgID) {
		c.Error(conf.PARAMS_ERROR, "client_msg_id 格式错误")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 系统通知只能由服务端生成：客户端会把 type 6 渲染成系统提示，成员自己发就能伪造「XX 被移出了群组」
	if req.MessageType == social.MessageTypeSystem {
		c.Error(conf.PARAMS_ERROR, "不支持的消息类型")
		return
	}

	// 检查是否是群组成员
	if !social.IsGroupMember(req.GroupID, userID) {
		c.Error(conf.FORBIDDEN, "您不是群组成员")
		return
	}

	// 检查是否被禁言
	if social.IsMuted(req.GroupID, userID) {
		c.Error(conf.FORBIDDEN, "您已被禁言，无法发送消息")
		return
	}

	// 兼容两种字段名: encrypted_content 和 ciphertext
	contentStr := req.EncryptedContent
	if contentStr == "" {
		contentStr = req.Ciphertext
	}
	if contentStr == "" {
		c.Error(conf.PARAMS_ERROR, "消息内容不能为空")
		return
	}

	// 解码 Base64 内容
	ciphertext, err := base64.StdEncoding.DecodeString(contentStr)
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "加密内容格式错误")
		return
	}

	var metadata []byte
	if req.EncryptedMetadata != "" {
		metadata, err = base64.StdEncoding.DecodeString(req.EncryptedMetadata)
		if err != nil {
			c.Error(conf.PARAMS_ERROR, "加密元数据格式错误")
			return
		}
	}

	// 生成消息 key
	messageKey := fmt.Sprintf("group-%d-%d-%d", req.GroupID, userID, time.Now().UnixNano())

	// 重发同一条：返回已经入库的那条，不再广播，规则同私聊 SendMessage
	replyExisting := func() bool {
		if req.ClientMsgID == "" {
			return false
		}
		sent, err := social.GetGroupMessageByKey(messageKey)
		if err != nil || sent == nil {
			return false
		}
		// 已撤回的谁也看不到，不能说发送成功；客户端换新的 client_msg_id 再发
		if sent.IsRecalled {
			c.Error(conf.GROUP_MESSAGE_RECALLED)
			return true
		}
		c.Success(map[string]interface{}{
			"message_id":  sent.ID,
			"message_key": sent.MessageKey,
			"sent_at":     sent.SentAt,
		})
		return true
	}
	if req.ClientMsgID != "" {
		messageKey = fmt.Sprintf("group-%d-%d-c-%s", req.GroupID, userID, req.ClientMsgID)
	}
	if replyExisting() {
		return
	}

	// 创建群组消息
	message, err := social.CreateGroupMessage(req.GroupID, userID, req.MessageType, ciphertext, messageKey, metadata)
	if err != nil {
		// 两次请求同时到，后一次撞唯一键
		if replyExisting() {
			return
		}
		logs.Error("[GroupController] 发送群组消息失败: %v", err)
		c.Error(conf.SERVER_ERROR, "发送消息失败")
		return
	}

	deviceID := c.requestDeviceID()

	// 发送者的其他设备只收 self_sync，不收 group_message，避免响提示音
	utils.SafeGo("GroupController.sendGroupMessage.selfSync", func() {
		notifySelfSync(userID, deviceID, map[string]interface{}{
			"kind":       "group",
			"group_id":   req.GroupID,
			"message_id": message.ID,
		})
	})

	// 通过 WebSocket 广播给所有群成员（排除发送者自己）
	utils.SafeGo("GroupController.sendGroupMessage.broadcast", func() {
		members, err := social.GetGroupMembers(req.GroupID)
		if err != nil {
			logs.Error("[GroupController] 获取群成员失败，无法广播: %v", err)
			return
		}

		// 从成员列表中取发送者的 DisplayName（群昵称 > 全局昵称 > username）
		fromUsername := ""
		fromDisplayName := ""
		for _, m := range members {
			if m.UserID == userID {
				fromUsername = m.Username
				fromDisplayName = m.DisplayName
				break
			}
		}
		if fromUsername == "" {
			fromUsername, _ = social.GetUsernameByID(userID)
			fromDisplayName = fromUsername
		}

		hub := websocket.GetHub()
		pushManager := push.GetManager()
		pushEnabled := pushManager != nil && pushManager.IsEnabled()
		offline := map[int64]*websocket.WebSocketMessage{}
		for _, member := range members {
			if member.UserID == userID {
				continue // 发送者的其他设备走上面的 self_sync
			}

			wsMsg := &websocket.WebSocketMessage{
				Type:            websocket.MessageTypeGroupMessage,
				ToUserID:        member.UserID,
				FromUserID:      userID,
				Ciphertext:      contentStr,
				MessageKey:      messageKey,
				Timestamp:       message.SentAt.Unix(),
				ChatMessageType: req.MessageType,
				Metadata: map[string]interface{}{
					"group_id":           req.GroupID,
					"message_id":         message.ID,
					"from_username":      fromUsername,
					"from_display_name":  fromDisplayName,
				},
			}

			if hub != nil {
				wsDelivered := hub.SendToUser(wsMsg)
				if wsDelivered {
					logs.Info("[GroupMessage] WebSocket 推送成功: group=%d, to=%d", req.GroupID, member.UserID)
				} else {
					logs.Info("[GroupMessage] 接收方 WebSocket 不在线: group=%d, to=%d", req.GroupID, member.UserID)
				}
				if hub.LegacyOffline(member.UserID) {
					offline[member.UserID] = wsMsg
				}
			}
		}
		// 入队放在推送之前：推送是网络调用，会拖很久
		if hub != nil {
			hub.QueueOfflineBatch(offline)
		}

		// 永远发 Push（Telegram 模式：由客户端决定是否展示通知）
		if !pushEnabled {
			return
		}
		for _, member := range members {
			if member.UserID == userID {
				continue
			}
			if err := pushManager.SendGroupMessageNotification(member.UserID, userID, req.GroupID, fromDisplayName); err != nil {
				logs.Error("[GroupController] 群消息推送失败: group=%d to=%d err=%v", req.GroupID, member.UserID, err)
			}
		}
	})

	c.Success(map[string]interface{}{
		"message_id":  message.ID,
		"message_key": message.MessageKey,
		"sent_at":     message.SentAt,
	})
}

// GetGroupMessages 获取群组消息
// @Title 获取群组消息
// @Description 获取群组消息列表
// @Param group_id query int64 true "群组ID"
// @Param limit query int false "每页数量(默认20)"
// @Param offset query int false "偏移量(默认0)"
// @Param after_message_id query int64 false "增量同步：在此消息之后"
// @Success 200 {object} map[string]interface{} "消息列表"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 403 {object} map[string]interface{} "无权限"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/messages/list [get]
func (c *GroupController) GetGroupMessages() {
	groupID, err := c.GetInt64("group_id")
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 检查是否是群组成员
	if !social.IsGroupMember(groupID, userID) {
		c.Error(conf.FORBIDDEN, "您不是群组成员")
		return
	}

	limit, _ := c.GetInt("limit", 20)
	if limit < 1 {
		limit = 20
	} else if limit > 200 {
		limit = 200
	}
	offset, _ := c.GetInt("offset", 0)
	if offset < 0 {
		offset = 0
	}
	afterMessageID, incremental := c.afterIDParam("after_message_id")
	if !incremental {
		afterMessageID = -1
	}

	queriedAt := syncevent.Now()
	// 获取群组消息（多取一条用于判断是否还有更多，客户端据此循环续拉）
	messages, err := social.GetGroupMessages(groupID, limit+1, offset, afterMessageID)
	if err != nil {
		logs.Error("[GroupController] 获取群组消息失败: %v", err)
		c.Error(conf.SERVER_ERROR, "获取群组消息失败")
		return
	}

	hasMore := len(messages) > limit
	if hasMore {
		messages = messages[:limit]
	}

	cursorRows := make([]syncevent.Row, 0, len(messages))
	for _, m := range messages {
		cursorRows = append(cursorRows, syncevent.Row{ID: m.ID, CreatedAt: m.SentAt})
	}
	resp := map[string]interface{}{
		"messages": messages,
		"total":    len(messages),
		"has_more": hasMore,
	}
	if next := syncevent.NextAfterID(cursorRows, queriedAt, syncevent.SafeDelaySeconds); next != nil {
		resp["next_after_id"] = *next
	}
	c.Success(resp)
}

// RecallGroupMessage 撤回群组消息
// @Title 撤回群组消息
// @Description 撤回自己发送的群组消息
// @Param body body object true "请求参数 {message_id: int64}"
// @Success 200 {object} map[string]interface{} "撤回成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/messages/recall [post]
func (c *GroupController) RecallGroupMessage() {
	var req struct {
		MessageID int64 `json:"message_id" valid:"Required"`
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

	// 撤回消息
	groupID, err := social.RecallGroupMessage(req.MessageID, userID)
	if err != nil {
		logs.Error("[GroupController] 撤回群组消息失败: %v", err)
		c.Error(conf.SERVER_ERROR, "撤回消息失败")
		return
	}
	if groupID > 0 {
		deviceID := c.requestDeviceID()
		utils.SafeGo("GroupController.recallGroupMessage.notify", func() {
			members, err := social.GetGroupMembers(groupID)
			if err != nil {
				logs.Error("[GroupController] 获取群成员失败，无法通知撤回: %v", err)
				return
			}
			userIDs := make([]int64, 0, len(members))
			for _, m := range members {
				userIDs = append(userIDs, m.UserID)
			}
			notifySyncEvents(userID, deviceID, userIDs...)
		})
	}

	c.Success(map[string]interface{}{
		"msg": "消息已撤回",
	})
}

// MarkGroupMessageAsRead 标记群组消息为已读
// @Title 标记群组消息为已读
// @Description 标记群组消息为已读状态
// @Param body body object true "请求参数 {group_id: int64, message_id: int64}"
// @Success 200 {object} map[string]interface{} "标记成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 500 {object} map[string]interface{} "服务器错误"
// @router /api/v1/groups/messages/mark-read [post]
func (c *GroupController) MarkGroupMessageAsRead() {
	var req struct {
		GroupID   int64 `json:"group_id" valid:"Required"`
		MessageID int64 `json:"message_id" valid:"Required"`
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

	// 检查是否是群成员
	if !social.IsGroupMember(req.GroupID, userID) {
		c.Error(conf.FORBIDDEN, "您不是群组成员")
		return
	}

	// 标记已读
	marked, err := social.MarkGroupMessageAsRead(req.GroupID, req.MessageID, userID)
	if err != nil {
		logs.Error("[GroupController] 标记消息已读失败: %v", err)
		c.Error(conf.SERVER_ERROR, "标记已读失败")
		return
	}
	if marked {
		notifySyncEvents(userID, c.requestDeviceID(), userID)
	}

	c.Success(map[string]interface{}{
		"msg": "已标记为已读",
	})
}

// MarkAllGroupMessagesRead 标记群组所有消息为已读
// @Title 标记群组所有消息已读
// @Description 将指定群组中所有未读消息批量标记为已读
// @Param body body object true "请求参数 {group_id: int64}"
// @Success 200 {object} map[string]interface{} "标记成功"
// @router /api/v1/groups/messages/mark-all-read [post]
func (c *GroupController) MarkAllGroupMessagesRead() {
	var req struct {
		GroupID int64 `json:"group_id" valid:"Required"`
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

	// 检查是否是群成员
	if !social.IsGroupMember(req.GroupID, userID) {
		c.Error(conf.FORBIDDEN, "您不是群组成员")
		return
	}

	// 批量标记已读
	count, err := social.MarkAllGroupMessagesAsRead(req.GroupID, userID)
	if err != nil {
		logs.Error("[GroupController] 批量标记群消息已读失败: %v", err)
		c.Error(conf.SERVER_ERROR, "标记已读失败")
		return
	}
	if count > 0 {
		notifySyncEvents(userID, c.requestDeviceID(), userID)
	}

	c.Success(map[string]interface{}{
		"updated_count": count,
	})
}

// DistributeGroupKey 分发群组加密密钥
// 群成员通过 ECDH 加密群密钥后上传，供目标成员拉取。逐条检查，不通过的只跳过那一条；全部被拒才报错
// @router /api/v1/groups/distribute-key [post]
func (c *GroupController) DistributeGroupKey() {
	var req dto.DistributeGroupKeyReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	if !social.IsGroupMember(req.GroupID, userID) {
		c.Error(conf.FORBIDDEN, "您不是群组成员")
		return
	}

	if len(req.Keys) == 0 {
		c.Error(conf.PARAMS_ERROR, "密钥列表不能为空")
		return
	}

	if req.KeyVersion != social.GroupKeyVersion {
		c.Error(conf.PARAMS_ERROR, "不支持的群密钥版本")
		return
	}

	deviceID := c.requestDeviceID()
	resp := dto.DistributeGroupKeyResp{Saved: []int64{}, Rejected: []dto.GroupKeyRejection{}}
	saveFailed := false
	for _, k := range req.Keys {
		if k.UserID == 0 || k.EncryptedKey == "" {
			resp.Rejected = append(resp.Rejected, dto.GroupKeyRejection{UserID: k.UserID, Reason: "invalid"})
			continue
		}
		err := social.SaveGroupEncryptedKey(req.GroupID, k.UserID, userID, k.EncryptedKey, req.KeyVersion)
		if err != nil {
			reason := err.Error()
			if !errors.Is(err, social.ErrGroupKeyNotMember) && !errors.Is(err, social.ErrGroupKeyOwnerOnly) &&
				!errors.Is(err, social.ErrGroupKeyNoOverwrite) {
				reason, saveFailed = "save_failed", true // 数据库错误的内容不返回给客户端
			}
			resp.Rejected = append(resp.Rejected, dto.GroupKeyRejection{UserID: k.UserID, Reason: reason})
			continue
		}
		resp.Saved = append(resp.Saved, k.UserID)

		// 通过 WebSocket 通知对方密钥已就绪
		hub := websocket.GetHub()
		if hub != nil {
			wsMsg := &websocket.WebSocketMessage{
				Type:       websocket.MessageTypeGroupKeyDistributed,
				ToUserID:   k.UserID,
				FromUserID: userID,
				Timestamp:  time.Now().Unix(),
				Metadata: map[string]interface{}{
					"group_id":    req.GroupID,
					"key_version": req.KeyVersion,
				},
			}
			hub.SendToUser(wsMsg)
		}
	}

	if len(resp.Saved) == 0 {
		if saveFailed {
			c.Error(conf.SERVER_ERROR, "保存群密钥失败")
			return
		}
		c.Error(conf.GROUP_KEY_FORBIDDEN)
		return
	}
	// 自己的其他设备：有自己的包裹就来取，停在群聊页的刷新「等待群密钥」提示
	notifySelfSync(userID, deviceID, map[string]interface{}{"kind": "group_key", "group_id": req.GroupID})
	resp.DistributedCount = len(resp.Saved)
	c.Success(resp)
}

// FetchGroupKey 获取自己的加密群密钥
// @router /api/v1/groups/fetch-key [get]
func (c *GroupController) FetchGroupKey() {
	groupID, err := c.GetInt64("group_id")
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	if !social.IsGroupMember(groupID, userID) {
		c.Error(conf.FORBIDDEN, "您不是群组成员")
		return
	}

	record, err := social.GetGroupEncryptedKey(groupID, userID)
	if err != nil {
		logs.Error("[GroupKey] 获取群密钥失败: %v", err)
		c.Error(conf.SERVER_ERROR, "获取群密钥失败")
		return
	}
	if record == nil {
		c.Success(map[string]interface{}{
			"has_key": false,
		})
		return
	}

	c.Success(map[string]interface{}{
		"has_key":             true,
		"encrypted_key":       record.EncryptedKey,
		"distributor_user_id": record.DistributorUserID,
		"key_version":         record.KeyVersion,
	})
}

// RerequestGroupKey 重新申请群密钥：删掉自己在这个群的包裹，重新出现在「待确认成员」里，等有权限的人确认后再分发
// @Title 重新申请群密钥
// @Description 群密钥解不开时调用，没有包裹也返回成功
// @Param body body dto.RerequestGroupKeyReq true "请求参数"
// @Success 200 {object} map[string]interface{} "已重新申请"
// @Failure 403 {object} map[string]interface{} "不是群成员"
// @Failure 2105 {object} map[string]interface{} "操作过于频繁"
// @Failure 2506 {object} map[string]interface{} "群主不能重新申请"
// @router /api/v1/groups/rerequest-key [post]
func (c *GroupController) RerequestGroupKey() {
	var req dto.RerequestGroupKeyReq
	if err := c.ParseJson(&req); err != nil || req.GroupID <= 0 {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	if !rerequestKeyLimiter.Allow(fmt.Sprintf("rerequestkey:%d", userID)) {
		c.Error(conf.SMS_SEND_TOO_FREQUENT, "操作过于频繁，请稍后再试")
		return
	}

	member, err := social.GetGroupMember(req.GroupID, userID)
	if err != nil || member == nil || member.IsBanned {
		c.Error(conf.FORBIDDEN, "您不是群组成员")
		return
	}
	// 群主只认自包，别人给不了他密钥，删掉就再也拿不回来
	if member.Role == social.RoleOwner {
		c.Error(conf.GROUP_KEY_FORBIDDEN)
		return
	}

	if err := social.DeleteMemberEncryptedKey(req.GroupID, userID); err != nil {
		logs.Error("[GroupKey] 重新申请群密钥失败: group=%d, user=%d, err=%v", req.GroupID, userID, err)
		c.Error(conf.SERVER_ERROR, "重新申请群密钥失败")
		return
	}

	logs.Info("[GroupKey] 重新申请群密钥: group=%d, user=%d", req.GroupID, userID)
	c.Success(map[string]interface{}{
		"msg": "已重新申请",
	})
}

// GetGroupKeyStatus 获取群密钥分发状态
// 返回哪些成员尚未收到密钥（供分发者知道需要分发给谁）
// @router /api/v1/groups/key-status [get]
func (c *GroupController) GetGroupKeyStatus() {
	groupID, err := c.GetInt64("group_id")
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	if !social.IsGroupMember(groupID, userID) {
		c.Error(conf.FORBIDDEN, "您不是群组成员")
		return
	}

	version, err := social.GetGroupKeyVersion(groupID)
	if err != nil {
		c.Error(conf.SERVER_ERROR, "获取密钥版本失败")
		return
	}

	membersWithoutKey, err := social.GetMembersWithoutKey(groupID)
	if err != nil {
		c.Error(conf.SERVER_ERROR, "获取缺少密钥成员失败")
		return
	}

	c.Success(map[string]interface{}{
		"key_version":         version,
		"members_without_key": membersWithoutKey,
	})
}
