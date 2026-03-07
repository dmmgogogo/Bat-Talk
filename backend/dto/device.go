package dto

// ============= 设备注册 =============

// RegisterDeviceReq 注册设备请求
type RegisterDeviceReq struct {
	DeviceID     string `json:"device_id" valid:"Required"`   // 设备唯一标识
	DeviceName   string `json:"device_name"`                  // 设备名称（可选）
	DeviceType   string `json:"device_type" valid:"Required"` // ios, android
	PushProvider string `json:"push_provider"`                // apns, fcm, jpush, auto
	PushToken    string `json:"push_token"`                   // 推送 token（可选，后续可更新）
}

// RegisterDeviceResp 注册设备响应
type RegisterDeviceResp struct {
	DeviceID     string `json:"device_id"`
	DeviceName   string `json:"device_name"`
	DeviceType   string `json:"device_type"`
	PushProvider string `json:"push_provider"`
	IsActive     bool   `json:"is_active"`
	CreatedAt    int64  `json:"created_at"` // Unix 时间戳
}

// UpdatePushTokenReq 更新推送 token 请求
type UpdatePushTokenReq struct {
	DeviceType   string `json:"device_type" valid:"Required"` // ios, android
	PushProvider string `json:"push_provider"`                // apns, fcm, jpush, auto
	PushToken    string `json:"push_token" valid:"Required"`
}

// UpdatePushTokenResp 更新推送 token 响应
type UpdatePushTokenResp struct {
	Success bool   `json:"success"`
	Message string `json:"message"`
}
