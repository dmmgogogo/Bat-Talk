// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package key

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"time"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
)

func init() {
	// 注册 Signal 密钥相关模型
	orm.RegisterModel(
		new(IdentityKey),
		new(IdentityKeyHistory),
		new(PreKey),
		new(SignedPreKey),
		new(Session),
	)
}

// IdentityKey 身份密钥模型
type IdentityKey struct {
	ID                int64      `orm:"pk;auto;column(id)" json:"id"`
	UserID            int64      `orm:"column(user_id);index" json:"user_id"`
	DeviceID          string     `orm:"column(device_id);size(100);index" json:"device_id"`
	RegistrationID    int32      `orm:"column(registration_id)" json:"registration_id"`
	IdentityKey       string     `orm:"column(identity_key);type(text)" json:"-"` // Base64 编码存储
	IdentityKeyBase64 string     `orm:"-" json:"identity_key"`                    // 用于 JSON 响应
	KeyFingerprint    string     `orm:"column(key_fingerprint);size(16)" json:"key_fingerprint"`
	IsActive          bool       `orm:"column(is_active);default(true)" json:"is_active"`
	CreatedAt         time.Time  `orm:"column(created_at);auto_now_add;type(datetime)" json:"created_at"`
	UpdatedAt         time.Time  `orm:"column(updated_at);auto_now;type(datetime)" json:"updated_at"`
	DeletedAt         *time.Time `orm:"column(deleted_at);null;type(datetime)" json:"deleted_at,omitempty"`
}

func (i *IdentityKey) TableName() string {
	return "identity_keys"
}

// IdentityKeyHistory 身份密钥历史（保留旧版本用于解密历史消息）
type IdentityKeyHistory struct {
	ID             int64     `orm:"pk;auto;column(id)" json:"id"`
	UserID         int64     `orm:"column(user_id);index" json:"user_id"`
	DeviceID       string    `orm:"column(device_id);size(64)" json:"device_id"`
	IdentityKey    string    `orm:"column(identity_key);type(text)" json:"-"`
	KeyFingerprint string    `orm:"column(key_fingerprint);size(16);index" json:"key_fingerprint"`
	CreatedAt      time.Time `orm:"column(created_at);type(datetime)" json:"created_at"`
	ReplacedAt     time.Time `orm:"column(replaced_at);auto_now_add;type(datetime)" json:"replaced_at"`
}

func (h *IdentityKeyHistory) TableName() string {
	return "identity_key_history"
}

// PreKey 预共享密钥模型
type PreKey struct {
	ID                  int64      `orm:"pk;auto;column(id)" json:"id"`
	UserID              int64      `orm:"column(user_id);index" json:"user_id"`
	DeviceID            string     `orm:"column(device_id);size(100);index" json:"device_id"`
	PreKeyID            int32      `orm:"column(prekey_id)" json:"prekey_id"`
	PreKeyData          string     `orm:"column(prekey_data);type(text)" json:"-"` // Base64 编码存储
	PreKeyDataBase64    string     `orm:"-" json:"prekey_data"`                    // 用于 JSON 响应
	IsUsed              bool       `orm:"column(is_used);default(false);index" json:"is_used"`
	UsedAt              *time.Time `orm:"column(used_at);null;type(datetime)" json:"used_at,omitempty"`
	UsedForConversation *int64     `orm:"column(used_for_conversation_with);null" json:"used_for_conversation_with,omitempty"`
	CreatedAt           time.Time  `orm:"column(created_at);auto_now_add;type(datetime)" json:"created_at"`
}

func (p *PreKey) TableName() string {
	return "prekeys"
}

// SignedPreKey 签名预共享密钥模型
type SignedPreKey struct {
	ID                  int64      `orm:"pk;auto;column(id)" json:"id"`
	UserID              int64      `orm:"column(user_id);index" json:"user_id"`
	DeviceID            string     `orm:"column(device_id);size(100);index" json:"device_id"`
	SignedPreKeyID      int32      `orm:"column(signed_prekey_id)" json:"signed_prekey_id"`
	SignedPreKeyData    string     `orm:"column(signed_prekey_data);type(text)" json:"-"` // Base64 编码存储
	SignedPreKeyDataB64 string     `orm:"-" json:"signed_prekey_data"`                    // 用于 JSON 响应
	Signature           string     `orm:"column(signature);type(text)" json:"-"`          // Base64 编码存储
	SignatureBase64     string     `orm:"-" json:"signature"`                             // 用于 JSON 响应
	IsActive            bool       `orm:"column(is_active);default(true);index" json:"is_active"`
	CreatedAt           time.Time  `orm:"column(created_at);auto_now_add;type(datetime)" json:"created_at"`
	RotatedAt           *time.Time `orm:"column(rotated_at);null;type(datetime)" json:"rotated_at,omitempty"`
}

