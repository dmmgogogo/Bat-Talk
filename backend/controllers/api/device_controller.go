// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"errors"
	"regexp"
	"slices"
	"strings"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/core/validation"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/auth"
	"secure-chat/models/key"
	"secure-chat/services/websocket"
	"secure-chat/utils"
)

// DeviceController 设备管理控制器
type DeviceController struct {
	BaseController
}

// RegisterDevice 注册设备
// @Title 注册设备
// @Description 注册或更新设备信息
// @Param	Authorization	header	string	true	"Bearer {token}"
// @Param	body	body	dto.RegisterDeviceReq	true	"设备信息"
// @Success 200 {object} dto.ApiResponse{data=dto.RegisterDeviceResp}
// @Failure 400 {object} dto.ApiResponse
// @router /register [post]
func (c *DeviceController) RegisterDevice() {
	var req dto.RegisterDeviceReq
	if err := c.ParseAndValidate(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, c.Tr("api.invalid_params"))
		return
	}

	// 验证设备类型
	if !c.isValidDeviceType(req.DeviceType) {
		c.Error(conf.PARAMS_ERROR, c.Tr("api.invalid_device_type"))
		return
	}
	req.PushProvider = strings.ToLower(strings.TrimSpace(req.PushProvider))
	if req.PushProvider != "" &&
		req.PushProvider != "auto" &&
		req.PushProvider != "apns" &&
		req.PushProvider != "fcm" &&
		req.PushProvider != "jpush" {
		c.Error(conf.PARAMS_ERROR, "invalid push provider")
		return
	}

	if !isValidCallPush(req.CallPushReq) {
		c.Error(conf.PARAMS_ERROR, c.Tr("api.invalid_params"))
		return
	}

	// 获取当前登录用户 ID
	userID := c.GetCurrentUserID()

	claims := c.currentClaims()
	if claims == nil {
		c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		return
	}

	// 注册或更新设备
	var device *auth.Device
	var err error
	if c.isLegacyDevice() {
		device, err = auth.RegisterOrUpdateDevice(
			userID,
			req.DeviceID,
			req.DeviceName,
			req.DeviceType,
			req.PushProvider,
			req.PushToken,
		)
	} else {
		// 新版客户端按 token 里的设备号定位，忽略请求体的 device_id
		device, err = auth.RegisterInstallDevice(
			userID,
			installSession(claims),
			req.DeviceName,
			req.DeviceType,
			req.PushProvider,
			req.PushToken,
		)
		if err == nil {
			err = auth.UpdateInstallCallPush(userID, installSession(claims), callPushUpdate(req.CallPushReq))
		}
	}
	if errors.Is(err, auth.ErrTokenVersionChanged) {
		c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		return
	}
	if err != nil {
		logs.Error("[RegisterDevice] 注册设备失败: %v", err)
		c.Error(conf.SERVER_ERROR, c.Tr("api.operation_failed"))
		return
	}

	// 返回响应
	resp := dto.RegisterDeviceResp{
		DeviceID:     device.DeviceID,
		DeviceName:   device.DeviceName,
		DeviceType:   device.DeviceType,
		PushProvider: device.PushProvider,
		IsActive:     device.IsActive,
		CreatedAt:    device.CreatedAt.Unix(),
	}

	logs.Info("[RegisterDevice] 用户 %d 注册 %s 设备成功", userID, device.DeviceType)
	c.Success(resp)
}

