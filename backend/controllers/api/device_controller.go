package api

import (
	"errors"
	"strings"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/core/validation"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/auth"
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
	if req.DeviceType != "ios" && req.DeviceType != "android" {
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
	device, err := auth.RegisterOrUpdateDevice(
		userID,
		req.DeviceID,
		req.DeviceName,
		req.DeviceType,
		req.PushProvider,
		req.PushToken,
	)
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

	logs.Info("[RegisterDevice] 用户 %d 注册设备成功: %s", userID, device.DeviceID)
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

	// 更新推送 token（按 user_id + device_type 定位）
	userID := c.GetCurrentUserID()
	err := auth.UpdateDevicePushToken(userID, req.DeviceType, req.PushProvider, req.PushToken)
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
// @Description 停用指定平台的设备（按 user_id + device_type 定位）
// @Param	Authorization	header	string	true	"Bearer {token}"
// @Param	device_type	path	string	true	"设备类型 (ios / android)"
// @Success 200 {object} dto.ApiResponse
// @Failure 400 {object} dto.ApiResponse
// @router /:device_type/deactivate [post]
func (c *DeviceController) DeactivateDevice() {
	deviceType := c.Ctx.Input.Param(":device_type")
	if deviceType != "ios" && deviceType != "android" {
		c.Error(conf.PARAMS_ERROR, c.Tr("api.invalid_device_type"))
		return
	}

	userID := c.GetCurrentUserID()
	err := auth.DeactivateDevice(userID, deviceType)
	if err != nil {
		logs.Error("[DeactivateDevice] 停用设备失败: user=%d, type=%s, err=%v", userID, deviceType, err)
		c.Error(conf.SERVER_ERROR, c.Tr("api.operation_failed"))
		return
	}

	logs.Info("[DeactivateDevice] 用户 %d 停用 %s 设备成功", userID, deviceType)
	c.Success(nil)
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
