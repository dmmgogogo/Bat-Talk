// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// Package jsonx 是 encoding/json 的两个简写。
package jsonx

import "encoding/json"

// ParseE 把 JSON 文本解析到 v。
func ParseE(data string, v any) error {
	return json.Unmarshal([]byte(data), v)
}

// String 把 v 转成 JSON 文本，只用于日志；转不了时返回空串。
func String(v any) string {
	b, err := json.Marshal(v)
	if err != nil {
		return ""
	}
	return string(b)
}