// UpdatePushToken 更新推送 token
// @Title 更新推送 token
// @Description 更新设备的推送 token
// @Param	Authorization	header	string	true	"Bearer {token}"
// @Param	body	body	dto.UpdatePushTokenReq	true	"推送 token 信息"
// @Success 200 {object} dto.ApiResponse{data=dto.UpdatePushTokenResp}
// @Failure 400 {object} dto.ApiResponse
// @router /push-token [put]
func (c *DeviceController) UpdatePushToken() {
	var req dto.UpdatePushTokenReq
	if err := c.ParseAndValidate(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, c.Tr("api.invalid_params"))
		return
	}

	req.PushProvider = strings.ToLower(strings.TrimSpace(req.PushProvider))
	if req.PushProvider != "" &&
		req.PushProvider != "auto" &&
		req.PushProvider != "apns" &&
		req.PushProvider != "fcm" &&
		req.PushProvider != "jpush" {
		c.Error(conf.PARAMS_ERROR, "invalid push provider")
		return
	}

	if req.DeviceType != "ios" && req.DeviceType != "android" {
		c.Error(conf.PARAMS_ERROR, c.Tr("api.invalid_device_type"))
		return
	}

	if !isValidCallPush(req.CallPushReq) {
		c.Error(conf.PARAMS_ERROR, c.Tr("api.invalid_params"))
		return
	}

	// 更新推送 token（旧版按 user_id + device_type 定位，新版按 token 里的设备号）
	userID := c.GetCurrentUserID()
	claims := c.currentClaims()
	if claims == nil {
		c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		return
	}
	var err error
	if c.isLegacyDevice() {
		err = auth.UpdateDevicePushToken(userID, req.DeviceType, req.PushProvider, req.PushToken)
	} else {
		err = auth.UpdateInstallPushToken(userID, installSession(claims), req.DeviceType, req.PushProvider, req.PushToken)
		if err == nil {
			err = auth.UpdateInstallCallPush(userID, installSession(claims), callPushUpdate(req.CallPushReq))
		}
	}
	if errors.Is(err, auth.ErrTokenVersionChanged) {
		c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		return
	}
	if err != nil {
		logs.Error("[UpdatePushToken] 更新推送 token 失败: %v", err)
		c.Error(conf.SERVER_ERROR, c.Tr("api.operation_failed"))
		return
	}

	resp := dto.UpdatePushTokenResp{
		Success: true,
		Message: c.Tr("api.update_success"),
	}

	logs.Info("[UpdatePushToken] 用户 %d 设备 %s 更新推送 token 成功", userID, req.DeviceType)
	c.Success(resp)
}

// 测试缝：Hub 的两个按设备方法，单测通过替换注入桩
var (
	onlineDeviceIDs = func(userID int64) ([]string, error) {
		hub := websocket.GetHub()
		if hub == nil {
			return nil, errHubNotReady
		}
		return hub.OnlineDeviceIDs(userID)
	}
	disconnectDevice = func(userID int64, deviceID string) (int, error) {
		hub := websocket.GetHub()
		if hub == nil {
			return 0, errHubNotReady
		}
		return hub.DisconnectDevice(userID, deviceID)
	}
)

var errHubNotReady = errors.New("WebSocket Hub 未初始化")

// GetUserDevices 获取登录设备列表
// @Title 获取登录设备列表
// @Description 当前用户所有在用的设备，不含推送 token。没有推送 token 的旧版设备不返回
// @Param	Authorization	header	string	true	"Bearer {token}"
// @Success 200 {object} dto.ApiResponse{data=[]dto.LoginDeviceItem}
// @Failure 400 {object} dto.ApiResponse
// @router /list [get]
func (c *DeviceController) GetUserDevices() {
	// 获取当前登录用户 ID
	userID := c.GetCurrentUserID()

	// 获取设备列表
	devices, err := auth.GetUserDevices(userID)
	if err != nil {
		logs.Error("[GetUserDevices] 获取设备列表失败: %v", err)
		c.Error(conf.SERVER_ERROR, c.Tr("api.operation_failed"))
		return
	}
	// 查询出错不能当成「没有公钥」，那会把待授权的设备都显示成已授权
	serverFP, err := key.GetActiveIdentityKeyFingerprint(userID, key.DefaultDeviceID)
	if err != nil {
		logs.Error("[GetUserDevices] 查身份公钥指纹失败: user=%d, err=%v", userID, err)
		c.Error(conf.SERVER_ERROR, c.Tr("api.operation_failed"))
		return
	}
	online, err := onlineDeviceIDs(userID)
	if err != nil {
		logs.Warn("[GetUserDevices] 查在线设备失败，全部按离线返回: user=%d, err=%v", userID, err)
		online = nil
	}

	items := make([]dto.LoginDeviceItem, 0, len(devices))
	for _, d := range devices {
		item := dto.LoginDeviceItem{
			DeviceName: auth.NormalizeDeviceName(d.DeviceName),
			DeviceType: d.DeviceType,
			IsLegacy:   d.InstallID == nil,
			Authorized: decideAuthState(serverFP, d.IdentityFP) == dto.AuthStateFull,
			LastSeenAt: d.LastSeenAt,
			CreatedAt:  d.CreatedAt,
		}
		if item.IsLegacy {
			if d.PushToken == "" {
				continue
			}
			item.IsOnline = slices.Contains(online, utils.DefaultDeviceID)
		} else {
			item.DeviceID = *d.InstallID
			item.IsCurrent = item.DeviceID == c.TokenDeviceID
			item.IsOnline = slices.Contains(online, item.DeviceID)
		}
		items = append(items, item)
	}

	logs.Info("[GetUserDevices] 用户 %d 获取设备列表成功，共 %d 个设备", userID, len(items))
	c.Success(items)
}

