package api

import (
	"errors"
	"strings"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/core/validation"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/auth"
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

	// 获取当前登录用户 ID
	userID := c.GetCurrentUserID()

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
			c.TokenDeviceID,
			req.DeviceName,
			req.DeviceType,
			req.PushProvider,
			req.PushToken,
		)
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

	// 更新推送 token（旧版按 user_id + device_type 定位，新版按 token 里的设备号）
	userID := c.GetCurrentUserID()
	var err error
	if c.isLegacyDevice() {
		err = auth.UpdateDevicePushToken(userID, req.DeviceType, req.PushProvider, req.PushToken)
	} else {
		err = auth.UpdateInstallPushToken(userID, c.TokenDeviceID, req.DeviceType, req.PushProvider, req.PushToken)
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

// GetUserDevices 获取用户的所有设备
// @Title 获取用户设备列表
// @Description 获取当前用户的所有活跃设备
// @Param	Authorization	header	string	true	"Bearer {token}"
// @Success 200 {object} dto.ApiResponse{data=[]auth.Device}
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

	logs.Info("[GetUserDevices] 用户 %d 获取设备列表成功，共 %d 个设备", userID, len(devices))
	c.Success(devices)
}

// DeactivateDevice 停用设备
// @Title 停用设备
// @Description 旧版客户端停用指定平台的设备；新版客户端停用 token 里的设备号那一台，device_type 只校验取值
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
		err = auth.DeactivateInstallDevice(userID, c.TokenDeviceID)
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
// @Description 请求 {device_id}。只接受正式 token，目标不能是本机。规格见 docs/multi-device-implementation.md 2.3，由任务 B2 实现
// @Failure 501 {object} map[string]interface{} "尚未实现"
// @router /api/v1/devices/remove [post]
func (c *DeviceController) RemoveDevice() {
	c.Error(conf.NOT_IMPLEMENTED)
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
