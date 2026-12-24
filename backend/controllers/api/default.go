// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"secure-chat/dto"
	"secure-chat/models/admin"

	"github.com/beego/beego/v2/server/web"
)

type DefaultController struct {
	BaseController
}

func (c *DefaultController) Get() {
	serverVersion := "v1.1.1+3"
	upgrade, _ := CurrentUpgrade()

	c.Success(map[string]interface{}{
		"message":        "ok",
		"server_version": serverVersion,
		"upgrade":        upgrade,
	})
}

// CurrentUpgrade 当前生效的升级设置：后台保存过就用库里的（fromDB 为 true），否则用配置文件 [upgrade]。
func CurrentUpgrade() (upgrade dto.UpgradeSettings, fromDB bool) {
	if s := admin.CurrentUpgradeSettings(); s != nil {
		return s.ToDTO(), true
	}
	upgrade.Force, _ = web.AppConfig.Bool("upgrade::force")
	upgrade.MinIOSVersion, _ = web.AppConfig.String("upgrade::min_ios_version")
	upgrade.MinAndroidVersion, _ = web.AppConfig.String("upgrade::min_android_version")
	upgrade.MinMacOSVersion, _ = web.AppConfig.String("upgrade::min_macos_version")
	upgrade.AppStoreURL, _ = web.AppConfig.String("upgrade::app_store_url")
	upgrade.PlayStoreURL, _ = web.AppConfig.String("upgrade::play_store_url")
	upgrade.Message, _ = web.AppConfig.String("upgrade::message")
	return upgrade, false
}
