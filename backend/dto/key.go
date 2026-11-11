package dto

// ============= 身份密钥上传 =============

// UploadIdentityKeyReq 上传身份密钥请求
type UploadIdentityKeyReq struct {
	DeviceID       string `json:"device_id" valid:"Required"`
	RegistrationID int32  `json:"registration_id" valid:"Required;Min(0)"`
	IdentityKey    string `json:"identity_key" valid:"Required"` // Base64 编码的公钥
}

// UploadIdentityKeyResp 上传身份密钥响应
type UploadIdentityKeyResp struct {
	Success     bool   `json:"success"`
	Message     string `json:"message"`
	Fingerprint string `json:"fingerprint,omitempty"`
}

// ============= PreKeys 批量上传 =============

// PreKeyItem PreKey 单项
type PreKeyItem struct {
	PreKeyID  int32  `json:"prekey_id" valid:"Required;Min(0)"`
	PublicKey string `json:"public_key" valid:"Required"` // Base64 编码
}

// UploadPreKeysReq 批量上传 PreKeys 请求
type UploadPreKeysReq struct {
	DeviceID string       `json:"device_id" valid:"Required"`
	PreKeys  []PreKeyItem `json:"prekeys" valid:"Required"` // 建议上传 100 个
}

// UploadPreKeysResp 批量上传 PreKeys 响应
type UploadPreKeysResp struct {
	Success        bool `json:"success"`
	UploadedCount  int  `json:"uploaded_count"`
	RemainingCount int  `json:"remaining_count"` // 服务器上剩余的 PreKey 数量
}

// ============= 签名 PreKey 上传 =============

// SignedPreKeyData 签名 PreKey 数据
type SignedPreKeyData struct {
	SignedPreKeyID int32  `json:"signed_prekey_id" valid:"Required;Min(0)"`
	PublicKey      string `json:"public_key" valid:"Required"` // Base64 编码
	Signature      string `json:"signature" valid:"Required"`  // Base64 编码的签名
	Timestamp      int64  `json:"timestamp" valid:"Required"`  // 签名时间戳
}

// UploadSignedPreKeyReq 上传签名 PreKey 请求
type UploadSignedPreKeyReq struct {
	DeviceID     string           `json:"device_id" valid:"Required"`
	SignedPreKey SignedPreKeyData `json:"signed_prekey" valid:"Required"`
}

// UploadSignedPreKeyResp 上传签名 PreKey 响应
type UploadSignedPreKeyResp struct {
	Success bool   `json:"success"`
	Message string `json:"message"`
}

// ============= 获取 PreKey Bundle =============

// GetPreKeyBundleReq 获取 PreKey Bundle 请求（通过路径参数）
type GetPreKeyBundleReq struct {
	ContactUserID int64  `json:"contact_user_id" valid:"Required;Min(1)"`
	DeviceID      string `json:"device_id"` // 可选，不指定则返回默认设备
}

// PreKeyBundleResp PreKey Bundle 响应
type PreKeyBundleResp struct {
	UserID         int64  `json:"user_id"`
	DeviceID       string `json:"device_id"`
	RegistrationID int32  `json:"registration_id"`
	IdentityKey    string `json:"identity_key"`    // Base64
	KeyFingerprint string `json:"key_fingerprint"` // SHA-256 前 8 字节 hex

	// 签名 PreKey
	SignedPreKey struct {
		SignedPreKeyID int32  `json:"signed_prekey_id"`
		PublicKey      string `json:"public_key"` // Base64
		Signature      string `json:"signature"`  // Base64
	} `json:"signed_prekey"`

	// 一次性 PreKey（可选）
	PreKey *struct {
		PreKeyID  int32  `json:"prekey_id"`
		PublicKey string `json:"public_key"` // Base64
	} `json:"prekey,omitempty"`
}

// ============= 按指纹查询密钥 =============

// IdentityKeyByFingerprintResp 按指纹查询密钥响应
type IdentityKeyByFingerprintResp struct {
	UserID      int64  `json:"user_id"`
	IdentityKey string `json:"identity_key"`    // Base64
	Fingerprint string `json:"key_fingerprint"` // 请求的指纹
}

// ============= 密钥统计 =============

// KeyStatusResp 密钥状态响应
type KeyStatusResp struct {
	DeviceID            string `json:"device_id"`
	HasIdentityKey      bool   `json:"has_identity_key"`
	HasSignedPreKey     bool   `json:"has_signed_prekey"`
	RemainingPreKeys    int    `json:"remaining_prekeys"`     // 剩余可用的 PreKey 数量
	NeedPreKeyRefill    bool   `json:"need_prekey_refill"`    // 是否需要补充 PreKey
	SignedPreKeyExpired bool   `json:"signed_prekey_expired"` // 签名 PreKey 是否过期（超过 30 天）

	// 当前在用身份公钥的指纹（SHA-256 前 8 字节 hex）；没有在用的钥时为空串
	IdentityKeyFingerprint string `json:"identity_key_fingerprint"`
}
