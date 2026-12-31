// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"fmt"
	"testing"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/social"

	"github.com/beego/beego/v2/server/web"
)

// 群管理：禁言、移除的权限。环境要求同 key_controller_test.go。

// setupManageTest 甲是群主，乙、丙是普通成员
func setupManageTest(t *testing.T) *syncTestEnv {
	t.Helper()
	e := setupInviteTest(t)
	for _, uid := range []int64{syncBob, syncCarol} {
		sessionExec(t, e.o, `INSERT INTO group_members (group_id, user_id, role, joined_at) VALUES (?, ?, 'member', NOW())`, syncGroup, uid)
	}
	cfg := *web.BConfig
	cfg.CopyRequestBody = true
	h := web.NewControllerRegisterWithCfg(&cfg)
	g := &GroupController{}
	for path, m := range map[string]string{
		"/groups/update-role": "post:UpdateMemberRole",
		"/groups/mute-member": "post:MuteMember", "/groups/unmute-member": "post:UnmuteMember",
		"/groups/remove-member": "post:RemoveMember", "/groups/leave": "post:LeaveGroup",
		"/groups/messages/send": "post:SendGroupMessage", "/groups/info": "get:GetGroup", "/groups/members": "get:GetGroupMembers",
	} {
		h.Add("/api/v1"+path, g, web.WithRouterMethods(g, m))
	}
	e.h = h
	return e
}

func (e *syncTestEnv) setRole(t *testing.T, uid int64, role social.MemberRole) {
	t.Helper()
	sessionExec(t, e.o, `UPDATE group_members SET role = ? WHERE group_id = ? AND user_id = ?`, role, syncGroup, uid)
}

func target(uid int64) string { return fmt.Sprintf(`{"group_id":%d,"user_id":%d}`, syncGroup, uid) }

func mute(uid, minutes int64) string {
	return fmt.Sprintf(`{"group_id":%d,"user_id":%d,"duration_minutes":%d}`, syncGroup, uid, minutes)
}

func TestMuteMember_TakesEffectAndLifts(t *testing.T) {
	e := setupManageTest(t)
	send := func() int64 {
		return e.post(t, syncBob, "/groups/messages/send", fmt.Sprintf(`{"group_id":%d,"message_type":1,"ciphertext":"YQ=="}`, syncGroup)).Code
	}
	// 时长缺失、为 0 或超范围时不能假装成功
	for _, body := range []string{fmt.Sprintf(`{"group_id":%d,"user_id":%d,"duration":3600}`, syncGroup, syncBob),
		mute(syncBob, -1), mute(syncBob, dto.MaxMuteMinutes+1)} {
		if r := e.post(t, syncAlice, "/groups/mute-member", body); r.Code != conf.PARAMS_ERROR {
			t.Errorf("%s: code=%d", body, r.Code)
		}
	}
	if code := send(); code != conf.SUCCESS {
		t.Fatalf("没被禁言应能发消息: %d", code)
	}
	for _, minutes := range []int64{60, dto.MaxMuteMinutes} {
		if r := e.post(t, syncAlice, "/groups/mute-member", mute(syncBob, minutes)); r.Code != conf.SUCCESS {
			t.Fatalf("禁言 %d 分钟: %+v", minutes, r)
		}
		if code := send(); code != conf.FORBIDDEN {
			t.Errorf("禁言 %d 分钟后发消息: code=%d", minutes, code)
		}
		if r := e.post(t, syncAlice, "/groups/unmute-member", target(syncBob)); r.Code != conf.SUCCESS {
			t.Fatalf("解禁: %+v", r)
		}
		if code := send(); code != conf.SUCCESS {
			t.Errorf("解禁后发消息: code=%d", code)
		}
	}
}

func TestManageMember_Permissions(t *testing.T) {
	e := setupManageTest(t)
	const stranger = int64(1)
	for _, tc := range []struct {
		what         string
		bob, carol   social.MemberRole
		actor, onWho int64
		want         int64
	}{
		{"普通成员管普通成员", "member", "member", syncBob, syncCarol, conf.FORBIDDEN},
		{"管理员管普通成员", "admin", "member", syncBob, syncCarol, conf.SUCCESS},
		{"管理员管管理员", "admin", "admin", syncBob, syncCarol, conf.FORBIDDEN},
		{"管理员管群主", "admin", "member", syncBob, syncAlice, conf.FORBIDDEN},
		{"管理员管自己", "admin", "member", syncBob, syncBob, conf.FORBIDDEN},
		{"群主管管理员", "member", "admin", syncAlice, syncCarol, conf.SUCCESS},
		{"群主管自己", "member", "member", syncAlice, syncAlice, conf.FORBIDDEN},
		{"群主管不在群里的人", "member", "member", syncAlice, stranger, conf.GROUP_MEMBER_NOT_FOUND},
	} {
		e.setRole(t, syncBob, tc.bob)
		e.setRole(t, syncCarol, tc.carol)
		for path, body := range map[string]string{"/groups/mute-member": mute(tc.onWho, 5), "/groups/unmute-member": target(tc.onWho)} {
			if r := e.post(t, tc.actor, path, body); r.Code != tc.want {
				t.Errorf("%s %s: code=%d msg=%s", tc.what, path, r.Code, r.Msg)
			}
		}
		if tc.want != conf.SUCCESS {
			if r := e.post(t, tc.actor, "/groups/remove-member", target(tc.onWho)); r.Code != tc.want {
				t.Errorf("%s 移除: code=%d msg=%s", tc.what, r.Code, r.Msg)
			}
			e.wantMembers(t, tc.what, 3)
		}
	}
	e.setRole(t, syncBob, "admin")
	if r := e.post(t, syncBob, "/groups/remove-member", target(syncCarol)); r.Code != conf.SUCCESS {
		t.Errorf("管理员移除普通成员: %+v", r)
	}
	e.wantMembers(t, "移除后", 2)
}
