// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package auth

import (
	"context"
	"fmt"
	"time"

	"secure-chat/utils"

	"secure-chat/pkg/redis"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
)

// clearPushTokenParams 只停止推送、不停用设备要写的字段
func clearPushTokenParams(now time.Time) orm.Params {
	return orm.Params{"push_token": "", "voip_token": "", "call_push": 0, "updated_at": now}
}

// ClearOtherDevicesPush 清掉该用户除 keepDeviceID 以外所有设备的推送凭据，在让其他设备登录失效的同一事务里调用。
// 只清推送、不停用：重新登录会再上报。旧版设备之间分不清是哪台，保留的是旧版时，旧版行都保留。
func ClearOtherDevicesPush(tx orm.TxOrmer, userID int64, keepDeviceID string) error {
	others := orm.NewCondition().And("install_id__isnull", false)
	if keepDeviceID != "" && keepDeviceID != utils.DefaultDeviceID {
		others = orm.NewCondition().Or("install_id__isnull", true).OrNot("install_id", keepDeviceID)
	}
	_, err := tx.QueryTable(new(Device).TableName()).
		SetCond(orm.NewCondition().And("user_id", userID).AndCond(others)).
		Update(clearPushTokenParams(time.Now()))
	return err
}

// ClearVoIPToken 苹果说 token 已失效时清掉。只清仍是这个 token 的行，设备可能刚上报了新的。
func ClearVoIPToken(deviceRowID int64, token string) error {
	_, err := orm.NewOrm().QueryTable(new(Device).TableName()).
		Filter("id", deviceRowID).
		Filter("voip_token", token).
		Update(orm.Params{"voip_token": "", "updated_at": time.Now()})
	return err
}

// ClearInstallPushToken 新版设备自己调停用接口时用：停止推送，但设备仍在登录设备列表里。
// 不能把 is_active 置 0：它的 token 还有效，从列表里消失就等于隐身。
func ClearInstallPushToken(userID int64, installID string) error {
	_, err := orm.NewOrm().QueryTable(new(Device).TableName()).
		Filter("user_id", userID).
		Filter("install_id", installID).
		Update(clearPushTokenParams(time.Now()))
	return err
}

// RemoveInstallDeviceParams 单独下线一台设备的参数
type RemoveInstallDeviceParams struct {
	UserID int64
	// 发起请求的 token 里的值，持锁后与库里的比对
	TokenVersion        int
	CallerDeviceID      string
	CallerDeviceVersion int
	// TargetID 要下线的设备号
	TargetID string
}

// RemoveInstallDevice 单独下线一台新版设备：session_version 加一作废它的 token，同时停用并清掉推送 token。
// identity_fp 一并清空：重新登录只能拿到待授权 token，要重新证明持有身份私钥。
// 目标不存在返回 ErrDeviceNotFound；调用方自己的 token 已失效返回 ErrTokenVersionChanged。
// 成功后调用方必须先调 InvalidateDeviceSessionCache，再断开该设备的连接。
func RemoveInstallDevice(p RemoveInstallDeviceParams) error {
	return withUserRowLock(p.UserID, func(tx orm.TxOrmer, tokenVersion int) error {
		// 入口的校验有缓存，等锁期间也可能刚被另一台设备移除，这里要按库里的值再查一次
		if tokenVersion != p.TokenVersion {
			return ErrTokenVersionChanged
		}
		if p.CallerDeviceID != utils.DefaultDeviceID {
			caller, err := getInstallDevice(tx, p.UserID, p.CallerDeviceID)
			if err == ErrDeviceNotFound || (err == nil && caller.SessionVersion != p.CallerDeviceVersion) {
				return ErrTokenVersionChanged
			}
			if err != nil {
				return err
			}
		}

		target, err := getInstallDevice(tx, p.UserID, p.TargetID)
		if err != nil {
			return err
		}
		params := deactivateDeviceParams(time.Now())
		params["session_version"] = target.SessionVersion + 1
		params["identity_fp"] = ""
		_, err = tx.QueryTable(new(Device).TableName()).Filter("id", target.ID).Update(params)
		return err
	})
}

