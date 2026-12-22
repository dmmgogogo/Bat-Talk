package auth

import (
	"time"

	"secure-chat/utils"

	"github.com/beego/beego/v2/client/orm"
)

// clearPushTokenParams 只停止推送、不停用设备要写的字段
func clearPushTokenParams(now time.Time) orm.Params {
	return orm.Params{"push_token": "", "updated_at": now}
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
		_, err = tx.QueryTable(new(Device).TableName()).Filter("id", target.ID).Update(params)
		return err
	})
}
