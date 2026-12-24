// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"net/http"
	"testing"
)

// TestClientAddr 给名单用的取法：同机转来的请求头缺一个、对不上，都不能当成来自本机
func TestClientAddr(t *testing.T) {
	const proxy = "127.0.0.1:1000"
	for _, c := range []struct {
		name, peer string
		real, xff  []string
		want       string // 空表示不可信
	}{
		{"一致", proxy, []string{"203.0.113.7"}, []string{"203.0.113.7"}, "203.0.113.7"},
		{"客户端自带的在前面", proxy, []string{"203.0.113.7"}, []string{"1.1.1.1, 203.0.113.7"}, "203.0.113.7"},
		{"分成两行", proxy, []string{"203.0.113.7"}, []string{"1.1.1.1", "203.0.113.7"}, "203.0.113.7"},
		{"IPv6 本机转来", "[::1]:1000", []string{"2001:db8::1"}, []string{"2001:db8::1"}, "2001:db8::1"},
		{"直接连接不看请求头", "9.9.9.9:1000", []string{"203.0.113.7"}, []string{"203.0.113.7"}, "9.9.9.9"},
		{"都没有", proxy, nil, nil, ""},
		{"只有 X-Real-IP", proxy, []string{"203.0.113.7"}, nil, ""},
		{"只有 X-Forwarded-For", proxy, nil, []string{"203.0.113.7"}, ""},
		{"不一致", proxy, []string{"203.0.113.7"}, []string{"9.9.9.9"}, ""},
		{"第一段一致、最后一段不同", proxy, []string{"203.0.113.7"}, []string{"203.0.113.7, 9.9.9.9"}, ""},
		{"最后一段为空", proxy, []string{"203.0.113.7"}, []string{"203.0.113.7,"}, ""},
		{"X-Real-IP 有两个", proxy, []string{"203.0.113.7", "9.9.9.9"}, []string{"203.0.113.7"}, ""},
		{"不是地址", proxy, []string{"abc"}, []string{"abc"}, ""},
		{"连接地址不对", "abc", []string{"203.0.113.7"}, []string{"203.0.113.7"}, ""},
	} {
		r := &http.Request{RemoteAddr: c.peer, Header: http.Header{"X-Real-Ip": c.real, "X-Forwarded-For": c.xff}}
		got, ok := ClientAddr(r)
		if ok != (c.want != "") || (ok && got.String() != c.want) {
			t.Errorf("%s: got %v %v, want %q", c.name, got, ok, c.want)
		}
	}
}
