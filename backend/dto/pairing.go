// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package dto

// 扫码授权、公钥记录同步、公钥查询的请求和响应。
// 规格见 docs/multi-device-implementation.md 第 5、6 节。二进制字段都是标准 Base64，不能带换行。

// ==================== 扫码授权 ====================

// CreatePairingSessionResp 新建配对会话响应
type CreatePairingSessionResp struct {
	PairingID string `json:"pairing_id"` // 16 字节随机数，小写十六进制
	ExpiresIn int64  `json:"expires_in"` // 秒
}

// PairingSessionResp 新设备轮询配对会话的响应
type PairingSessionResp struct {
	Status     string `json:"status"`               // waiting、delivered、acknowledged、done
	EphPubO    string `json:"eph_pub_o,omitempty"`  // 仅 delivered、acknowledged 时有
	Ciphertext string `json:"ciphertext,omitempty"` // 同上
}

// PairingReceivedReq 新设备确认收到载荷
type PairingReceivedReq struct {
	Nonce string `json:"nonce" valid:"Required"` // 16 字节
}

// PairingCompleteReq 新设备确认已导入
type PairingCompleteReq struct {
	Confirm string `json:"confirm" valid:"Required"` // HMAC-SHA256，32 字节
}

// PairingPeerResp 已登录设备查看新设备的响应
type PairingPeerResp struct {
	DeviceName string `json:"device_name"` // 新设备自报，界面要写明
	DeviceType string `json:"device_type"`
	Status     string `json:"status"`
	Nonce      string `json:"nonce"`   // acknowledged 之前为空串
	Confirm    string `json:"confirm"` // done 之前为空串
}

// PairingPayloadReq 已登录设备提交加密载荷
type PairingPayloadReq struct {
	EphPubO    string `json:"eph_pub_o" valid:"Required"`  // 32 字节
	Ciphertext string `json:"ciphertext" valid:"Required"` // iv(12) | AES-256-GCM 密文和标签，解码后不超过 1MB
}

// PairingStatusResp 状态转移成功后的响应
type PairingStatusResp struct {
	Status string `json:"status"` // 转移后的状态；作废时为 cancelled
}

// ==================== 公钥记录同步 ====================

// RecordSyncResp 公钥记录。没有时 version 为 0，其余为空串
type RecordSyncResp struct {
	Version    int64  `json:"version"`
	IdentityFP string `json:"identity_fp"`
	Blob       string `json:"blob"`
}

// PutRecordSyncReq 上传公钥记录
type PutRecordSyncReq struct {
	BaseVersion int64  `json:"base_version"` // 客户端合并时依据的版本，服务器上没有时填 0
	Version     int64  `json:"version"`      // 必须大于 base_version
	IdentityFP  string `json:"identity_fp"`  // 必须等于服务器当前指纹
	Blob        string `json:"blob"`         // Base64 文本，长度不超过 1MB
}

// RecordSyncVersionResp 上传成功后的版本；版本冲突时是服务器当前的版本
type RecordSyncVersionResp struct {
	Version int64 `json:"version"`
}

// ==================== 公钥查询 ====================

// LookupIdentityKeysReq 批量查询当前身份公钥
type LookupIdentityKeysReq struct {
	UserIDs []int64 `json:"user_ids" valid:"Required"` // 最多 100 个
}

// LookupIdentityKeysResp 没有关系的、不存在的、没有公钥的用户都不出现在 keys 里
type LookupIdentityKeysResp struct {
	Keys []IdentityKeyItem `json:"keys"`
}

// IdentityKeyItem 一个用户当前的身份公钥
type IdentityKeyItem struct {
	UserID      int64  `json:"user_id"`
	IdentityKey string `json:"identity_key"` // 完整公钥，Base64
	Fingerprint string `json:"fingerprint"`
}
