// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"encoding/base64"
	"errors"
	"regexp"
	"time"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/key"
	"secure-chat/services/websocket"

	"github.com/beego/beego/v2/core/logs"
)

// recordSyncMaxBlob blob 字段（Base64 文本）的最大长度
const recordSyncMaxBlob = 1 << 20

var keyFingerprintPattern = regexp.MustCompile(`^[0-9a-f]{16}$`)

// RecordSyncController 公钥记录跨设备同步
// 规格见 docs/multi-device-implementation.md 5.1。只接受正式 token。blob 不得写进日志。
type RecordSyncController struct {
	BaseController
}

// GetRecordSync 获取公钥记录
// @Title 获取公钥记录
// @Description 没有记录时 version 为 0，其余为空串
// @Success 200 {object} dto.RecordSyncResp "成功响应"
// @Failure 2204 {object} map[string]interface{} "设备待授权"
// @router /api/v1/keys/record-sync [get]
func (c *RecordSyncController) GetRecordSync() {
	claims := requireAuthorizedDevice(&c.BaseController)
	if claims == nil {
		return
	}
	record, err := key.GetRecordSync(claims.UserID)
	if err != nil {
		logs.Error("[GetRecordSync] 查询失败: user=%d, err=%v", claims.UserID, err)
		c.Error(conf.SERVER_ERROR, "查询验证数据失败")
		return
	}
	c.Success(dto.RecordSyncResp{Version: record.Version, IdentityFP: record.IdentityFP, Blob: record.Blob})
}

// PutRecordSync 上传公钥记录
// @Title 上传公钥记录
// @Description 服务器当前版本等于 base_version 才写入，否则返回 2306，data.version 是服务器当前版本
// @Param body body dto.PutRecordSyncReq true "请求参数"
// @Success 200 {object} dto.RecordSyncVersionResp "成功响应"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 2201 {object} map[string]interface{} "token 已失效"
// @Failure 2204 {object} map[string]interface{} "设备待授权"
// @Failure 2304 {object} map[string]interface{} "identity_fp 不是服务器当前的指纹"
// @Failure 2306 {object} dto.RecordSyncVersionResp "版本冲突"
// @router /api/v1/keys/record-sync [put]
func (c *RecordSyncController) PutRecordSync() {
	claims := requireAuthorizedDevice(&c.BaseController)
	if claims == nil {
		return
	}
	var req dto.PutRecordSyncReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}
	if req.BaseVersion < 0 || req.Version <= req.BaseVersion {
		c.Error(conf.PARAMS_ERROR, "version 必须大于 base_version")
		return
	}
	if !keyFingerprintPattern.MatchString(req.IdentityFP) {
		c.Error(conf.PARAMS_ERROR, "identity_fp 格式错误")
		return
	}
	if len(req.Blob) > recordSyncMaxBlob {
		c.Error(conf.PARAMS_ERROR, "blob 超过大小上限")
		return
	}
	if raw, err := base64.StdEncoding.DecodeString(req.Blob); err != nil || len(raw) == 0 {
		c.Error(conf.PARAMS_ERROR, "blob 格式错误")
		return
	}

	err := key.PutRecordSync(key.PutRecordSyncParams{
		UserID:        claims.UserID,
		TokenVersion:  claims.TokenVersion,
		InstallID:     claims.DeviceID,
		DeviceVersion: claims.DeviceVersion,
		BaseVersion:   req.BaseVersion,
		Version:       req.Version,
		IdentityFP:    req.IdentityFP,
		Blob:          req.Blob,
	})
	var conflict *key.RecordSyncConflictError
	switch {
	case err == nil:
	case errors.As(err, &conflict):
		c.Result = dto.RecordSyncVersionResp{Version: conflict.CurrentVersion}
		c.Error(conf.RECORD_SYNC_CONFLICT)
		return
	case errors.Is(err, key.ErrRecordSyncFingerprint):
		c.Error(conf.IDENTITY_KEY_CONFLICT)
		return
	case errors.Is(err, key.ErrTokenVersionStale):
		c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		return
	default:
		logs.Error("[PutRecordSync] 保存失败: user=%d, err=%v", claims.UserID, err)
		c.Error(conf.SERVER_ERROR, "保存验证数据失败")
		return
	}

	notifyRecordSync(claims.UserID, claims.DeviceID)
	c.Success(dto.RecordSyncVersionResp{Version: req.Version})
}

// notifyRecordSync 通知同账号的其他设备来拉取。数据已落库，通知失败只记日志：
// 其他设备启动和重连时也会拉。
func notifyRecordSync(userID int64, deviceID string) {
	hub := websocket.GetHub()
	if hub == nil {
		logs.Warn("[PutRecordSync] WebSocket Hub 未初始化，跳过通知: user=%d", userID)
		return
	}
	_, err := hub.SendToUserExcept(userID, deviceID, &websocket.WebSocketMessage{
		Type:      websocket.MessageTypeSelfSync,
		Timestamp: time.Now().Unix(),
		Metadata:  map[string]interface{}{"kind": "identity_record"},
	})
	if err != nil {
		logs.Warn("[PutRecordSync] 通知其他设备失败: user=%d, err=%v", userID, err)
	}
}
