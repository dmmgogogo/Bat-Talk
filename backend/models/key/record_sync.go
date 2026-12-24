// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package key

import (
	"errors"
	"fmt"
	"time"

	"github.com/beego/beego/v2/client/orm"
	"github.com/go-sql-driver/mysql"
)

// RecordSync 公钥记录同步行，每个账号一行。Blob 由客户端加密，不得写进日志。
type RecordSync struct {
	Version    int64
	IdentityFP string
	Blob       string
}

// ErrRecordSyncFingerprint 上传内容所属的身份钥不是服务器当前的（含服务器上没有钥）
var ErrRecordSyncFingerprint = errors.New("公钥记录所属的身份钥不是当前的")

// RecordSyncConflictError 服务器上的版本不等于 base_version
type RecordSyncConflictError struct {
	CurrentVersion int64 // 服务器当前版本，没有记录时为 0
}

func (e *RecordSyncConflictError) Error() string {
	return fmt.Sprintf("公钥记录版本冲突: current=%d", e.CurrentVersion)
}

// PutRecordSyncParams 上传公钥记录的参数，格式由调用方校验
type PutRecordSyncParams struct {
	UserID int64
	// TokenVersion 请求所用 token 的版本，持锁后与库里的比对
	TokenVersion int
	// InstallID、DeviceVersion 请求所用 token 的设备号和 dv，持锁后复核。旧版客户端没有自己的设备行，忽略
	InstallID     string
	DeviceVersion int
	BaseVersion   int64
	Version       int64 // 必须大于 BaseVersion
	IdentityFP    string
	Blob          string
}

// GetRecordSync 查公钥记录，没有时返回零值（Version 为 0）
func GetRecordSync(userID int64) (*RecordSync, error) {
	r := &RecordSync{}
	err := orm.NewOrm().Raw(
		"SELECT version, identity_fp, `blob` FROM identity_record_sync WHERE user_id = ?", userID,
	).QueryRow(&r.Version, &r.IdentityFP, &r.Blob)
	if err != nil && err != orm.ErrNoRows {
		return nil, err
	}
	return r, nil
}

// PutRecordSync 服务器版本等于 BaseVersion 时写入，否则返回 *RecordSyncConflictError。
// 先锁 users 行，与上传、重置身份公钥（UploadIdentityKey）串行：
// 否则指纹比对通过后身份被重置，旧钥的数据会在重置删掉这一行之后又写回来。
func PutRecordSync(p PutRecordSyncParams) error {
	if p.BaseVersion < 0 || p.Version <= p.BaseVersion {
		return errors.New("version 必须大于 base_version")
	}

	// 不用 DoTx：它提交失败时只打日志、返回 nil
	tx, err := orm.NewOrm().Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.RollbackUnlessCommit() }()

	// ⚠️ 必须是事务里的第一条语句，原因见 UploadIdentityKey
	var tokenVersion int
	err = tx.Raw(`SELECT token_version FROM users WHERE id = ? FOR UPDATE`, p.UserID).QueryRow(&tokenVersion)
	if err != nil {
		return err
	}
	if p.TokenVersion != tokenVersion {
		return ErrTokenVersionStale
	}
	if err = checkDeviceSession(tx, p.UserID, p.InstallID, p.DeviceVersion); err != nil {
		return err
	}

	current, err := getActiveIdentityKey(tx, p.UserID, DefaultDeviceID)
	if err == orm.ErrNoRows {
		return ErrRecordSyncFingerprint
	}
	if err != nil {
		return err
	}
	if current.KeyFingerprint != p.IdentityFP {
		return ErrRecordSyncFingerprint
	}

	written, err := writeRecordSync(tx, p)
	if err != nil {
		return err
	}
	if !written {
		conflict := &RecordSyncConflictError{}
		err = tx.Raw(`SELECT version FROM identity_record_sync WHERE user_id = ?`, p.UserID).QueryRow(&conflict.CurrentVersion)
		if err != nil && err != orm.ErrNoRows {
			return err
		}
		return conflict
	}
	return tx.Commit()
}

// writeRecordSync 条件写，版本判断和写入是同一条语句。返回是否写入。
func writeRecordSync(tx orm.TxOrmer, p PutRecordSyncParams) (bool, error) {
	now := time.Now()
	if p.BaseVersion == 0 {
		_, err := tx.Raw(
			"INSERT INTO identity_record_sync (user_id, version, identity_fp, `blob`, updated_at) VALUES (?, ?, ?, ?, ?)",
			p.UserID, p.Version, p.IdentityFP, p.Blob, now,
		).Exec()
		// 主键冲突：已经有一行
		var mysqlErr *mysql.MySQLError
		if errors.As(err, &mysqlErr) && mysqlErr.Number == 1062 {
			return false, nil
		}
		return err == nil, err
	}

	res, err := tx.Raw(
		"UPDATE identity_record_sync SET version = ?, identity_fp = ?, `blob` = ?, updated_at = ? WHERE user_id = ? AND version = ?",
		p.Version, p.IdentityFP, p.Blob, now, p.UserID, p.BaseVersion,
	).Exec()
	if err != nil {
		return false, err
	}
	// version 一定会变，命中就算一行，不受驱动 clientFoundRows 设置影响
	affected, err := res.RowsAffected()
	return affected == 1, err
}
