package api

import (
	"encoding/base64"
	"std-library-slim/dbase"
	"time"

	"github.com/beego/beego/v2/client/orm"

	"github.com/beego/beego/v2/core/logs"

	"secure-chat/conf"
	"secure-chat/dto"
)

// SessionController Session 会话管理控制器
type SessionController struct {
	BaseController
}

// CreateSession 创建会话（X3DH 密钥协商）
// @Title 创建会话
// @Description 创建加密会话，保存 Double Ratchet 初始状态
// @Param body body dto.CreateSessionReq true "请求参数"
// @Success 200 {object} dto.CreateSessionResp "创建成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/sessions/create [post]
func (c *SessionController) CreateSession() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	var req dto.CreateSessionReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	// 验证 Base64 编码
	sessionDataBytes, err := base64.StdEncoding.DecodeString(req.SessionData)
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "会话数据格式错误")
		return
	}

	// 检查是否已存在会话
	var existingSessionID int64
	checkQuery := `
		SELECT id FROM sessions
		WHERE user_id = ? AND contact_user_id = ? AND contact_device_id = ? AND is_active = true
	`
	err = dbase.Orm().Raw(checkQuery, userID, req.ContactUserID, req.ContactDeviceID).QueryRow(&existingSessionID)

	if err == nil {
		// 会话已存在，返回现有会话
		var conversationID int64
		convQuery := `
			SELECT id FROM conversations
			WHERE (user_1_id = ? AND user_2_id = ?) OR (user_1_id = ? AND user_2_id = ?)
			LIMIT 1
		`
		dbase.Orm().Raw(convQuery, userID, req.ContactUserID).QueryRow(&conversationID)

		c.Success(dto.CreateSessionResp{
			ConversationID: conversationID,
			SessionID:      existingSessionID,
			Message:        "会话已存在",
		})
		return
	}

	// 创建或获取会话
	var conversationID int64
	convQuery := `
		SELECT id FROM conversations
		WHERE (user_1_id = ? AND user_2_id = ?) OR (user_1_id = ? AND user_2_id = ?)
		LIMIT 1
	`
	err = dbase.Orm().Raw(convQuery, userID, req.ContactUserID, req.ContactUserID, userID).QueryRow(&conversationID)

	if err == orm.ErrNoRows {
		// 创建新会话
		insertConvQuery := `
			INSERT INTO conversations (user_1_id, user_2_id, created_at, updated_at)
			VALUES (?, ?, ?, ?)
		`
		now := time.Now()
		result, err := dbase.Orm().Raw(insertConvQuery, userID, req.ContactUserID, now, now).Exec()
		if err != nil {
			logs.Error("[CreateSession]Failed to create conversation: %v", err)
			c.Error(conf.SERVER_ERROR, "创建会话失败")
			return
		}
		conversationID, err = result.LastInsertId()
		if err != nil {
			logs.Error("[CreateSession]Failed to get conversation ID: %v", err)
			c.Error(conf.SERVER_ERROR, "获取会话ID失败")
			return
		}
	} else if err != nil {
		logs.Error("[CreateSession]Failed to query conversation: %v", err)
		c.Error(conf.SERVER_ERROR, "查询会话失败")
		return
	}

	// 设置默认设备 ID
	deviceID := "default-device"

	// 插入 Session
	insertSessionQuery := `
		INSERT INTO sessions (
			user_id, device_id, contact_user_id, contact_device_id,
			session_data, is_active, created_at, updated_at
		)
		VALUES (?, ?, ?, ?, ?, true, ?, ?)
	`

	now := time.Now()
	// session_data 在数据库中是 text 类型，需要存储 Base64 字符串
	sessionDataStr := base64.StdEncoding.EncodeToString(sessionDataBytes)
	result, err := dbase.Orm().Raw(insertSessionQuery, userID, deviceID, req.ContactUserID, req.ContactDeviceID, sessionDataStr, now, now).Exec()

	if err != nil {
		logs.Error("[CreateSession]Failed to insert session: %v", err)
		c.Error(conf.SERVER_ERROR, "保存会话状态失败")
		return
	}

	sessionID, err := result.LastInsertId()
	if err != nil {
		logs.Error("[CreateSession]Failed to get session ID: %v", err)
		c.Error(conf.SERVER_ERROR, "获取会话ID失败")
		return
	}

	c.Success(dto.CreateSessionResp{
		ConversationID: conversationID,
		SessionID:      sessionID,
		Message:        "会话创建成功",
	})
}

