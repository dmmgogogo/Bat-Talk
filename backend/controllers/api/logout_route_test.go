// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"slices"
	"testing"

	"secure-chat/conf"
)

// TestLogoutPathIsNotAuthGated 钉住 /auth/logout 刻意不进鉴权链这个决定。
//
// 一旦有人把它从 conf.NonLoginPathsBackend 里删掉，BaseController.Prepare() 会先跑
// ValidateTokenFully，于是：
//  1. access token 过期（30 天）而 refresh token 还活着（180 天）时请求直接被判 2201，
//     到不了 Logout()，那个唯一还有效的 refresh token 永远作废不掉；
//  2. 第二次登出必然失败——第一次已经把 token 拉黑，Prepare() 认它是黑名单 token；
//  3. 客户端拿到 2201 会触发拦截器"自动续期 + 跳登录页"，和 AuthService.logout()
//     自己的清理和导航撞车。
//
// 不鉴权不会放大权限：Logout() 只作废请求方自己带上来、且签名校验通过的 token。
func TestLogoutPathIsNotAuthGated(t *testing.T) {
	// 与 BaseController.Prepare() 的判断方式保持一致（按 URL.Path 全串比对）
	const logoutPath = "/api/v1/auth/logout"

	if !slices.Contains(conf.NonLoginPathsBackend, logoutPath) {
		t.Fatalf("%s 必须在 conf.NonLoginPathsBackend 里，否则过期 token 和重复登出都作废不掉凭据", logoutPath)
	}
}

// TestAuthGatedPathsStayGated 反向守卫：登出放行不能顺手把需要登录的接口也放进去。
// 这几条一旦进了白名单就是未鉴权可调，属于越权。
func TestAuthGatedPathsStayGated(t *testing.T) {
	for _, path := range []string{
		"/api/v1/auth/password", // 改密码
		"/api/v1/auth/profile",  // 个人资料
		"/api/v1/auth/account",  // 注销账号
		"/api/v1/messages/send", // 发消息
	} {
		if slices.Contains(conf.NonLoginPathsBackend, path) {
			t.Errorf("%s 不该出现在免登录白名单里（未鉴权可调 = 越权）", path)
		}
	}
}