// DeactivateDevice 停用设备
// @Title 停用设备
// @Description 旧版客户端停用指定平台的设备；新版客户端只清掉本机的推送 token，设备仍在登录设备列表里，device_type 只校验取值
// @Param	Authorization	header	string	true	"Bearer {token}"
// @Param	device_type	path	string	true	"设备类型 (ios / android / macos / windows)"
// @Success 200 {object} dto.ApiResponse
// @Failure 400 {object} dto.ApiResponse
// @router /:device_type/deactivate [post]
func (c *DeviceController) DeactivateDevice() {
	deviceType := c.Ctx.Input.Param(":device_type")
	if !c.isValidDeviceType(deviceType) {
		c.Error(conf.PARAMS_ERROR, c.Tr("api.invalid_device_type"))
		return
	}

	userID := c.GetCurrentUserID()
	var err error
	if c.isLegacyDevice() {
		err = auth.DeactivateDevice(userID, deviceType)
	} else {
		err = auth.ClearInstallPushToken(userID, c.TokenDeviceID)
	}
	if err != nil {
		logs.Error("[DeactivateDevice] 停用设备失败: user=%d, type=%s, err=%v", userID, deviceType, err)
		c.Error(conf.SERVER_ERROR, c.Tr("api.operation_failed"))
		return
	}

	logs.Info("[DeactivateDevice] 用户 %d 停用 %s 设备成功", userID, deviceType)
	c.Success(nil)
}

