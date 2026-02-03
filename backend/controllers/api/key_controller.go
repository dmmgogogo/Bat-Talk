package api

import (
	"database/sql"
	"encoding/base64"
	"log"
	"time"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/key"
	"secure-chat/services"
)

// KeyController 密钥管理控制器
type KeyController struct {
	BaseController
}

// UploadIdentityKey 上传身份密钥
// @Title 上传身份密钥
// @Description 上传设备的身份密钥（Identity Key）
// @Param body body dto.UploadIdentityKeyReq true "请求参数"
// @Success 200 {object} dto.UploadIdentityKeyResp "成功响应"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/keys/identity [post]
func (c *KeyController) UploadIdentityKey() {
	var req dto.UploadIdentityKeyReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 验证 Base64 编码
	identityKeyBytes, err := base64.StdEncoding.DecodeString(req.IdentityKey)
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "身份密钥格式错误")
		return
	}

	// 检查是否已存在该设备的身份密钥
	var existingID int64
	checkQuery := `SELECT id FROM identity_keys WHERE user_id = $1 AND device_id = $2`
	err = services.DB.QueryRow(checkQuery, userID, req.DeviceID).Scan(&existingID)

	if err == sql.ErrNoRows {
		// 插入新的身份密钥
		insertQuery := `
			INSERT INTO identity_keys (user_id, device_id, registration_id, identity_key, is_active, created_at, updated_at)
			VALUES ($1, $2, $3, $4, true, $5, $6)
		`
		now := time.Now()
		_, err = services.DB.Exec(insertQuery, userID, req.DeviceID, req.RegistrationID, identityKeyBytes, now, now)
		if err != nil {
			log.Printf("[UploadIdentityKey]Failed to insert identity key: %v", err)
			c.Error(conf.SERVER_ERROR, "保存身份密钥失败")
			return
		}
	} else if err != nil {
		log.Printf("[UploadIdentityKey]Query error: %v", err)
		c.Error(conf.SERVER_ERROR, "查询失败")
		return
	} else {
		// 更新现有身份密钥
		updateQuery := `
			UPDATE identity_keys 
			SET registration_id = $1, identity_key = $2, updated_at = $3
			WHERE id = $4
		`
		_, err = services.DB.Exec(updateQuery, req.RegistrationID, identityKeyBytes, time.Now(), existingID)
		if err != nil {
			log.Printf("[UploadIdentityKey]Failed to update identity key: %v", err)
			c.Error(conf.SERVER_ERROR, "更新身份密钥失败")
			return
		}
	}

	c.Success(dto.UploadIdentityKeyResp{
		Success: true,
		Message: "身份密钥上传成功",
	})
}

// UploadPreKeys 批量上传 PreKeys
// @Title 批量上传 PreKeys
// @Description 批量上传一次性预共享密钥（建议一次上传 100 个）
// @Param body body dto.UploadPreKeysReq true "请求参数"
// @Success 200 {object} dto.UploadPreKeysResp "成功响应"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/keys/prekeys [post]
func (c *KeyController) UploadPreKeys() {
	var req dto.UploadPreKeysReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	if len(req.PreKeys) == 0 {
		c.Error(conf.PARAMS_ERROR, "PreKeys 不能为空")
		return
	}

	// 开始事务
	tx, err := services.DB.Begin()
	if err != nil {
		log.Printf("[UploadPreKeys]Failed to begin transaction: %v", err)
		c.Error(conf.SERVER_ERROR, "事务启动失败")
		return
	}
	defer tx.Rollback()

	uploadedCount := 0
	now := time.Now()

	for _, preKey := range req.PreKeys {
		// 验证 Base64 编码
		preKeyBytes, err := base64.StdEncoding.DecodeString(preKey.PublicKey)
		if err != nil {
			log.Printf("[UploadPreKeys]Invalid base64 for PreKey %d: %v", preKey.PreKeyID, err)
			continue
		}

		// 检查 PreKey ID 是否已存在
		var existingID int64
		checkQuery := `SELECT id FROM prekeys WHERE user_id = $1 AND device_id = $2 AND prekey_id = $3`
		err = tx.QueryRow(checkQuery, userID, req.DeviceID, preKey.PreKeyID).Scan(&existingID)

		if err == sql.ErrNoRows {
			// 插入新 PreKey
			insertQuery := `
				INSERT INTO prekeys (user_id, device_id, prekey_id, prekey_data, is_used, created_at)
				VALUES ($1, $2, $3, $4, false, $5)
			`
			_, err = tx.Exec(insertQuery, userID, req.DeviceID, preKey.PreKeyID, preKeyBytes, now)
			if err != nil {
				log.Printf("[UploadPreKeys]Failed to insert PreKey %d: %v", preKey.PreKeyID, err)
				continue
			}
			uploadedCount++
		} else if err != nil {
			log.Printf("[UploadPreKeys]Query error for PreKey %d: %v", preKey.PreKeyID, err)
			continue
		}
		// 如果已存在，跳过
	}

	// 提交事务
	if err := tx.Commit(); err != nil {
		log.Printf("[UploadPreKeys]Failed to commit transaction: %v", err)
		c.Error(conf.SERVER_ERROR, "提交失败")
		return
	}

	// 查询剩余 PreKey 数量
	var remainingCount int
	countQuery := `SELECT COUNT(*) FROM prekeys WHERE user_id = $1 AND device_id = $2 AND is_used = false`
	services.DB.QueryRow(countQuery, userID, req.DeviceID).Scan(&remainingCount)

	c.Success(dto.UploadPreKeysResp{
		Success:        true,
		UploadedCount:  uploadedCount,
		RemainingCount: remainingCount,
	})
}

