// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package key

import (
	"bytes"
	"encoding/base64"
	"errors"
	"time"

	"secure-chat/models/auth"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
)

// DefaultDeviceID 身份密钥固定使用的设备号：一个账号只有一把身份公钥。
const DefaultDeviceID = "default-device"

const identityKeySize = 32

var (
	// ErrInvalidIdentityKey 公钥不是合法 Base64，或解码后不是 32 字节
	ErrInvalidIdentityKey = errors.New("身份公钥格式错误")
	// ErrIdentityKeyConflict 服务器当前的公钥与客户端期望的不一致
	ErrIdentityKeyConflict = errors.New("身份公钥冲突")
	// ErrClientUpgradeRequired 旧版客户端不允许再覆盖身份公钥
	ErrClientUpgradeRequired = errors.New("客户端版本过低，不能覆盖身份公钥")
	// ErrTokenVersionStale 请求所用 token 的版本已不是库里当前的版本
	ErrTokenVersionStale = errors.New("token 已失效")
	// ErrPasswordChanged 校验密码之后、提交重置之前，密码被改了（或调用方根本没校验密码）
	ErrPasswordChanged = errors.New("登录密码已变更，需重新校验")
)

// UploadIdentityKeyParams 上传身份公钥的参数
type UploadIdentityKeyParams struct {
	UserID int64
	// TokenVersion 请求所用 token 的版本，持锁后与库里的比对
	TokenVersion int
	// InstallID、DeviceVersion 请求所用 token 的设备号和 dv。旧版客户端（空串或 default-device）没有自己的设备行，忽略
	InstallID      string
	DeviceVersion  int
	RegistrationID int32
	IdentityKey    string // Base64
	// ExpectedFingerprint 客户端认为服务器当前的指纹。nil 表示没传（旧版客户端），空串表示认为没有钥。
	ExpectedFingerprint *string
	ResetIdentity       bool
	// VerifiedPasswordHash 调用方校验密码时用的那个 hash，重置时必填。
	// bcrypt 很慢，校验放在事务外；事务内持锁后再比对 hash，确认期间密码没被改过。
	VerifiedPasswordHash string
	// RejectOverwrite 开关 reject_identity_overwrite 的值
	RejectOverwrite bool
}

// UploadIdentityKeyResult 上传身份公钥的结果
type UploadIdentityKeyResult struct {
	Fingerprint string
	// Reset 为 true 时旧 token 已全部作废，调用方必须用 TokenVersion 签发新 token，并断开该用户的 WebSocket
	Reset        bool
	TokenVersion int
	// Superseded 首次登记公钥时被作废登录的其他设备，调用方要断开它们
	Superseded []auth.SupersededDevice
}

// DecodeIdentityKey 解码 Base64 身份公钥并校验长度
func DecodeIdentityKey(identityKey string) ([]byte, error) {
	raw, err := base64.StdEncoding.DecodeString(identityKey)
	if err != nil || len(raw) != identityKeySize {
		return nil, ErrInvalidIdentityKey
	}
	return raw, nil
}

