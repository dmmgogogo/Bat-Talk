// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package websocket

import (
	"secure-chat/services/push"
	"secure-chat/utils"
)

// 全局 Hub 实例
var globalHub *Hub

// InitWebSocketHub 初始化全局 WebSocket Hub
func InitWebSocketHub(pushManager *push.Manager) {
	config := DefaultConfig()
	offlineQueue := NewOfflineQueue(config.OfflineExpiration)

	globalHub = NewHub(config, pushManager, offlineQueue)

	// 启动 Hub
	utils.SafeGoResident("Hub.Run", globalHub.Run)
}

// GetHub 获取全局 Hub
func GetHub() *Hub {
	return globalHub
}

// ShutdownHub 关闭全局 Hub
func ShutdownHub() {
	if globalHub != nil {
		globalHub.Shutdown()
	}
}
