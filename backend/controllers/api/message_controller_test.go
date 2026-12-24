// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import "testing"

// TestPrivateMessagePushPreview 私聊推送摘要必须按客户端的类型常量取文案
// （frontend/lib/config/app_config.dart：1 文本、2 图片、3 视频、4 文件、5 语音、6 群系统消息、7 贴纸、10 通话），
// 错位时发文件对方推送会显示「[语音]」，发视频显示「[文件]」。
func TestPrivateMessagePushPreview(t *testing.T) {
	cases := []struct {
		name        string
		messageType int
		want        string
	}{
		{"文本", 1, "发送了一条消息"},
		{"图片", 2, "[图片]"},
		{"视频", 3, "[视频]"},
		{"文件", 4, "[文件]"},
		{"语音", 5, "[语音]"},
		{"群系统消息", 6, "发送了一条消息"},
		{"贴纸", 7, "[贴纸]"},
		{"通话记录", 10, "发送了一条消息"},
		{"未知类型", 99, "发送了一条消息"},
	}
	for _, tc := range cases {
		if got := privateMessagePushPreview(tc.messageType); got != tc.want {
			t.Errorf("%s(type=%d) = %q, want %q", tc.name, tc.messageType, got, tc.want)
		}
	}
}
