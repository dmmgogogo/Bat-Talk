package auth

import (
	"errors"
	"time"

	"secure-chat/utils"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
)

// 管理后台对账号的操作：封禁、解封、重置密码。

// TempPasswordTTL 一次性密码的有效期
const TempPasswordTTL = 72 * time.Hour

// ErrUserUnavailable 用户不存在或已注销
var ErrUserUnavailable = errors.New("用户不存在或已注销")

// ErrBanStateUnchanged 已经是要设置的封禁状态，没有改动
var ErrBanStateUnchanged = errors.New("封禁状态没有变化")

// TempPasswordExpired 当前密码是一次性密码且已过期。没有过期时间的按过期处理。
func (u *User) TempPasswordExpired(now time.Time) bool {
	return u.MustChangePassword && (u.TempPasswordExpiresAt == nil || !now.Before(*u.TempPasswordExpiresAt))
}

// IsUserBanned 直接查库
func IsUserBanned(userID int64) (bool, error) {
	var n int
	err := orm.NewOrm().Raw("SELECT COUNT(*) FROM users WHERE id = ? AND banned_at IS NOT NULL", userID).QueryRow(&n)
	return n > 0, err
}

// SetUserBanned 封禁或解封。封禁时同一事务里让所有旧 token 失效、清掉全部设备的推送凭据；
// 提交后调用方还要断开长连接。解封只清标记，用户要重新登录。
// inTx 在写入之后、提交之前调用，用来写操作记录：记录写不进去，操作也不生效。before 是改动前的用户。
func SetUserBanned(userID int64, banned bool, inTx func(tx orm.TxOrmer, before *User) error) error {
	err := updateUserByAdmin(userID, inTx, func(user *User, now time.Time) (orm.Params, error) {
		if (user.BannedAt != nil) == banned {
			return nil, ErrBanStateUnchanged
		}
		if !banned {
			return orm.Params{"banned_at": nil}, nil
		}
		return orm.Params{"banned_at": now, "token_version": user.TokenVersion + 1}, nil
	})
	if err == nil && banned {
		invalidateTokenVersionTwice(userID)
	}
	return err
}

// ResetUserPassword 把密码换成一次性密码，expiresAt 之后不能再用。
// 其余与 SetUserBanned 的封禁相同：旧 token 全部失效、推送凭据清空，调用方提交后断开长连接。
func ResetUserPassword(userID int64, passwordHash string, expiresAt time.Time, inTx func(tx orm.TxOrmer, before *User) error) error {
	if passwordHash == "" {
		return errors.New("passwordHash 不能为空")
	}
	err := updateUserByAdmin(userID, inTx, func(user *User, now time.Time) (orm.Params, error) {
		return orm.Params{
			"password_hash": passwordHash, "password_set_at": now, "token_version": user.TokenVersion + 1,
			"must_change_password": true, "temp_password_expires_at": expiresAt,
		}, nil
	})
	if err == nil {
		invalidateTokenVersionTwice(userID)
	}
	return err
}

// updateUserByAdmin 锁住用户后按 change 返回的列更新；改了 token_version 就一并清推送凭据。
func updateUserByAdmin(userID int64, inTx func(tx orm.TxOrmer, before *User) error,
	change func(user *User, now time.Time) (orm.Params, error)) error {
	err := withUserRowLock(userID, func(tx orm.TxOrmer, _ int) error {
		user := &User{ID: userID}
		if err := tx.Read(user); err != nil {
			return err
		}
		if user.DeletedAt != nil {
			return ErrUserUnavailable
		}
		now := time.Now()
		params, err := change(user, now)
		if err != nil {
			return err
		}
		params["updated_at"] = now
		if _, err := tx.QueryTable(user.TableName()).Filter("id", userID).Update(params); err != nil {
			return err
		}
		if _, revoked := params["token_version"]; revoked {
			// 不能用 ClearOtherDevicesPush：不指定保留的设备时，它会留下旧版客户端的行
			if _, err := tx.QueryTable(new(Device).TableName()).Filter("user_id", userID).
				Update(clearPushTokenParams(now)); err != nil {
				return err
			}
		}
		return inTx(tx, user)
	})
	if err == orm.ErrNoRows {
		return ErrUserUnavailable
	}
	return err
}

// tokenVersionRecheckDelay 要长于一次「查库再写缓存」的耗时
const tokenVersionRecheckDelay = 2 * time.Second

// invalidateTokenVersionTwice 提交之后删两次缓存。并发请求可能在第一次删除之后写回旧值，
// 那样旧 token 还能用一个缓存 TTL（见 userTokenVersionCacheTTL），过一会儿再删一次就不会。
func invalidateTokenVersionTwice(userID int64) {
	if err := InvalidateUserTokenVersionCache(userID); err != nil {
		logs.Error("[Admin] 缓存没删掉，旧 token 最多再有效 %s: userID=%d", userTokenVersionCacheTTL, userID)
	}
	utils.SafeGo("auth.invalidateTokenVersionTwice", func() {
		time.Sleep(tokenVersionRecheckDelay)
		_ = InvalidateUserTokenVersionCache(userID)
	})
}
