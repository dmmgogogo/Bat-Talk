// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"errors"
	"strconv"
	"time"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/auth"
	"secure-chat/models/key"
	"secure-chat/services/websocket"
	"secure-chat/utils"
)

// KeyController 密钥管理控制器
type KeyController struct {
	BaseController
}

// UploadIdentityKey 上传身份密钥
// @Title 上传身份密钥
// @Description 上传身份公钥。公钥与服务器当前的不同时，需 reset_identity=true、正确的 expected_fingerprint 和登录密码才能重置
// @Param body body dto.UploadIdentityKeyReq true "请求参数"
// @Success 200 {object} dto.UploadIdentityKeyResp "成功响应，重置身份时带新 token"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @Failure 2105 {object} map[string]interface{} "操作过于频繁"
// @Failure 2201 {object} map[string]interface{} "token 已失效"
// @Failure 2204 {object} map[string]interface{} "待授权设备只能带 reset_identity 和 expected_fingerprint 重置身份"
// @Failure 2304 {object} map[string]interface{} "身份公钥与服务器当前的不一致"
// @Failure 2305 {object} map[string]interface{} "客户端版本过低，需升级"
// @Failure 2701 {object} map[string]interface{} "重置身份时账号未设置密码"
// @Failure 2702 {object} map[string]interface{} "重置身份时密码错误"
// @Failure 2704 {object} map[string]interface{} "重置身份时未提供密码"
// @router /api/v1/keys/identity [post]
func (c *KeyController) UploadIdentityKey() {
	// ⚠️ 请求体可能含明文密码，本方法内禁止打印 req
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

	if _, err := key.DecodeIdentityKey(req.IdentityKey); err != nil {
		c.Error(conf.PARAMS_ERROR, "身份密钥格式错误")
		return
	}

	claims := c.currentClaims()
	if claims == nil {
		c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		return
	}
	// 待授权设备只能重置身份。expected_fingerprint 也必须带：不带会走旧版覆盖，
	// 换掉公钥却不让其他设备退出，联系人之外没有人会察觉。
	if claims.IsPending() && (!req.ResetIdentity || req.ExpectedFingerprint == nil) {
		c.Error(conf.DEVICE_NOT_AUTHORIZED)
		return
	}

	verifiedPasswordHash := ""
	if req.ResetIdentity {
		var ok bool
		if verifiedPasswordHash, ok = c.verifyPasswordForReset(userID, req.Password); !ok {
			return
		}
	}

	result, err := key.UploadIdentityKey(key.UploadIdentityKeyParams{
		UserID:               userID,
		TokenVersion:         c.TokenVersion,
		InstallID:            claims.DeviceID,
		DeviceVersion:        claims.DeviceVersion,
		RegistrationID:       req.RegistrationID,
		IdentityKey:          req.IdentityKey,
		ExpectedFingerprint:  req.ExpectedFingerprint,
		ResetIdentity:        req.ResetIdentity,
		VerifiedPasswordHash: verifiedPasswordHash,
		RejectOverwrite:      web.AppConfig.DefaultBool("reject_identity_overwrite", true),
	})
	if err != nil {
		switch {
		case errors.Is(err, key.ErrTokenVersionStale):
			// 与 BaseController.Prepare 校验失败时的响应一致，客户端走原有的重新登录流程
			logs.Warn("[UploadIdentityKey] token 已失效: user=%d", userID)
			c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		case errors.Is(err, key.ErrIdentityKeyConflict):
			logs.Warn("[UploadIdentityKey] 身份公钥冲突: user=%d, reset=%v", userID, req.ResetIdentity)
			c.Error(conf.IDENTITY_KEY_CONFLICT)
		case errors.Is(err, key.ErrClientUpgradeRequired):
			c.Error(conf.CLIENT_UPGRADE_REQUIRED)
		case errors.Is(err, key.ErrPasswordChanged):
			// 校验之后密码被改了：刚才输入的已不是当前密码
			c.Error(conf.PASSWORD_INCORRECT)
		default:
			logs.Error("[UploadIdentityKey] 保存失败: user=%d, err=%v", userID, err)
			c.Error(conf.SERVER_ERROR, "保存身份密钥失败")
		}
		return
	}

	resp := dto.UploadIdentityKeyResp{
		Success:     true,
		Message:     "身份密钥上传成功",
		Fingerprint: result.Fingerprint,
	}
	if len(result.Superseded) > 0 {
		// 断开后它们重连会被拒，核对登录态时得知原因（SESSION_SUPERSEDED）
		if hub := websocket.GetHub(); hub != nil {
			hub.DisconnectUser(userID, claims.DeviceID)
		}
		logs.Info("[UploadIdentityKey] 首次登记公钥，作废其他设备的登录: user=%d, devices=%d", userID, len(result.Superseded))
	}
	if result.Reset {
		// WebSocket 只在握手时校验 token，必须主动断开，原因见 AuthController.SetPassword
		if hub := websocket.GetHub(); hub != nil {
			hub.DisconnectUser(userID, claims.DeviceID)
		} else {
			logs.Warn("[UploadIdentityKey] WebSocket Hub 未初始化，跳过断开旧连接: user=%d", userID)
		}

		// 当前设备的 token 也已作废，必须签发并返回新 token。
		// 新私钥就在这台设备上，原来是待授权的也直接给正式 token，所以不沿用 State
		tokenParams := utils.TokenParams{
			UserID:        userID,
			DeviceID:      claims.DeviceID,
			TokenVersion:  result.TokenVersion,
			DeviceVersion: claims.DeviceVersion,
		}
		resp.Token, err = utils.GenerateToken(tokenParams)
		if err == nil {
			resp.RefreshToken, err = utils.GenerateRefreshToken(tokenParams)
		}
		if err != nil {
			logs.Error("[UploadIdentityKey] 生成 token 失败: user=%d, err=%v", userID, err)
			c.Error(conf.SERVER_ERROR, "身份已重置，请重新登录")
			return
		}
		logs.Info("[UploadIdentityKey] 身份已重置: user=%d, tokenVersion=%d", userID, result.TokenVersion)
	}
	c.Success(resp)
}