// RemoveDevice 单独下线一台设备
// @Title 单独下线设备
// @Description 让指定设备的 token 立即失效并断开连接，它可以重新登录。不能下线本机和旧版设备
// @Param	Authorization	header	string	true	"Bearer {token}"
// @Param	body	body	dto.RemoveDeviceReq	true	"要下线的设备号"
// @Success 200 {object} dto.ApiResponse
// @Failure 400 {object} dto.ApiResponse "设备号格式错误，或是本机"
// @Failure 404 {object} dto.ApiResponse "没有这台设备"
// @Failure 2201 {object} dto.ApiResponse "token 已失效"
// @router /api/v1/devices/remove [post]
func (c *DeviceController) RemoveDevice() {
	claims := c.currentClaims()
	if claims == nil {
		c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		return
	}
	var req dto.RemoveDeviceReq
	// 旧版设备没有设备号，过不了格式校验
	if err := c.ParseAndValidate(&req); err != nil || !auth.IsValidInstallID(req.DeviceID) || req.DeviceID == claims.DeviceID {
		c.Error(conf.PARAMS_ERROR, c.Tr("api.invalid_params"))
		return
	}

	err := auth.RemoveInstallDevice(auth.RemoveInstallDeviceParams{
		UserID:              claims.UserID,
		TokenVersion:        claims.TokenVersion,
		CallerDeviceID:      claims.DeviceID,
		CallerDeviceVersion: claims.DeviceVersion,
		TargetID:            req.DeviceID,
	})
	switch {
	case err == nil:
	case errors.Is(err, auth.ErrDeviceNotFound):
		c.Error(conf.NOT_FOUND)
		return
	case errors.Is(err, auth.ErrTokenVersionChanged):
		c.Error(conf.TOKEN_INVALID, c.Tr("api.token_invalid"))
		return
	default:
		logs.Error("[RemoveDevice] 下线设备失败: user=%d, err=%v", claims.UserID, err)
		c.Error(conf.SERVER_ERROR, c.Tr("api.operation_failed"))
		return
	}

	// 顺序不能反：先删缓存再断开连接，否则设备能用旧 token 立刻重连。
	// 库里已经改好，这两步出错都不算失败
	if err := auth.InvalidateDeviceSessionCache(claims.UserID, req.DeviceID); err != nil {
		logs.Warn("[RemoveDevice] 会话缓存未失效，旧 token 短时间内仍可能有效: user=%d", claims.UserID)
	}
	if _, err := disconnectDevice(claims.UserID, req.DeviceID); err != nil {
		logs.Warn("[RemoveDevice] 断开连接失败: user=%d, err=%v", claims.UserID, err)
	}
	logs.Info("[RemoveDevice] 用户 %d 下线了一台设备", claims.UserID)
	c.Success(nil)
}

// installSession 取 token 里的会话信息，写设备行时在锁内复核
func installSession(claims *utils.Claims) auth.InstallSession {
	return auth.InstallSession{TokenVersion: claims.TokenVersion, InstallID: claims.DeviceID, DeviceVersion: claims.DeviceVersion}
}

// voipTokenPattern PushKit token 是十六进制串，目前 64 位；上限与 devices.voip_token 一致。空串表示清空。
// 下限挡住随手填的短串：写入会把同一个 token 从别的设备行上摘掉
var voipTokenPattern = regexp.MustCompile(`^([0-9a-fA-F]{64,200})?$`)

// isValidCallPush 来电推送能力的取值是否合法，没传算合法
func isValidCallPush(req dto.CallPushReq) bool {
	return (req.VoIPToken == nil || voipTokenPattern.MatchString(*req.VoIPToken)) &&
		(req.CallPush == nil || (*req.CallPush >= 0 && *req.CallPush <= 127))
}

func callPushUpdate(req dto.CallPushReq) auth.CallPushUpdate {
	return auth.CallPushUpdate{VoIPToken: req.VoIPToken, CallPush: req.CallPush}
}

// isLegacyDevice 请求来自旧版客户端（token 里没有自己的设备号）
func (c *DeviceController) isLegacyDevice() bool {
	return c.TokenDeviceID == utils.DefaultDeviceID
}

// isValidDeviceType 旧版只有 ios、android，新版另有 macos、windows
func (c *DeviceController) isValidDeviceType(deviceType string) bool {
	if c.isLegacyDevice() {
		return deviceType == "ios" || deviceType == "android"
	}
	return auth.IsValidInstallDeviceType(deviceType)
}

// ParseAndValidate 解析并验证请求参数
func (c *DeviceController) ParseAndValidate(obj interface{}) error {
	if err := c.Ctx.BindJSON(obj); err != nil {
		logs.Error("[ParseAndValidate] JSON 解析失败: %v", err)
		return err
	}

	valid := validation.Validation{}
	ok, err := valid.Valid(obj)
	if err != nil {
		logs.Error("[ParseAndValidate] 参数验证错误: %v", err)
		return err
	}

	if !ok {
		// 注意：这里不能 return 外层的 err —— valid.Valid 成功时 err 为 nil，
		// 直接返回会让所有 valid 标签形同虚设（空 push_token 就是这样漏进模型层的）。
		for _, verr := range valid.Errors {
			logs.Error("[ParseAndValidate] 验证失败: %s %s", verr.Key, verr.Message)
		}
		return errors.New("参数验证失败")
	}

	return nil
}