// GetSession 获取会话状态
// @Title 获取会话状态
// @Description 获取与指定用户的会话信息
// @Param contact_user_id query int64 true "联系人用户 ID"
// @Param contact_device_id query string false "联系人设备 ID"
// @Success 200 {object} dto.GetSessionResp "会话信息"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/sessions/get [get]
func (c *SessionController) GetSession() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	contactUserID, err := c.GetInt64("contact_user_id")
	if err != nil || contactUserID == 0 {
		c.Error(conf.PARAMS_ERROR, "联系人 ID 无效")
		return
	}

	contactDeviceID := c.GetString("contact_device_id")
	if contactDeviceID == "" {
		contactDeviceID = "default-device"
	}

	// 双向查询会话：先查自己创建的，再查对方创建的
	// 这样确保两个用户能共享同一个 session key
	sessionQuery := `
		SELECT 
			s.id, s.contact_user_id, s.contact_device_id,
			s.session_data, s.is_active, s.created_at, s.updated_at,
			c.id as conversation_id
		FROM sessions s
		LEFT JOIN conversations c ON (
			(c.user_1_id = s.user_id AND c.user_2_id = s.contact_user_id) OR
			(c.user_1_id = s.contact_user_id AND c.user_2_id = s.user_id)
		)
		WHERE s.user_id = ? 
		AND s.contact_user_id = ? 
		AND s.contact_device_id = ?
		AND s.is_active = true
		LIMIT 1
	`

	var session dto.SessionInfo

	err = dbase.Orm().Raw(sessionQuery, userID, contactUserID, contactDeviceID).QueryRow(&session)

	if err == orm.ErrNoRows {
		// 自己没有 session，尝试查找对方创建的 session（双向查询）
		reverseQuery := `
			SELECT 
				s.id, s.contact_user_id, s.contact_device_id,
				s.session_data, s.is_active, s.created_at, s.updated_at,
				c.id as conversation_id
			FROM sessions s
			LEFT JOIN conversations c ON (
				(c.user_1_id = s.user_id AND c.user_2_id = s.contact_user_id) OR
				(c.user_1_id = s.contact_user_id AND c.user_2_id = s.user_id)
			)
			WHERE s.user_id = ? 
			AND s.contact_user_id = ? 
			AND s.is_active = true
			LIMIT 1
		`
		err = dbase.Orm().Raw(reverseQuery, contactUserID, userID).QueryRow(&session)

		if err == orm.ErrNoRows {
			c.Success(dto.GetSessionResp{
				Session: nil,
				Exists:  false,
			})
			return
		} else if err != nil {
			logs.Error("[GetSession]Failed to reverse query session: %v", err)
			c.Error(conf.SERVER_ERROR, "查询会话失败")
			return
		}

		logs.Info("[GetSession] 通过双向查询找到对方创建的 session: user=%d, contact=%d", userID, contactUserID)
	} else if err != nil {
		logs.Error("[GetSession]Failed to query session: %v", err)
		c.Error(conf.SERVER_ERROR, "查询会话失败")
		return
	}

	c.Success(dto.GetSessionResp{
		Session: &session,
		Exists:  true,
	})
}

// UpdateSession 更新会话状态
// @Title 更新会话状态
// @Description 更新 Double Ratchet 会话状态（消息发送/接收后）
// @Param body body dto.UpdateSessionReq true "请求参数"
// @Success 200 {object} dto.UpdateSessionResp "更新成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/sessions/update [put]
func (c *SessionController) UpdateSession() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	var req dto.UpdateSessionReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	// 验证 Base64 编码
	sessionDataBytes, err := base64.StdEncoding.DecodeString(req.SessionData)
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "会话数据格式错误")
		return
	}

	// 更新会话状态
	updateQuery := `
		UPDATE sessions 
		SET session_data = ?, updated_at = ?
		WHERE id = ? AND user_id = ?
	`

	result, err := dbase.Orm().Raw(updateQuery, sessionDataBytes, time.Now(), req.SessionID, userID).Exec()
	if err != nil {
		logs.Error("[UpdateSession]Failed to update session: %v", err)
		c.Error(conf.SERVER_ERROR, "更新会话失败")
		return
	}

	rowsAffected, _ := result.RowsAffected()
	if rowsAffected == 0 {
		c.Error(conf.NOT_FOUND, "会话不存在或无权限")
		return
	}

	c.Success(dto.UpdateSessionResp{
		Success: true,
		Message: "会话状态更新成功",
	})
}

// DeleteSession 删除会话
// @Title 删除会话
// @Description 删除与指定用户的会话（停用）
// @Param body body dto.DeleteSessionReq true "请求参数"
// @Success 200 {object} dto.DeleteSessionResp "删除成功"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/sessions/delete [post]
func (c *SessionController) DeleteSession() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	var req dto.DeleteSessionReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	contactDeviceID := req.ContactDeviceID
	if contactDeviceID == "" {
		contactDeviceID = "default-device"
	}

	// 停用会话（软删除）
	updateQuery := `
		UPDATE sessions 
		SET is_active = false, updated_at = ?
		WHERE user_id = ? AND contact_user_id = ? AND contact_device_id = ?
	`

	result, err := dbase.Orm().Raw(updateQuery, time.Now(), userID, req.ContactUserID, contactDeviceID).Exec()
	if err != nil {
		logs.Error("[DeleteSession]Failed to delete session: %v", err)
		c.Error(conf.SERVER_ERROR, "删除会话失败")
		return
	}

	rowsAffected, _ := result.RowsAffected()
	if rowsAffected == 0 {
		c.Error(conf.NOT_FOUND, "会话不存在")
		return
	}

	c.Success(dto.DeleteSessionResp{
		Success: true,
		Message: "会话已删除",
	})
}