// UploadSignedPreKey 上传签名 PreKey
// @Title 上传签名 PreKey
// @Description 上传签名的预共享密钥（中期轮换，建议每 30 天轮换）
// @Param body body dto.UploadSignedPreKeyReq true "请求参数"
// @Success 200 {object} dto.UploadSignedPreKeyResp "成功响应"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/keys/signed-prekey [post]
func (c *KeyController) UploadSignedPreKey() {
	var req dto.UploadSignedPreKeyReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}

	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 验证 Base64 编码
	publicKeyBytes, err := base64.StdEncoding.DecodeString(req.SignedPreKey.PublicKey)
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "公钥格式错误")
		return
	}

	signatureBytes, err := base64.StdEncoding.DecodeString(req.SignedPreKey.Signature)
	if err != nil {
		c.Error(conf.PARAMS_ERROR, "签名格式错误")
		return
	}

	// TODO: 验证签名是否有效（使用 Identity Key 验证）
	// 目前先跳过验证，直接保存

	// 将之前的 Signed PreKey 设置为非激活状态
	deactivateQuery := `UPDATE signed_prekeys SET is_active = false WHERE user_id = $1 AND device_id = $2`
	services.DB.Exec(deactivateQuery, userID, req.DeviceID)

	// 插入新的 Signed PreKey
	insertQuery := `
		INSERT INTO signed_prekeys (user_id, device_id, signed_prekey_id, signed_prekey_data, signature, is_active, created_at)
		VALUES ($1, $2, $3, $4, $5, true, $6)
	`
	_, err = services.DB.Exec(insertQuery, userID, req.DeviceID, req.SignedPreKey.SignedPreKeyID,
		publicKeyBytes, signatureBytes, time.Now())

	if err != nil {
		log.Printf("[UploadSignedPreKey]Failed to insert signed prekey: %v", err)
		c.Error(conf.SERVER_ERROR, "保存签名 PreKey 失败")
		return
	}

	c.Success(dto.UploadSignedPreKeyResp{
		Success: true,
		Message: "签名 PreKey 上传成功",
	})
}

