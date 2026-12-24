// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package admin

import (
	"errors"
	"sync"
	"sync/atomic"
	"time"

	"secure-chat/dto"

	"github.com/beego/beego/v2/client/orm"
)

// upgradeSettingsID 表里只有这一行
const upgradeSettingsID = 1

// UpgradeSettings 版本升级设置
type UpgradeSettings struct {
	ID                int       `orm:"pk;column(id)"`
	Force             bool      `orm:"column(force_upgrade)"`
	MinIOSVersion     string    `orm:"column(min_ios_version);size(32)"`
	MinAndroidVersion string    `orm:"column(min_android_version);size(32)"`
	MinMacOSVersion   string    `orm:"column(min_macos_version);size(32)"`
	AppStoreURL       string    `orm:"column(app_store_url);size(500)"`
	PlayStoreURL      string    `orm:"column(play_store_url);size(500)"`
	Message           string    `orm:"column(message);size(500)"`
	ReleasedIOS       string    `orm:"column(released_ios_version);size(32)"`
	ReleasedAndroid   string    `orm:"column(released_android_version);size(32)"`
	ReleasedMacOS     string    `orm:"column(released_macos_version);size(32)"`
	UpdatedAt         time.Time `orm:"column(updated_at);auto_now;type(datetime)"`
}

func (s *UpgradeSettings) TableName() string { return "admin_upgrade_settings" }

// ToDTO 转成下发的格式
func (s *UpgradeSettings) ToDTO() dto.UpgradeSettings {
	return dto.UpgradeSettings{
		Force: s.Force, MinIOSVersion: s.MinIOSVersion, MinAndroidVersion: s.MinAndroidVersion, MinMacOSVersion: s.MinMacOSVersion,
		AppStoreURL: s.AppStoreURL, PlayStoreURL: s.PlayStoreURL, Message: s.Message,
	}
}

// Released 管理员填的已发布版本
func (s *UpgradeSettings) Released() dto.ReleasedVersions {
	return dto.ReleasedVersions{IOS: s.ReleasedIOS, Android: s.ReleasedAndroid, MacOS: s.ReleasedMacOS}
}

// 升级检查不用登录、每次启动 App 都会调，所以放在内存里不查库。
// 后端只有一个进程，保存时更新这里就立即生效；直接改库要重启才生效。
var (
	upgradeCache  atomic.Pointer[UpgradeSettings]
	upgradeSaveMu sync.Mutex
)

// CurrentUpgradeSettings 后台保存过的升级设置，没有返回 nil
func CurrentUpgradeSettings() *UpgradeSettings { return upgradeCache.Load() }

// LoadUpgradeSettings 启动时从库里读一次
func LoadUpgradeSettings() error {
	s := &UpgradeSettings{ID: upgradeSettingsID}
	err := orm.NewOrm().Read(s)
	if err == orm.ErrNoRows {
		upgradeCache.Store(nil)
		return nil
	}
	if err != nil {
		return err
	}
	upgradeCache.Store(s)
	return nil
}

// ErrUpgradeChanged 读取之后设置被别处改过，没有保存
var ErrUpgradeChanged = errors.New("升级设置已被别处修改")

// UpgradeState 一份完整的升级设置，写进操作记录
type UpgradeState struct {
	dto.UpgradeSettings
	dto.ReleasedVersions
}

// SaveUpgradeSettings 保存并立即生效，操作记录写在同一事务里。
// before 是调用方判断要不要管理员密码时依据的设置，current 返回此刻生效的；两者不同就不保存，
// 否则别处刚改过时，提高最低版本可能绕过密码。
func SaveUpgradeSettings(v, before UpgradeState, ip string, current func() UpgradeState) error {
	upgradeSaveMu.Lock()
	defer upgradeSaveMu.Unlock()
	if current() != before {
		return ErrUpgradeChanged
	}

	s := &UpgradeSettings{
		ID: upgradeSettingsID, Force: v.Force, MinIOSVersion: v.MinIOSVersion, MinAndroidVersion: v.MinAndroidVersion,
		MinMacOSVersion: v.MinMacOSVersion, AppStoreURL: v.AppStoreURL, PlayStoreURL: v.PlayStoreURL, Message: v.Message,
		ReleasedIOS: v.IOS, ReleasedAndroid: v.Android, ReleasedMacOS: v.MacOS,
		UpdatedAt: time.Now(),
	}
	tx, err := orm.NewOrm().Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.RollbackUnlessCommit() }()
	if _, err := tx.InsertOrUpdate(s); err != nil {
		return err
	}
	if err := WriteAudit(tx, ActionUpdateUpgrade, ip, "upgrade", before, v); err != nil {
		return err
	}
	if err := tx.Commit(); err != nil {
		return err
	}
	upgradeCache.Store(s)
	return nil
}