// UploadIdentityKey 上传身份公钥。判断和写入在同一事务内，并先锁 users 行，
// 使同一用户的并发上传串行执行（首次上传时 identity_keys 没有行可锁）。
func UploadIdentityKey(p UploadIdentityKeyParams) (*UploadIdentityKeyResult, error) {
	raw, err := DecodeIdentityKey(p.IdentityKey)
	if err != nil {
		return nil, err
	}
	// 解码会忽略换行，统一存规范编码
	identityKey := base64.StdEncoding.EncodeToString(raw)
	result := &UploadIdentityKeyResult{Fingerprint: ComputeKeyFingerprint(identityKey)}

	// 不用 DoTx：它提交失败时只打日志、返回 nil，会让没落库的重置被当成成功
	tx, err := orm.NewOrm().Begin()
	if err != nil {
		return nil, err
	}
	defer func() { _ = tx.RollbackUnlessCommit() }()

	// ⚠️ 必须是事务里的第一条语句：REPEATABLE READ 的快照在第一次普通 SELECT 时建立，
	// 拿到锁之前若有普通 SELECT，后面会读到对方提交之前的旧公钥。
	var tokenVersion int
	var passwordHash string
	err = tx.Raw(
		`SELECT token_version, COALESCE(password_hash, '') FROM users WHERE id = ? FOR UPDATE`, p.UserID,
	).QueryRow(&tokenVersion, &passwordHash)
	if err != nil {
		return nil, err
	}

	// 入口处的 token 校验不够：等锁期间可能刚好有重置提交，token_version 缓存也可能被并发请求写回旧值。
	// 不在这里复核，已作废的旧 token 仍能走旧版覆盖路径把公钥盖回去。
	if p.TokenVersion != tokenVersion {
		return nil, ErrTokenVersionStale
	}
	if err = checkDeviceSession(tx, p.UserID, p.InstallID, p.DeviceVersion); err != nil {
		return nil, err
	}

	// 这里不加 FOR UPDATE：users 行锁已保证串行，再锁会在首次上传时产生间隙锁，
	// 不同用户同时首次上传可能互相死锁。
	current, err := getActiveIdentityKey(tx, p.UserID, DefaultDeviceID)
	if err != nil && err != orm.ErrNoRows {
		return nil, err
	}
	now := time.Now()

	if err == orm.ErrNoRows {
		if p.ExpectedFingerprint != nil && *p.ExpectedFingerprint != "" {
			return nil, ErrIdentityKeyConflict
		}
		_, err = tx.Raw(
			`INSERT INTO identity_keys (user_id, device_id, registration_id, identity_key, key_fingerprint, is_active, created_at, updated_at)
			VALUES (?, ?, ?, ?, ?, true, ?, ?)`,
			p.UserID, DefaultDeviceID, p.RegistrationID, identityKey, result.Fingerprint, now, now,
		).Exec()
		if err != nil {
			return nil, err
		}
		if err = markDeviceIdentity(tx, p.UserID, p.InstallID, result.Fingerprint); err != nil {
			return nil, err
		}
		if result.Superseded, err = auth.SupersedeOtherDevices(tx, p.UserID, p.InstallID); err != nil {
			return nil, err
		}
		if err = tx.Commit(); err != nil {
			return nil, err
		}
		auth.MarkSessionsSuperseded(p.UserID, result.Superseded)
		return result, nil
	}

	// 比较完整公钥，不比较 64 位指纹
	currentRaw, _ := base64.StdEncoding.DecodeString(current.IdentityKey)
	if !bytes.Equal(currentRaw, raw) {
		if p.ExpectedFingerprint == nil {
			if p.RejectOverwrite {
				return nil, ErrClientUpgradeRequired
			}
		} else {
			if !p.ResetIdentity || *p.ExpectedFingerprint != current.KeyFingerprint {
				return nil, ErrIdentityKeyConflict
			}
			if p.VerifiedPasswordHash == "" || p.VerifiedPasswordHash != passwordHash {
				return nil, ErrPasswordChanged
			}
			result.Reset = true
		}

		if err = archiveIdentityKey(tx, current); err != nil {
			logs.Error("[UploadIdentityKey] 归档旧公钥失败: user=%d, err=%v", p.UserID, err)
			return nil, err
		}
	}

	// 公钥相同时不写设备行的 identity_fp：公钥是公开的，重传一遍不能证明持有私钥。
	// 公钥相同时也走这条更新：沿用原行为刷新 registration_id，并补齐旧数据里空的指纹
	_, err = tx.Raw(
		`UPDATE identity_keys SET registration_id = ?, identity_key = ?, key_fingerprint = ?, updated_at = ? WHERE id = ?`,
		p.RegistrationID, identityKey, result.Fingerprint, now, current.ID,
	).Exec()
	if err != nil {
		return nil, err
	}

	if result.Reset {
		// 持有 users 行锁，读到的 token_version 不会被别人改，直接加一即可
		result.TokenVersion = tokenVersion + 1
		_, err = tx.Raw(
			`UPDATE users SET token_version = ?, ban_base_tv = NULL, updated_at = ? WHERE id = ?`,
			result.TokenVersion, now, p.UserID,
		).Exec()
		if err != nil {
			return nil, err
		}
		if err = markDeviceIdentity(tx, p.UserID, p.InstallID, result.Fingerprint); err != nil {
			return nil, err
		}
		// 其他设备都被踢下线了，不清掉推送凭据它们还会收到推送，来电会全屏响铃
		if err = auth.ClearOtherDevicesPush(tx, p.UserID, p.InstallID); err != nil {
			return nil, err
		}
		// 这两样都是用旧钥加密的，新钥解不开。群密钥包裹删掉后，他会重新出现在各群的「待确认成员」里
		for _, query := range []string{
			`DELETE FROM identity_record_sync WHERE user_id = ?`,
			`DELETE FROM group_encrypted_keys WHERE user_id = ?`,
		} {
			if _, err = tx.Raw(query, p.UserID).Exec(); err != nil {
				return nil, err
			}
		}
	}

	if err = tx.Commit(); err != nil {
		return nil, err
	}

	if result.Reset {
		// 必须在提交之后删缓存，原因见 auth.SetUserPassword。
		// 删除失败不能当作重置失败：公钥已经换了，最坏是缓存过期（60 秒）前旧 token 仍有效。
		if err := auth.InvalidateUserTokenVersionCache(p.UserID); err != nil {
			logs.Warn("[UploadIdentityKey] token_version 缓存未失效，旧 token 短时间内仍可能有效: user=%d", p.UserID)
		}
	}
	return result, nil
}

// hasInstallRow 该设备号是否有自己的设备行；旧版客户端没有
func hasInstallRow(installID string) bool {
	return installID != "" && installID != DefaultDeviceID
}

// checkDeviceSession 持有 users 行锁后复核设备会话。入口处的校验有缓存，
// 等锁期间设备也可能刚被移除，不复核的话被移除的设备仍能换掉公钥或转正。
func checkDeviceSession(tx orm.TxOrmer, userID int64, installID string, deviceVersion int) error {
	if !hasInstallRow(installID) {
		return nil
	}
	var current int
	err := tx.Raw(`SELECT session_version FROM devices WHERE user_id = ? AND install_id = ?`, userID, installID).QueryRow(&current)
	if err == orm.ErrNoRows || (err == nil && current != deviceVersion) {
		return ErrTokenVersionStale
	}
	return err
}

// markDeviceIdentity 记下这台设备持有 fingerprint 对应的身份私钥，下次登录直接是正式状态。
// 只能在私钥确定在这台设备上时调用：首次上传、重置身份、通过转正挑战。
func markDeviceIdentity(tx orm.TxOrmer, userID int64, installID, fingerprint string) error {
	if !hasInstallRow(installID) {
		return nil
	}
	_, err := tx.Raw(`UPDATE devices SET identity_fp = ?, updated_at = ? WHERE user_id = ? AND install_id = ?`,
		fingerprint, time.Now(), userID, installID).Exec()
	return err
}
