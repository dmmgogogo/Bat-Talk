// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package dto

import "time"

// ============= 设备注册 =============

// CallPushReq 来电推送能力，设备注册和更新推送 token 共用。不传保留已有值，旧版设备（default-device）传了也忽略
type CallPushReq struct {
	VoIPToken *string `json:"voip_token"` // iOS 的 PushKit token，十六进制，64 到 200 位；空串表示清空
	CallPush  *int    `json:"call_push"`  // 来电推送协议版本，0 到 127；0 表示不接
}

// RegisterDeviceReq 注册设备请求
type RegisterDeviceReq struct {
	DeviceID     string `json:"device_id" valid:"Required"`   // 设备唯一标识
	DeviceName   string `json:"device_name"`                  // 设备名称（可选）
	DeviceType   string `json:"device_type" valid:"Required"` // ios, android
	PushProvider string `json:"push_provider"`                // apns, fcm, jpush, auto
	PushToken    string `json:"push_token"`                   // 推送 token（可选，后续可更新）
	CallPushReq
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
	CallPushReq
}

// UpdatePushTokenResp 更新推送 token 响应
type UpdatePushTokenResp struct {
	Success bool   `json:"success"`
	Message string `json:"message"`
}

// ============= 登录设备管理 =============

// LoginDeviceItem 登录设备列表的一项
type LoginDeviceItem struct {
	DeviceID   string     `json:"device_id"`   // 旧版设备为空串
	DeviceName string     `json:"device_name"` // 由那台设备自报
	DeviceType string     `json:"device_type"` // ios, android, macos, windows
	IsCurrent  bool       `json:"is_current"`  // 是不是发请求的这台
	IsOnline   bool       `json:"is_online"`
	IsLegacy   bool       `json:"is_legacy"`    // 旧版客户端，不能单独下线
	Authorized bool       `json:"authorized"`   // 已证明持有当前身份私钥，或账号还没有身份公钥
	LastSeenAt *time.Time `json:"last_seen_at"` // 没有记录时为 null
	CreatedAt  time.Time  `json:"created_at"`
}

// RemoveDeviceReq 单独下线设备请求
type RemoveDeviceReq struct {
	DeviceID string `json:"device_id" valid:"Required"`
}

// ============= 待授权设备转正 =============

// ActivateChallengeResp 转正挑战
type ActivateChallengeResp struct {
	ChallengeID string `json:"challenge_id"` // 32 位十六进制
	ServerPub   string `json:"server_pub"`   // Base64，32 字节
	Nonce       string `json:"nonce"`        // Base64，32 字节
	ExpiresIn   int64  `json:"expires_in"`   // 秒
}

// ActivateReq 提交转正证明
type ActivateReq struct {
	ChallengeID string `json:"challenge_id"`
	Proof       string `json:"proof"` // Base64，32 字节
}

// ActivateResp 转正成功，返回正式 token
type ActivateResp struct {
	Token        string `json:"token"`
	RefreshToken string `json:"refresh_token"`
	ExpiresIn    int64  `json:"expires_in"`
	DeviceID     string `json:"device_id"`
	AuthState    string `json:"auth_state"` // 恒为 full
}