// GetPreKeyBundle 获取 PreKey Bundle（用于 X3DH 密钥协商）
// @Title 获取 PreKey Bundle
// @Description 获取目标用户的 PreKey Bundle 用于建立加密会话
// @Param contact_user_id path int64 true "目标用户 ID"
// @Param device_id query string false "目标设备 ID（可选）"
// @Success 200 {object} dto.PreKeyBundleResp "PreKey Bundle"
// @Failure 404 {object} map[string]interface{} "用户不存在或密钥未上传"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/keys/prekey-bundle/:contact_user_id [get]
func (c *KeyController) GetPreKeyBundle() {
	// 验证当前用户已登录
	if c.GetCurrentUserID() == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 获取路径参数
	contactUserID, err := c.GetInt64(":contact_user_id")
	if err != nil || contactUserID == 0 {
		c.Error(conf.PARAMS_ERROR, "用户 ID 无效")
		return
	}

	// 获取可选的设备 ID
	deviceID := c.GetString("device_id")
	if deviceID == "" {
		deviceID = "default-device" // 默认设备
	}

	// 查询 Identity Key
	var identityKey key.IdentityKey
	identityQuery := `
		SELECT user_id, device_id, registration_id, identity_key
		FROM identity_keys
		WHERE user_id = $1 AND device_id = $2 AND is_active = true
	`
	var identityKeyBytes []byte
	err = services.DB.QueryRow(identityQuery, contactUserID, deviceID).Scan(
		&identityKey.UserID, &identityKey.DeviceID, &identityKey.RegistrationID, &identityKeyBytes)

	if err != nil {
		if err == sql.ErrNoRows {
			c.Error(conf.IDENTITY_KEY_NOT_FOUND, "用户身份密钥不存在")
		} else {
			log.Printf("[GetPreKeyBundle]Failed to query identity key: %v", err)
			c.Error(conf.SERVER_ERROR, "查询失败")
		}
		return
	}

	// 查询 Signed PreKey
	var signedPreKey key.SignedPreKey
	signedPreKeyQuery := `
		SELECT signed_prekey_id, signed_prekey_data, signature
		FROM signed_prekeys
		WHERE user_id = $1 AND device_id = $2 AND is_active = true
		ORDER BY created_at DESC
		LIMIT 1
	`
	var signedPreKeyBytes, signatureBytes []byte
	err = services.DB.QueryRow(signedPreKeyQuery, contactUserID, deviceID).Scan(
		&signedPreKey.SignedPreKeyID, &signedPreKeyBytes, &signatureBytes)

	if err != nil {
		if err == sql.ErrNoRows {
			c.Error(conf.SIGNED_PREKEY_INVALID, "用户签名 PreKey 不存在")
		} else {
			log.Printf("[GetPreKeyBundle]Failed to query signed prekey: %v", err)
			c.Error(conf.SERVER_ERROR, "查询失败")
		}
		return
	}

	// 查询一个未使用的 PreKey（可选）
	preKeyQuery := `
		SELECT id, prekey_id, prekey_data
		FROM prekeys
		WHERE user_id = $1 AND device_id = $2 AND is_used = false
		ORDER BY created_at ASC
		LIMIT 1
	`
	var preKeyID int64
	var preKeyDBID int32
	var preKeyBytes []byte
	err = services.DB.QueryRow(preKeyQuery, contactUserID, deviceID).Scan(&preKeyID, &preKeyDBID, &preKeyBytes)

	var preKeyData *struct {
		PreKeyID  int32  `json:"prekey_id"`
		PublicKey string `json:"public_key"`
	}

	if err == nil {
		// 找到可用的 PreKey，标记为已使用
		updateQuery := `UPDATE prekeys SET is_used = true, used_at = $1, used_for_conversation_with = $2 WHERE id = $3`
		services.DB.Exec(updateQuery, time.Now(), c.GetCurrentUserID(), preKeyID)

		preKeyData = &struct {
			PreKeyID  int32  `json:"prekey_id"`
			PublicKey string `json:"public_key"`
		}{
			PreKeyID:  preKeyDBID,
			PublicKey: base64.StdEncoding.EncodeToString(preKeyBytes),
		}
	}
	// 如果没有可用的 PreKey，preKeyData 保持为 nil（Signal Protocol 允许）

	// 构造 PreKey Bundle
	bundle := dto.PreKeyBundleResp{
		UserID:         identityKey.UserID,
		DeviceID:       identityKey.DeviceID,
		RegistrationID: identityKey.RegistrationID,
		IdentityKey:    base64.StdEncoding.EncodeToString(identityKeyBytes),
		PreKey:         preKeyData,
	}

	bundle.SignedPreKey.SignedPreKeyID = signedPreKey.SignedPreKeyID
	bundle.SignedPreKey.PublicKey = base64.StdEncoding.EncodeToString(signedPreKeyBytes)
	bundle.SignedPreKey.Signature = base64.StdEncoding.EncodeToString(signatureBytes)

	c.Success(bundle)
}

// GetKeyStatus 获取密钥状态
// @Title 获取密钥状态
// @Description 查询当前用户设备的密钥状态（剩余 PreKey 数量等）
// @Param device_id query string false "设备 ID（可选）"
// @Success 200 {object} dto.KeyStatusResp "密钥状态"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/keys/status [get]
func (c *KeyController) GetKeyStatus() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	deviceID := c.GetString("device_id")
	if deviceID == "" {
		deviceID = "default-device"
	}

	// 查询是否有 Identity Key
	var hasIdentityKey bool
	identityQuery := `SELECT EXISTS(SELECT 1 FROM identity_keys WHERE user_id = $1 AND device_id = $2 AND is_active = true)`
	services.DB.QueryRow(identityQuery, userID, deviceID).Scan(&hasIdentityKey)

	// 查询是否有 Signed PreKey
	var hasSignedPreKey bool
	var signedPreKeyCreatedAt time.Time
	signedQuery := `SELECT EXISTS(SELECT 1 FROM signed_prekeys WHERE user_id = $1 AND device_id = $2 AND is_active = true), 
	                COALESCE(MAX(created_at), NOW())
	                FROM signed_prekeys WHERE user_id = $1 AND device_id = $2 AND is_active = true`
	services.DB.QueryRow(signedQuery, userID, deviceID).Scan(&hasSignedPreKey, &signedPreKeyCreatedAt)

	// 查询剩余 PreKey 数量
	var remainingPreKeys int
	preKeyQuery := `SELECT COUNT(*) FROM prekeys WHERE user_id = $1 AND device_id = $2 AND is_used = false`
	services.DB.QueryRow(preKeyQuery, userID, deviceID).Scan(&remainingPreKeys)

	// 判断是否需要补充 PreKey（少于 20 个时需要补充）
	needPreKeyRefill := remainingPreKeys < 20

	// 判断 Signed PreKey 是否过期（超过 30 天）
	signedPreKeyExpired := time.Since(signedPreKeyCreatedAt) > 30*24*time.Hour

	c.Success(dto.KeyStatusResp{
		DeviceID:            deviceID,
		HasIdentityKey:      hasIdentityKey,
		HasSignedPreKey:     hasSignedPreKey,
		RemainingPreKeys:    remainingPreKeys,
		NeedPreKeyRefill:    needPreKeyRefill,
		SignedPreKeyExpired: signedPreKeyExpired,
	})
}