// verifyPasswordForReset 重置身份前校验当前登录密码，返回校验时用的 hash。
// 不通过时已写好错误响应，返回 false，调用方直接 return。
// 密码类错误只回错误码不带 msg，由 i18n 出文案。
func (c *KeyController) verifyPasswordForReset(userID int64, password string) (string, bool) {
	user, err := auth.GetUserByID(userID)
	if err != nil {
		logs.Error("[UploadIdentityKey] 获取用户失败: user=%d, err=%v", userID, err)
		c.Error(conf.SERVER_ERROR, "获取用户信息失败")
		return "", false
	}
	if user.PasswordHash == "" {
		c.Error(conf.PASSWORD_NOT_SET)
		return "", false
	}
	if password == "" {
		c.Error(conf.PASSWORD_REQUIRED)
		return "", false
	}
	// 与登录共用同一组限流桶，拿到 token 的人不能借这里绕过登录限流猜密码
	if !allowAuthAttempt(user.PhoneNumber, rateLimitIP(c.Ctx.Request)) {
		c.Error(conf.SMS_SEND_TOO_FREQUENT, "操作过于频繁，请稍后再试")
		return "", false
	}
	if !utils.VerifyPassword(user.PasswordHash, password) {
		logs.Warn("[UploadIdentityKey] 重置身份时密码错误: user=%d", userID)
		c.Error(conf.PASSWORD_INCORRECT)
		return "", false
	}
	return user.PasswordHash, true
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
	tx, err := orm.NewOrm().Begin()
	if err != nil {
		logs.Error("[UploadPreKeys]Failed to begin transaction: %v", err)
		c.Error(conf.SERVER_ERROR, "事务启动失败")
		return
	}
	defer tx.Rollback()

	uploadedCount := 0
	now := time.Now()

	for _, preKey := range req.PreKeys {
		// 直接使用 Base64 字符串，不解码
		// PreKey 数据直接存为 TEXT (Base64)

		// 检查 PreKey ID 是否已存在
		var existingID int64
		checkQuery := `SELECT id FROM prekeys WHERE user_id = ? AND device_id = ? AND prekey_id = ?`
		err = tx.Raw(checkQuery, userID, req.DeviceID, preKey.PreKeyID).QueryRow(&existingID)

		if err == orm.ErrNoRows {
			// 插入新 PreKey (使用 Base64 字符串)
			insertQuery := `
				INSERT INTO prekeys (user_id, device_id, prekey_id, prekey_data, is_used, created_at)
				VALUES (?, ?, ?, ?, false, ?)
			`
			_, err = tx.Raw(insertQuery, userID, req.DeviceID, preKey.PreKeyID, preKey.PublicKey, now).Exec()
			if err != nil {
				logs.Error("[UploadPreKeys]Failed to insert PreKey %d: %v", preKey.PreKeyID, err)
				continue
			}
			uploadedCount++
		} else if err != nil {
			logs.Error("[UploadPreKeys]Query error for PreKey %d: %v", preKey.PreKeyID, err)
			continue
		}
		// 如果已存在，跳过
	}

	// 提交事务
	if err := tx.Commit(); err != nil {
		logs.Error("[UploadPreKeys]Failed to commit transaction: %v", err)
		c.Error(conf.SERVER_ERROR, "提交失败")
		return
	}

	// 查询剩余 PreKey 数量
	var remainingCount int
	countQuery := `SELECT COUNT(*) FROM prekeys WHERE user_id = ? AND device_id = ? AND is_used = false`
	orm.NewOrm().Raw(countQuery, userID, req.DeviceID).QueryRow(&remainingCount)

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
	// 直接使用 Base64 字符串，不解码
	// SignedPreKey 数据直接存为 TEXT (Base64)

	// TODO: 验证签名是否有效（使用 Identity Key 验证）
	// 目前先跳过验证，直接保存

	// 将之前的 Signed PreKey 设置为非激活状态
	deactivateQuery := `UPDATE signed_prekeys SET is_active = false WHERE user_id = ? AND device_id = ?`
	orm.NewOrm().Raw(deactivateQuery, userID, req.DeviceID).Exec()

	// 插入新的 Signed PreKey (使用 Base64 字符串)
	insertQuery := `
		INSERT INTO signed_prekeys (user_id, device_id, signed_prekey_id, signed_prekey_data, signature, is_active, created_at)
		VALUES (?, ?, ?, ?, ?, true, ?)
	`
	_, insertErr := orm.NewOrm().Raw(insertQuery, userID, req.DeviceID, req.SignedPreKey.SignedPreKeyID,
		req.SignedPreKey.PublicKey, req.SignedPreKey.Signature, time.Now()).Exec()

	if insertErr != nil {
		logs.Error("[UploadSignedPreKey]Failed to insert signed prekey: %v", insertErr)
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
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 按调用者 userID 限流（群聊初始化会连续取多人 bundle，阈值放宽）
	if !prekeyBundleLimiter.Allow("prekey:" + strconv.FormatInt(userID, 10)) {
		c.Error(conf.SMS_SEND_TOO_FREQUENT, "操作过于频繁，请稍后再试")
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

	// 查询 Identity Key（优先精确匹配 device_id，找不到则兜底查任意设备）
	var identityKey key.IdentityKey
	identityQuery := `
		SELECT *
		FROM identity_keys
		WHERE user_id = ? AND device_id = ? AND is_active = true
	`
	err = orm.NewOrm().Raw(identityQuery, contactUserID, deviceID).QueryRow(&identityKey)

	if err == orm.ErrNoRows {
		// 兜底：查找该用户任意设备的活跃密钥（兼容 device_id 不一致的情况）
		fallbackQuery := `
			SELECT *
			FROM identity_keys
			WHERE user_id = ? AND is_active = true
			ORDER BY created_at DESC
			LIMIT 1
		`
		err = orm.NewOrm().Raw(fallbackQuery, contactUserID).QueryRow(&identityKey)
		if err == nil {
			deviceID = identityKey.DeviceID // 用实际找到的 device_id 继续后续查询
			logs.Info("[GetPreKeyBundle] 兜底匹配 identity key: user=%d, device=%s", contactUserID, utils.ShortDeviceID(deviceID))
		}
	}

	if err != nil {
		if err == orm.ErrNoRows {
			c.Error(conf.IDENTITY_KEY_NOT_FOUND, "用户身份密钥不存在")
		} else {
			logs.Error("[GetPreKeyBundle]Failed to query identity key: %v", err)
			c.Error(conf.SERVER_ERROR, "查询失败")
		}
		return
	}

	// 查询 Signed PreKey（可选：客户端实际只用身份公钥，没有时照常返回）
	var signedPreKey key.SignedPreKey
	signedPreKeyQuery := `
		SELECT *
		FROM signed_prekeys
		WHERE user_id = ? AND device_id = ? AND is_active = true
		ORDER BY created_at DESC
		LIMIT 1
	`
	err = orm.NewOrm().Raw(signedPreKeyQuery, contactUserID, deviceID).QueryRow(&signedPreKey)

	hasSignedPreKey := err == nil
	if err != nil && err != orm.ErrNoRows {
		logs.Error("[GetPreKeyBundle]Failed to query signed prekey: %v", err)
		c.Error(conf.SERVER_ERROR, "查询失败")
		return
	}

	// 查询一个未使用的 PreKey（可选）
	preKeyQuery := `
		SELECT id, prekey_id, prekey_data
		FROM prekeys
		WHERE user_id = ? AND device_id = ? AND is_used = false
		ORDER BY created_at ASC
		LIMIT 1
	`
	var preKeyDBID int64
	var preKeyID int32
	var preKeyDataStr string
	err = orm.NewOrm().Raw(preKeyQuery, contactUserID, deviceID).QueryRow(&preKeyDBID, &preKeyID, &preKeyDataStr)

	var preKeyData *struct {
		PreKeyID  int32  `json:"prekey_id"`
		PublicKey string `json:"public_key"`
	}

	if err == nil {
		// 找到可用的 PreKey，标记为已使用
		updateQuery := `UPDATE prekeys SET is_used = true, used_at = ?, used_for_conversation_with = ? WHERE id = ?`
		orm.NewOrm().Raw(updateQuery, time.Now(), c.GetCurrentUserID(), preKeyDBID).Exec()

		preKeyData = &struct {
			PreKeyID  int32  `json:"prekey_id"`
			PublicKey string `json:"public_key"`
		}{
			PreKeyID:  preKeyID,
			PublicKey: preKeyDataStr, // 已经是 Base64 格式
		}
	}
	// 如果没有可用的 PreKey，preKeyData 保持为 nil（Signal Protocol 允许）

	// 计算指纹（兼容旧数据：若 DB 尚未填充 fingerprint 则实时计算）
	fingerprint := identityKey.KeyFingerprint
	if fingerprint == "" {
		fingerprint = key.ComputeKeyFingerprint(identityKey.IdentityKey)
	}

	// 构造 PreKey Bundle
	bundle := dto.PreKeyBundleResp{
		UserID:         identityKey.UserID,
		DeviceID:       identityKey.DeviceID,
		RegistrationID: identityKey.RegistrationID,
		IdentityKey:    identityKey.IdentityKey,
		KeyFingerprint: fingerprint,
		PreKey:         preKeyData,
	}

	if hasSignedPreKey {
		bundle.SignedPreKey = &struct {
			SignedPreKeyID int32  `json:"signed_prekey_id"`
			PublicKey      string `json:"public_key"`
			Signature      string `json:"signature"`
		}{
			SignedPreKeyID: signedPreKey.SignedPreKeyID,
			PublicKey:      signedPreKey.SignedPreKeyData,
			Signature:      signedPreKey.Signature,
		}
	}

	c.Success(bundle)
}

// GetIdentityKeyByFingerprint 按指纹查询身份密钥（当前 + 历史）
// @Title 按指纹查询身份密钥
// @Description 根据密钥指纹查找对应的公钥（先查当前，再查历史）
// @Param contact_user_id path int64 true "目标用户 ID"
// @Param fp query string true "密钥指纹（16字符 hex）"
// @Success 200 {object} dto.IdentityKeyByFingerprintResp
// @Failure 404 {object} map[string]interface{} "指纹不存在"
// @router /api/v1/keys/identity-by-fp/:contact_user_id [get]
func (c *KeyController) GetIdentityKeyByFingerprint() {
	if c.GetCurrentUserID() == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	contactUserID, err := c.GetInt64(":contact_user_id")
	if err != nil || contactUserID == 0 {
		c.Error(conf.PARAMS_ERROR, "用户 ID 无效")
		return
	}

	fp := c.GetString("fp")
	if fp == "" || len(fp) != 16 {
		c.Error(conf.PARAMS_ERROR, "指纹格式无效（需 16 字符 hex）")
		return
	}

	identityKey, err := key.GetIdentityKeyByFingerprint(contactUserID, fp)
	if err != nil {
		c.Error(conf.IDENTITY_KEY_NOT_FOUND, "该指纹对应的密钥不存在")
		return
	}

	c.Success(dto.IdentityKeyByFingerprintResp{
		UserID:      contactUserID,
		IdentityKey: identityKey,
		Fingerprint: fp,
	})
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
	identityQuery := `SELECT EXISTS(SELECT 1 FROM identity_keys WHERE user_id = ? AND device_id = ? AND is_active = true)`
	orm.NewOrm().Raw(identityQuery, userID, deviceID).QueryRow(&hasIdentityKey)

	// 查询是否有 Signed PreKey
	var hasSignedPreKey bool
	var signedPreKeyCreatedAt time.Time
	signedQuery := `SELECT EXISTS(SELECT 1 FROM signed_prekeys WHERE user_id = ? AND device_id = ? AND is_active = true), 
	                COALESCE(MAX(created_at), NOW())
	                FROM signed_prekeys WHERE user_id = ? AND device_id = ? AND is_active = true`
	orm.NewOrm().Raw(signedQuery, userID, deviceID).QueryRow(&hasSignedPreKey, &signedPreKeyCreatedAt)

	// 查询剩余 PreKey 数量
	var remainingPreKeys int
	preKeyQuery := `SELECT COUNT(*) FROM prekeys WHERE user_id = ? AND device_id = ? AND is_used = false`
	orm.NewOrm().Raw(preKeyQuery, userID, deviceID).QueryRow(&remainingPreKeys)

	// 判断是否需要补充 PreKey（少于 20 个时需要补充）
	needPreKeyRefill := remainingPreKeys < 20

	// 判断 Signed PreKey 是否过期（超过 30 天）
	signedPreKeyExpired := time.Since(signedPreKeyCreatedAt) > 30*24*time.Hour

	// 当前在用身份公钥的指纹：换机迁移导入前，新机用它核对载荷是不是服务器当前的钥。
	// 查询出错必须报错，不能返回空串，否则客户端会当成「服务器没有钥」
	identityKeyFingerprint, err := key.GetActiveIdentityKeyFingerprint(userID, deviceID)
	if err != nil {
		logs.Error("[GetKeyStatus] 查询身份公钥指纹失败: user=%d, device=%s, err=%v", userID, utils.ShortDeviceID(deviceID), err)
		c.Error(conf.SERVER_ERROR, "查询密钥状态失败")
		return
	}

	c.Success(dto.KeyStatusResp{
		DeviceID:            deviceID,
		HasIdentityKey:      hasIdentityKey,
		HasSignedPreKey:     hasSignedPreKey,
		RemainingPreKeys:    remainingPreKeys,
		NeedPreKeyRefill:    needPreKeyRefill,
		SignedPreKeyExpired: signedPreKeyExpired,

		IdentityKeyFingerprint: identityKeyFingerprint,
	})
}