// IsDesktopDeviceRemoved 直接查库判断签发给 deviceVersion 的桌面设备是不是被 RemoveInstallDevice 移除的。
// 只比较 session_version 不够，主动登出也会加一；移除还会停用并清空 identity_fp。
// 移除之后又登录过的（重新启用）、手机、设备行不存在的都返回 false。
func IsDesktopDeviceRemoved(userID int64, installID string, deviceVersion int) (bool, error) {
	device, err := getInstallDevice(orm.NewOrm(), userID, installID)
	if err == ErrDeviceNotFound {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	desktop := device.DeviceType == "macos" || device.DeviceType == "windows"
	return desktop && device.SessionVersion != deviceVersion && !device.IsActive && device.IdentityFP == "", nil
}

// IsSessionCurrent 直接查库判断 token 的 token_version 和设备会话是否仍有效，用于 WebSocket 登记之后的复核。
// 不能走缓存：变更后删掉的缓存可能被并发请求写回旧值，复核就看不到刚提交的变更。
// 用户或设备行不存在算失效；查询出错返回 error，由调用方决定。
func IsSessionCurrent(userID int64, tokenVersion int, deviceID string, deviceVersion int) (bool, error) {
	o := orm.NewOrm()
	var currentTV int
	err := o.Raw("SELECT token_version FROM users WHERE id = ?", userID).QueryRow(&currentTV)
	if err == orm.ErrNoRows {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if currentTV != tokenVersion {
		return false, nil
	}
	if deviceID == utils.DefaultDeviceID {
		return true, nil
	}
	device, err := getInstallDevice(o, userID, deviceID)
	if err == ErrDeviceNotFound {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return device.SessionVersion == deviceVersion, nil
}

// SupersededDevice 登录被 SupersedeOtherDevices 作废的设备，SessionVersion 是作废前的值
type SupersededDevice struct {
	InstallID      string `orm:"column(install_id)"`
	SessionVersion int    `orm:"column(session_version)"`
}

// SupersedeOtherDevices 账号首次登记身份公钥时，让其他设备的登录失效并清推送凭据。
// 它们是账号还没有公钥时直接拿到正式登录的，没有证明过持有这把钥。必须持有 users 行锁；
// 调用方提交后要对返回的设备调 MarkSessionsSuperseded，并断开连接。
func SupersedeOtherDevices(tx orm.TxOrmer, userID int64, keepDeviceID string) ([]SupersededDevice, error) {
	var devices []SupersededDevice
	const others = ` user_id = ? AND install_id IS NOT NULL AND install_id <> ? AND is_active = 1`
	if _, err := tx.Raw(`SELECT install_id, session_version FROM devices WHERE`+others, userID, keepDeviceID).
		QueryRows(&devices); err != nil || len(devices) == 0 {
		return nil, err
	}
	if _, err := tx.Raw(`UPDATE devices SET session_version = session_version + 1, identity_fp = '' WHERE`+others,
		userID, keepDeviceID).Exec(); err != nil {
		return nil, err
	}
	return devices, ClearOtherDevicesPush(tx, userID, keepDeviceID)
}

// supersededKey 按会话记，设备之后再登录、被移除都不会混淆
func supersededKey(userID int64, installID string, deviceVersion int) string {
	return fmt.Sprintf("session_superseded:%d:%s:%d", userID, installID, deviceVersion)
}

// MarkSessionsSuperseded 提交之后调用：删会话缓存，并记下失效原因，客户端据此保留本机记录。
// 记到 refresh token 过期为止；写失败只记日志，那台设备会按普通失效处理。
func MarkSessionsSuperseded(userID int64, devices []SupersededDevice) {
	for _, d := range devices {
		_ = InvalidateDeviceSessionCache(userID, d.InstallID)
		if err := redis.RDB().Set(supersededKey(userID, d.InstallID, d.SessionVersion), 1, utils.RefreshTokenTTL); err != nil {
			logs.Warn("[DeviceSession] 记录失效原因失败: userID=%d error=%v", userID, err)
		}
	}
}

// IsSessionSuperseded 这次设备会话失效是不是 SupersedeOtherDevices 造成的
func IsSessionSuperseded(userID int64, installID string, deviceVersion int) (bool, error) {
	n, err := redis.RDB().Cli().Exists(context.Background(), supersededKey(userID, installID, deviceVersion)).Result()
	return n > 0, err
}
