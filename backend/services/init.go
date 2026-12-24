// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package services

import (
	"database/sql"
	"secure-chat/pkg/dbase"
	"secure-chat/pkg/jsonx"
	"secure-chat/pkg/redis"
	"secure-chat/services/push"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
)

// InitMySQL 初始化 MySQL
func InitMySQL() {
	opt := dbase.Opt{}
	err := jsonx.ParseE(web.AppConfig.DefaultString("MYSQL_CONFIG", ""), &opt)
	if err != nil {
		logs.Error("Failed to init MySQL: %v", err)
		panic(err)
	}
	dbase.Init(&opt)
}

// InitRedis 初始化Redis
func InitRedis() {
	opt := redis.Opt{}
	err := jsonx.ParseE(web.AppConfig.DefaultString("REDIS_CONFIG", ""), &opt)
	if err != nil {
		logs.Error("Failed to init Redis: %v", err)
		panic(err)
	}
	redis.Init(&opt)
}

// CloseMySQL 关闭 MySQL 连接
func CloseMySQL() {
	// Beego ORM 会自动管理连接池
	logs.Info("[MySQL] Connection pool managed by Beego ORM")
}

// CloseRedis 关闭 Redis 连接
func CloseRedis() {
	// redis.RDB() 返回的是全局管理的客户端，无需手动关闭
	logs.Info("[Redis] Connection pool managed by go-redis")
}

// GetDB 获取底层 *sql.DB（仅用于复杂多行查询，其他场景请使用 dbase.Orm()）
func GetDB() (*sql.DB, error) {
	return orm.GetDB("default")
}

// InitPushService 初始化推送服务
func InitPushService() {
	// 读取推送服务配置
	enabled := web.AppConfig.DefaultBool("push::enabled", false)

	if !enabled {
		logs.Info("[Push] 推送服务未启用")
		// 即使未启用，也要初始化一个空的 manager
		push.InitPushManager(&push.PushConfig{Enabled: false})
		return
	}

	config := &push.PushConfig{
		Enabled: enabled,

		// iOS APNs 配置
		APNsEnabled:    web.AppConfig.DefaultBool("push::apns_enabled", false),
		APNsKeyID:      web.AppConfig.DefaultString("push::apns_key_id", ""),
		APNsTeamID:     web.AppConfig.DefaultString("push::apns_team_id", ""),
		APNsKeyPath:    web.AppConfig.DefaultString("push::apns_key_path", ""),
		APNsBundleID:   web.AppConfig.DefaultString("push::apns_bundle_id", ""),
		APNsProduction: web.AppConfig.DefaultBool("push::apns_production", false),

		// 极光推送配置
		JPushEnabled:      web.AppConfig.DefaultBool("push::jpush_enabled", false),
		JPushAppKey:       web.AppConfig.DefaultString("push::jpush_app_key", ""),
		JPushMasterSecret: web.AppConfig.DefaultString("push::jpush_master_secret", ""),

		// FCM 配置（HTTP v1）
		FCMEnabled:            web.AppConfig.DefaultBool("push::fcm_enabled", false),
		FCMProjectID:          web.AppConfig.DefaultString("push::fcm_project_id", ""),
		FCMServiceAccountPath: web.AppConfig.DefaultString("push::fcm_service_account_path", ""),

		// 来电推送开关
		CallVoIPEnabled: web.AppConfig.DefaultBool("push::call_voip_enabled", true),
		CallDataEnabled: web.AppConfig.DefaultBool("push::call_data_enabled", true),
		CallFriendsOnly: web.AppConfig.DefaultBool("push::call_friends_only", true),
	}

	if err := push.InitPushManager(config); err != nil {
		logs.Error("[Push] 推送服务初始化失败: %v", err)
		// 不 panic，继续运行但禁用推送
		push.InitPushManager(&push.PushConfig{Enabled: false})
	}
}