func (s *SignedPreKey) TableName() string {
	return "signed_prekeys"
}

// Session Double Ratchet 会话模型
type Session struct {
	ID              int64     `orm:"pk;auto;column(id)" json:"id"`
	UserID          int64     `orm:"column(user_id);index" json:"user_id"`
	DeviceID        string    `orm:"column(device_id);size(100)" json:"device_id"`
	ContactUserID   int64     `orm:"column(contact_user_id);index" json:"contact_user_id"`
	ContactDeviceID string    `orm:"column(contact_device_id);size(100)" json:"contact_device_id"`
	SessionData     string    `orm:"column(session_data);type(text)" json:"-"` // Base64 编码存储
	IsActive        bool      `orm:"column(is_active);default(true);index" json:"is_active"`
	CreatedAt       time.Time `orm:"column(created_at);auto_now_add;type(datetime)" json:"created_at"`
	UpdatedAt       time.Time `orm:"column(updated_at);auto_now;type(datetime)" json:"updated_at"`
}

func (s *Session) TableName() string {
	return "sessions"
}

// ==================== IdentityKey 业务方法 ====================

// GetIdentityKey 获取身份密钥
func GetIdentityKey(userID int64, deviceID string) (*IdentityKey, error) {
	o := orm.NewOrm()

	identityKey := &IdentityKey{}
	err := o.QueryTable(new(IdentityKey).TableName()).
		Filter("user_id", userID).
		Filter("device_id", deviceID).
		Filter("is_active", true).
		One(identityKey)

	if err != nil {
		return nil, err
	}

	return identityKey, nil
}

// CreateOrUpdateIdentityKey 创建或更新身份密钥
func CreateOrUpdateIdentityKey(userID int64, deviceID string, registrationID int32, identityKey []byte) (*IdentityKey, error) {
	o := orm.NewOrm()

	// Base64 编码
	identityKeyStr := base64.StdEncoding.EncodeToString(identityKey)

	// 检查是否已存在
	existing, err := GetIdentityKey(userID, deviceID)

	if err == orm.ErrNoRows {
		// 创建新的
		newKey := &IdentityKey{
			UserID:         userID,
			DeviceID:       deviceID,
			RegistrationID: registrationID,
			IdentityKey:    identityKeyStr,
			IsActive:       true,
			CreatedAt:      time.Now(),
			UpdatedAt:      time.Now(),
		}

		id, err := o.Insert(newKey)
		if err != nil {
			return nil, err
		}
		newKey.ID = id
		return newKey, nil
	}

	// 更新现有的
	existing.RegistrationID = registrationID
	existing.IdentityKey = identityKeyStr
	existing.UpdatedAt = time.Now()

	_, err = o.Update(existing, "RegistrationID", "IdentityKey", "UpdatedAt")
	if err != nil {
		return nil, err
	}

	return existing, nil
}

// ==================== PreKey 业务方法 ====================

// BatchCreatePreKeys 批量创建 PreKeys
func BatchCreatePreKeys(userID int64, deviceID string, preKeys []PreKey) error {
	o := orm.NewOrm()

	// 设置共同字段
	now := time.Now()
	for i := range preKeys {
		preKeys[i].UserID = userID
		preKeys[i].DeviceID = deviceID
		preKeys[i].CreatedAt = now
	}

	_, err := o.InsertMulti(100, preKeys)
	return err
}

// GetAvailablePreKey 获取一个可用的 PreKey
func GetAvailablePreKey(userID int64, deviceID string) (*PreKey, error) {
	o := orm.NewOrm()

	preKey := &PreKey{}
	err := o.QueryTable(new(PreKey).TableName()).
		Filter("user_id", userID).
		Filter("device_id", deviceID).
		Filter("is_used", false).
		OrderBy("id").
		Limit(1).
		One(preKey)

	if err != nil {
		return nil, err
	}

	return preKey, nil
}

