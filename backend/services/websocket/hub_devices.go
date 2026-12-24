// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package websocket

import (
	"time"

	"github.com/beego/beego/v2/core/logs"

	"secure-chat/utils"
)

// 按设备收发的三个 Hub 方法，规格见 docs/multi-device-implementation.md 2.3、3.2、3.4。

// 多设备新增的消息类型
const (
	MessageTypeSelfSync             MessageType = "self_sync"              // 通知同账号的其他设备去拉数据，只带 id
	MessageTypeCallHandledElsewhere MessageType = "call_handled_elsewhere" // 来电已在其他设备处理，或已超时
	MessageTypeDeviceRemoved        MessageType = "device_removed"         // 本设备已被移除，随后断开连接
)

// SendToUserExcept 把 msg 发给 userID 的全部在线设备，设备号等于 exceptDeviceID 的除外（传空串表示不排除）。
// 返回实际投递的连接数。没有其他设备在线返回 0 和 nil。不入离线队列，不发推送。
// 旧版客户端的设备号都是 default-device，排除它会把该用户的旧版连接都排除。
func (h *Hub) SendToUserExcept(userID int64, exceptDeviceID string, msg *WebSocketMessage) (int, error) {
	sent := 0
	for _, c := range h.snapshotDevices(userID) {
		if exceptDeviceID != "" && c.deviceID == exceptDeviceID {
			continue
		}
		if c.Send(msg) {
			sent++
		}
	}
	return sent, nil
}

// DisconnectDevice 给 userID 名下设备号为 deviceID 的连接发 device_removed，再断开。
// 返回被断开的连接数，设备不在线返回 0 和 nil。它正在进行的通话由服务器替它结束。要在移除设备的事务提交、会话版本缓存删除之后调用，
// 否则设备能用旧 token 立刻重连。
func (h *Hub) DisconnectDevice(userID int64, deviceID string) (int, error) {
	count := 0
	for _, c := range h.snapshotDevices(userID) {
		if c.deviceID != deviceID {
			continue
		}
		// 连接表条目由 ReadPump 退出后的正常注销删除，同 DisconnectUser
		if c.revoke(&WebSocketMessage{
			Type:      MessageTypeDeviceRemoved,
			ToUserID:  userID,
			Timestamp: time.Now().UnixMilli(),
		}) {
			count++
		}
	}
	// 设备当时不在线也要做，它不能再重连了
	h.endRevokedCalls(userID, func(id string) bool { return id == deviceID })
	h.declineForRevoked(userID, deviceID)
	if count > 0 {
		logs.Info("[WebSocket Hub] 已断开被移除的设备: user=%d, device=%s", userID, utils.ShortDeviceID(deviceID))
	}
	return count, nil
}

// OnlineDeviceIDs 返回 userID 当前在线的设备号，顺序不定；旧版连接是 default-device。
// 没有设备在线返回空切片和 nil。
func (h *Hub) OnlineDeviceIDs(userID int64) ([]string, error) {
	ids := []string{}
	for _, c := range h.snapshotDevices(userID) {
		if c.isOpen() {
			ids = append(ids, c.deviceID)
		}
	}
	return ids, nil
}
