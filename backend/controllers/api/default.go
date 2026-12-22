package api

import "github.com/beego/beego/v2/server/web"

type DefaultController struct {
	BaseController
}

func (c *DefaultController) Get() {
	serverVersion := "v1.1.1+3"
	forceUpgrade, _ := web.AppConfig.Bool("upgrade::force")
	minIOSVersion, _ := web.AppConfig.String("upgrade::min_ios_version")
	minAndroidVersion, _ := web.AppConfig.String("upgrade::min_android_version")
	minMacOSVersion, _ := web.AppConfig.String("upgrade::min_macos_version")
	appStoreURL, _ := web.AppConfig.String("upgrade::app_store_url")
	playStoreURL, _ := web.AppConfig.String("upgrade::play_store_url")
	upgradeMessage, _ := web.AppConfig.String("upgrade::message")

	c.Success(map[string]interface{}{
		"message":        "ok",
		"server_version": serverVersion,
		"upgrade": map[string]interface{}{
			"force":               forceUpgrade,
			"min_ios_version":     minIOSVersion,
			"min_android_version": minAndroidVersion,
			"min_macos_version":   minMacOSVersion,
			"app_store_url":       appStoreURL,
			"play_store_url":      playStoreURL,
			"message":             upgradeMessage,
		},
	})
}