// MarkPreKeyAsUsed 标记 PreKey 为已使用
func MarkPreKeyAsUsed(preKeyID int64, usedBy int64) error {
	o := orm.NewOrm()

	now := time.Now()
	_, err := o.QueryTable(new(PreKey).TableName()).
		Filter("id", preKeyID).
		Update(orm.Params{
			"is_used":                    true,
			"used_at":                    now,
			"used_for_conversation_with": usedBy,
		})

	return err
}

// GetRemainingPreKeysCount 获取剩余 PreKeys 数量
func GetRemainingPreKeysCount(userID int64, deviceID string) (int64, error) {
	o := orm.NewOrm()

	count, err := o.QueryTable(new(PreKey).TableName()).
		Filter("user_id", userID).
		Filter("device_id", deviceID).
		Filter("is_used", false).
		Count()

	return count, err
}

// ==================== SignedPreKey 业务方法 ====================

// CreateSignedPreKey 创建 Signed PreKey
func CreateSignedPreKey(userID int64, deviceID string, signedPreKeyID int32, signedPreKeyData, signature []byte) (*SignedPreKey, error) {
	o := orm.NewOrm()

	// Base64 编码
	signedPreKeyDataStr := base64.StdEncoding.EncodeToString(signedPreKeyData)
	signatureStr := base64.StdEncoding.EncodeToString(signature)

	// 停用旧的 Signed PreKey
	_, _ = o.QueryTable(new(SignedPreKey).TableName()).
		Filter("user_id", userID).
		Filter("device_id", deviceID).
		Update(orm.Params{
			"is_active": false,
		})

	// 创建新的
	newKey := &SignedPreKey{
		UserID:           userID,
		DeviceID:         deviceID,
		SignedPreKeyID:   signedPreKeyID,
		SignedPreKeyData: signedPreKeyDataStr,
		Signature:        signatureStr,
		IsActive:         true,
		CreatedAt:        time.Now(),
	}

	id, err := o.Insert(newKey)
	if err != nil {
		return nil, err
	}

	newKey.ID = id
	return newKey, nil
}

// GetActiveSignedPreKey 获取活跃的 Signed PreKey
func GetActiveSignedPreKey(userID int64, deviceID string) (*SignedPreKey, error) {
	o := orm.NewOrm()

	signedPreKey := &SignedPreKey{}
	err := o.QueryTable(new(SignedPreKey).TableName()).
		Filter("user_id", userID).
		Filter("device_id", deviceID).
		Filter("is_active", true).
		OrderBy("-id").
		Limit(1).
		One(signedPreKey)

	if err != nil {
		return nil, err
	}

	return signedPreKey, nil
}

// ==================== Session 业务方法 ====================

// GetSession 获取会话
func GetSession(userID int64, contactUserID int64, contactDeviceID string) (*Session, error) {
	o := orm.NewOrm()

	session := &Session{}
	err := o.QueryTable(new(Session).TableName()).
		Filter("user_id", userID).
		Filter("contact_user_id", contactUserID).
		Filter("contact_device_id", contactDeviceID).
		Filter("is_active", true).
		One(session)

	if err != nil {
		return nil, err
	}

	return session, nil
}

// CreateSession 创建会话
func CreateSession(userID int64, deviceID string, contactUserID int64, contactDeviceID string, sessionData []byte) (*Session, error) {
	o := orm.NewOrm()

	// Base64 编码
	sessionDataStr := base64.StdEncoding.EncodeToString(sessionData)

	// 先检查是否已存在活跃会话
	existing, err := GetSession(userID, contactUserID, contactDeviceID)
	if err == nil && existing != nil {
		// 更新现有会话
		existing.SessionData = sessionDataStr
		existing.UpdatedAt = time.Now()
		_, err = o.Update(existing, "SessionData", "UpdatedAt")
		return existing, err
	}

	// 创建新会话
	session := &Session{
		UserID:          userID,
		DeviceID:        deviceID,
		ContactUserID:   contactUserID,
		ContactDeviceID: contactDeviceID,
		SessionData:     sessionDataStr,
		IsActive:        true,
		CreatedAt:       time.Now(),
		UpdatedAt:       time.Now(),
	}

	id, err := o.Insert(session)
	if err != nil {
		return nil, err
	}

	session.ID = id
	return session, nil
}

