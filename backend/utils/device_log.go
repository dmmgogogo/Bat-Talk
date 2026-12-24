// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package utils

// ShortDeviceID 日志里的设备号只留前 8 位，够区分一个账号的几台设备。旧版共用的 default-device 原样返回。
func ShortDeviceID(id string) string {
	if id == DefaultDeviceID || len(id) <= 8 {
		return id
	}
	return id[:8]
}