// UpdateSession 更新会话数据
func UpdateSession(sessionID int64, sessionData []byte) error {
	o := orm.NewOrm()

	// Base64 编码
	sessionDataStr := base64.StdEncoding.EncodeToString(sessionData)

	_, err := o.QueryTable(new(Session).TableName()).
		Filter("id", sessionID).
		Update(orm.Params{
			"session_data": sessionDataStr,
			"updated_at":   time.Now(),
		})

	return err
}

// DeleteSession 删除会话（软删除）
func DeleteSession(userID int64, contactUserID int64, contactDeviceID string) error {
	o := orm.NewOrm()

	_, err := o.QueryTable(new(Session).TableName()).
		Filter("user_id", userID).
		Filter("contact_user_id", contactUserID).
		Filter("contact_device_id", contactDeviceID).
		Update(orm.Params{
			"is_active":  false,
			"updated_at": time.Now(),
		})

	return err
}

// ComputeKeyFingerprint 计算密钥指纹（SHA-256 前 8 字节 = 16 字符 hex）
func ComputeKeyFingerprint(identityKeyBase64 string) string {
	keyBytes, err := base64.StdEncoding.DecodeString(identityKeyBase64)
	if err != nil {
		return ""
	}
	hash := sha256.Sum256(keyBytes)
	return hex.EncodeToString(hash[:8])
}

// GetActiveIdentityKeyFingerprint 返回该设备当前在用的身份公钥指纹；没有在用的钥返回 ""。
// 库里 key_fingerprint 为空（旧数据）时按 identity_key 实时计算。
// 查询出错返回 error，调用方不能把它当成「没有钥」。
func GetActiveIdentityKeyFingerprint(userID int64, deviceID string) (string, error) {
	current, err := getActiveIdentityKey(orm.NewOrm(), userID, deviceID)
	if err == orm.ErrNoRows {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	return current.KeyFingerprint, nil
}

// getActiveIdentityKey 查当前在用的身份公钥，没有返回 orm.ErrNoRows。
// /keys/status 和身份公钥上传共用，保证两边对「当前钥」的定义一致。
// 返回的 KeyFingerprint 一定有值：库里为空（旧数据）时按 identity_key 现算。
func getActiveIdentityKey(o orm.QueryExecutor, userID int64, deviceID string) (*IdentityKey, error) {
	current := &IdentityKey{UserID: userID, DeviceID: deviceID}
	err := o.Raw(
		`SELECT id, identity_key, COALESCE(key_fingerprint, ''), created_at FROM identity_keys WHERE user_id = ? AND device_id = ? AND is_active = true ORDER BY id LIMIT 1`,
		userID, deviceID,
	).QueryRow(&current.ID, &current.IdentityKey, &current.KeyFingerprint, &current.CreatedAt)
	if err != nil {
		return nil, err
	}
	if current.KeyFingerprint == "" {
		current.KeyFingerprint = ComputeKeyFingerprint(current.IdentityKey)
	}
	return current, nil
}

// GetIdentityKeyByFingerprint 按指纹查询 Identity Key（先查当前表，再查历史表）
func GetIdentityKeyByFingerprint(userID int64, fingerprint string) (string, error) {
	o := orm.NewOrm()

	// 1. 查当前 identity_keys
	var currentKey string
	err := o.Raw(
		`SELECT identity_key FROM identity_keys WHERE user_id = ? AND key_fingerprint = ? AND is_active = true LIMIT 1`,
		userID, fingerprint,
	).QueryRow(&currentKey)
	if err == nil {
		return currentKey, nil
	}

	// 2. 查历史表
	var historyKey string
	err = o.Raw(
		`SELECT identity_key FROM identity_key_history WHERE user_id = ? AND key_fingerprint = ? ORDER BY replaced_at DESC LIMIT 1`,
		userID, fingerprint,
	).QueryRow(&historyKey)
	if err == nil {
		return historyKey, nil
	}

	logs.Warn("[GetIdentityKeyByFingerprint] not found: user=%d, fp=%s", userID, fingerprint)
	return "", orm.ErrNoRows
}

// archiveIdentityKey 将当前密钥归档到历史表（更新前、在同一事务内调用）。
// 失败必须返回错误让调用方回滚：旧公钥没归档就被覆盖，联系人就再也解不开用它加密的历史消息。
func archiveIdentityKey(o orm.QueryExecutor, current *IdentityKey) error {
	if current.IdentityKey == "" {
		return nil
	}

	// 检查历史表是否已有相同指纹（避免重复归档）
	var count int
	err := o.Raw(
		`SELECT COUNT(*) FROM identity_key_history WHERE user_id = ? AND key_fingerprint = ?`,
		current.UserID, current.KeyFingerprint,
	).QueryRow(&count)
	if err != nil {
		return err
	}
	if count > 0 {
		return nil
	}

	_, err = o.Raw(
		`INSERT INTO identity_key_history (user_id, device_id, identity_key, key_fingerprint, created_at, replaced_at) VALUES (?, ?, ?, ?, ?, ?)`,
		current.UserID, current.DeviceID, current.IdentityKey, current.KeyFingerprint, current.CreatedAt, time.Now(),
	).Exec()
	return err
}

// CheckKeyStatus 检查密钥状态
func CheckKeyStatus(userID int64, deviceID string) (hasIdentity bool, hasSignedPreKey bool, remainingPreKeys int64, err error) {
	o := orm.NewOrm()

	// 检查 Identity Key
	identityCount, _ := o.QueryTable(new(IdentityKey).TableName()).
		Filter("user_id", userID).
		Filter("device_id", deviceID).
		Filter("is_active", true).
		Count()
	hasIdentity = identityCount > 0

	// 检查 Signed PreKey
	signedCount, _ := o.QueryTable(new(SignedPreKey).TableName()).
		Filter("user_id", userID).
		Filter("device_id", deviceID).
		Filter("is_active", true).
		Count()
	hasSignedPreKey = signedCount > 0

	// 统计剩余 PreKeys
	remainingPreKeys, _ = GetRemainingPreKeysCount(userID, deviceID)

	return
}

// ErrActivateRejected 转正证明未通过，或账号没有身份公钥
var ErrActivateRejected = errors.New("转正证明未通过")

// ActivateDeviceParams 待授权设备转正的参数，前四项取自请求所用的 token
type ActivateDeviceParams struct {
	UserID        int64
	TokenVersion  int
	InstallID     string
	DeviceVersion int
	// Verify 用账号当前的身份公钥校验证明。在持锁期间调用，不能做耗时操作
	Verify func(identityPub []byte, fingerprint string) bool
}

// ActivateDevice 校验通过后把设备行的 identity_fp 写为当前指纹。
// 读公钥、校验、写设备行在同一把 users 行锁内，期间公钥不会被换掉。
// 未通过返回 ErrActivateRejected，token 已失效返回 ErrTokenVersionStale。
func ActivateDevice(p ActivateDeviceParams) error {
	tx, err := orm.NewOrm().Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.RollbackUnlessCommit() }()

	// 必须是事务里的第一条语句，原因见 UploadIdentityKey
	var tokenVersion int
	if err := tx.Raw(`SELECT token_version FROM users WHERE id = ? FOR UPDATE`, p.UserID).QueryRow(&tokenVersion); err != nil {
		return err
	}
	if tokenVersion != p.TokenVersion {
		return ErrTokenVersionStale
	}
	if err := checkDeviceSession(tx, p.UserID, p.InstallID, p.DeviceVersion); err != nil {
		return err
	}

	current, err := getActiveIdentityKey(tx, p.UserID, DefaultDeviceID)
	if err == orm.ErrNoRows {
		return ErrActivateRejected
	}
	if err != nil {
		return err
	}
	identityPub, err := DecodeIdentityKey(current.IdentityKey)
	if err != nil || !p.Verify(identityPub, current.KeyFingerprint) {
		return ErrActivateRejected
	}
	if err := markDeviceIdentity(tx, p.UserID, p.InstallID, current.KeyFingerprint); err != nil {
		return err
	}
	return tx.Commit()
}
