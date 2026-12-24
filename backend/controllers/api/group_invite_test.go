// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"secure-chat/conf"
	"secure-chat/models/social"

	"github.com/beego/beego/v2/server/web"
)

// 进群只有「群成员邀请自己的好友」一条路。环境要求同 key_controller_test.go。

// setupInviteTest 甲是群主，乙、丙不在群里；三人之间没有好友关系。群 1 是公开群，留有旧邀请码
func setupInviteTest(t *testing.T) *syncTestEnv {
	t.Helper()
	e := setupSyncTest(t)
	for _, stmt := range []string{
		"DROP TABLE IF EXISTS `groups`",
		"CREATE TABLE `groups` (id BIGINT PRIMARY KEY AUTO_INCREMENT, group_name VARCHAR(100) NOT NULL, description TEXT, avatar VARCHAR(500), " +
			"owner_id BIGINT NOT NULL, max_members INT NOT NULL DEFAULT 500, is_private TINYINT(1) NOT NULL DEFAULT 0, invite_code VARCHAR(50) UNIQUE, " +
			"settings TEXT, created_at DATETIME NOT NULL, updated_at DATETIME NOT NULL) ENGINE=InnoDB",
		"DROP TABLE IF EXISTS friendships",
		`CREATE TABLE friendships (id BIGINT PRIMARY KEY AUTO_INCREMENT, user_id BIGINT NOT NULL, friend_id BIGINT NOT NULL, status VARCHAR(20) NOT NULL,
			initiator_id BIGINT NOT NULL, message TEXT, created_at DATETIME NOT NULL, updated_at DATETIME NOT NULL) ENGINE=InnoDB`,
	} {
		sessionExec(t, e.o, stmt)
	}
	sessionExec(t, e.o, "INSERT INTO `groups` (id, group_name, owner_id, is_private, invite_code, created_at, updated_at) VALUES (?, 'G', ?, 0, 'OLDCODE1', NOW(), NOW())",
		syncGroup, syncAlice)
	sessionExec(t, e.o, `DELETE FROM group_members WHERE user_id <> ?`, syncAlice)

	cfg := *web.BConfig
	cfg.CopyRequestBody = true
	h := web.NewControllerRegisterWithCfg(&cfg)
	g := &GroupController{}
	for path, m := range map[string]string{"/groups/join": "post:JoinGroup", "/groups/invite": "post:InviteMember",
		"/groups/create": "post:CreateGroup", "/groups/info": "get:GetGroup", "/groups/list": "get:GetUserGroups"} {
		h.Add("/api/v1"+path, g, web.WithRouterMethods(g, m))
	}
	e.h = h
	return e
}

func (e *syncTestEnv) post(t *testing.T, uid int64, path, body string) keyTestResp {
	t.Helper()
	return doKeyTestRequest(t, e.h, httptest.NewRequest(http.MethodPost, "/api/v1"+path, strings.NewReader(body)), e.token(t, uid))
}

func (e *syncTestEnv) invite(t *testing.T, uid int64, ids ...int64) keyTestResp {
	t.Helper()
	return e.post(t, uid, "/groups/invite", fmt.Sprintf(`{"group_id":%d,"user_ids":[%s]}`, syncGroup,
		strings.Trim(strings.ReplaceAll(fmt.Sprint(ids), " ", ","), "[]")))
}

func (e *syncTestEnv) relate(t *testing.T, a, b int64, ab, ba social.FriendshipStatus) {
	t.Helper()
	sessionExec(t, e.o, `DELETE FROM friendships WHERE (user_id = ? AND friend_id = ?) OR (user_id = ? AND friend_id = ?)`, a, b, b, a)
	sessionExec(t, e.o, `INSERT INTO friendships (user_id, friend_id, status, initiator_id, created_at, updated_at) VALUES (?, ?, ?, ?, NOW(), NOW()), (?, ?, ?, ?, NOW(), NOW())`,
		a, b, ab, a, b, a, ba, a)
}

func (e *syncTestEnv) wantMembers(t *testing.T, what string, want int) {
	t.Helper()
	var n int
	if err := e.o.Raw("SELECT COUNT(*) FROM group_members WHERE group_id = ?", syncGroup).QueryRow(&n); err != nil {
		t.Fatal(err)
	}
	if n != want {
		t.Errorf("%s：群里有 %d 行成员，应为 %d", what, n, want)
	}
}

func TestJoinGroup_AlwaysRejected(t *testing.T) {
	e := setupInviteTest(t)
	for _, body := range []string{`{"group_id":1}`, `{"invite_code":"OLDCODE1"}`, `{"group_id":1,"invite_code":"OLDCODE1"}`, ``} {
		r := e.post(t, syncBob, "/groups/join", body)
		if r.Code != conf.GROUP_PERMISSION_DENIED || !strings.Contains(r.Msg, "请让群成员邀请你进群") {
			t.Errorf("join %s: code=%d msg=%s", body, r.Code, r.Msg)
		}
		e.wantMembers(t, "join "+body, 1)
	}
}

func TestInviteMember_OnlyMutualFriends(t *testing.T) {
	e := setupInviteTest(t)
	const acc = social.FriendshipAccepted
	reject := func(what string, uid, want int64, ids ...int64) string {
		t.Helper()
		r := e.invite(t, uid, ids...)
		if r.Code != want {
			t.Errorf("%s: code=%d msg=%s，应为 %d", what, r.Code, r.Msg, want)
		}
		e.wantMembers(t, what, 1)
		return r.Msg
	}

	e.relate(t, syncBob, syncCarol, acc, acc)
	reject("邀请人不是群成员", syncBob, conf.FORBIDDEN, syncCarol)
	reject("自己邀请自己", syncBob, conf.FORBIDDEN, syncBob)
	if msg := reject("没有好友关系", syncAlice, conf.GROUP_PERMISSION_DENIED, syncBob); strings.Contains(msg, "u990402") {
		t.Errorf("不能透露陌生人的名字: %s", msg)
	}
	reject("不存在的用户", syncAlice, conf.GROUP_PERMISSION_DENIED, 1)
	for _, s := range []social.FriendshipStatus{social.FriendshipPending, social.FriendshipRejected, social.FriendshipBlocked, social.FriendshipDeleted} {
		e.relate(t, syncAlice, syncBob, s, acc)
		reject("我这侧 "+string(s), syncAlice, conf.GROUP_PERMISSION_DENIED, syncBob)
		e.relate(t, syncAlice, syncBob, acc, s)
		if msg := reject("对方那侧 "+string(s), syncAlice, conf.GROUP_PERMISSION_DENIED, syncBob); !strings.Contains(msg, "u990402") {
			t.Errorf("应说明是谁不能邀请: %s", msg)
		}
	}
	e.relate(t, syncAlice, syncCarol, acc, acc)
	reject("一人不符合就整单拒绝", syncAlice, conf.GROUP_PERMISSION_DENIED, syncCarol, syncBob)

	e.relate(t, syncAlice, syncBob, acc, acc)
	sessionExec(t, e.o, `UPDATE users SET deleted_at = NOW() WHERE id = ?`, syncBob)
	reject("已注销", syncAlice, conf.GROUP_PERMISSION_DENIED, syncBob)
	sessionExec(t, e.o, `UPDATE users SET deleted_at = NULL WHERE id = ?`, syncBob)

	if r := e.invite(t, syncAlice, syncBob, syncBob); r.Code != conf.SUCCESS || r.Data["success_count"] != float64(1) {
		t.Fatalf("邀请好友应成功: %+v", r)
	}
	e.wantMembers(t, "邀请好友", 2)
	// 已在群里的人不再看好友关系，重试照样成功
	e.relate(t, syncAlice, syncBob, social.FriendshipDeleted, social.FriendshipDeleted)
	if r := e.invite(t, syncAlice, syncBob, syncCarol); r.Code != conf.SUCCESS || r.Data["success_count"] != float64(1) {
		t.Fatalf("已在群里的人应跳过: %+v", r)
	}
	e.wantMembers(t, "重复邀请", 3)
}

func TestInviteMember_Full(t *testing.T) {
	e := setupInviteTest(t)
	for _, uid := range []int64{syncBob, syncCarol} {
		e.relate(t, syncAlice, uid, social.FriendshipAccepted, social.FriendshipAccepted)
	}
	rows := make([]string, 0, social.GroupMaxMembers-2)
	for i := 0; i < social.GroupMaxMembers-2; i++ {
		rows = append(rows, fmt.Sprintf("(%d, %d, NOW())", syncGroup, i+1))
	}
	sessionExec(t, e.o, "INSERT INTO group_members (group_id, user_id, joined_at) VALUES "+strings.Join(rows, ","))
	if r := e.invite(t, syncAlice, syncBob, syncCarol); r.Code != conf.GROUP_FULL {
		t.Errorf("只剩一个名额邀请两人: %+v", r)
	}
	e.wantMembers(t, "放不下", social.GroupMaxMembers-1)
	if r := e.invite(t, syncAlice, syncBob); r.Code != conf.SUCCESS {
		t.Errorf("最后一个名额应能用: %+v", r)
	}
	e.wantMembers(t, "加满", social.GroupMaxMembers)
}

// TestGroupResponses_NoInviteCode 老群库里还有邀请码，任何接口都不能再返回
func TestGroupResponses_NoInviteCode(t *testing.T) {
	e := setupInviteTest(t)
	for i := 0; i < 2; i++ {
		if r := e.post(t, syncAlice, "/groups/create", `{"group_name":"新群"}`); r.Code != conf.SUCCESS || strings.Contains(fmt.Sprint(r.Data), "invite_code") {
			t.Fatalf("第 %d 次建群: %+v", i+1, r)
		}
	}
	for _, path := range []string{"/groups/list", "/groups/info?group_id=1"} {
		r := e.get(t, syncAlice, path)
		if s := fmt.Sprint(r.Data); strings.Contains(s, "invite_code") || !strings.Contains(s, "group_name") {
			t.Errorf("%s: %s", path, s)
		}
	}
}

// TestInviteMessages_Localized 提示跟随客户端语言
func TestInviteMessages_Localized(t *testing.T) {
	e := setupInviteTest(t)
	e.relate(t, syncAlice, syncBob, social.FriendshipAccepted, social.FriendshipDeleted)
	send := func(lang, path string, uid int64, body string) keyTestResp {
		req := httptest.NewRequest(http.MethodPost, "/api/v1"+path, strings.NewReader(body))
		req.Header.Set("Accept-Language", lang)
		return doKeyTestRequest(t, e.h, req, e.token(t, uid))
	}
	invite := func(id int64) string { return fmt.Sprintf(`{"group_id":%d,"user_ids":[%d]}`, syncGroup, id) }
	for lang, want := range map[string][5]string{
		"zh-CN": {"请让群成员邀请你进群", "请去掉：u990402", "只能邀请互为好友的人进群", "你不是群成员", "群成员最多 500 人，还能加 0 人"},
		"en-US": {"Ask a group member", "Please remove: u990402", "mutual friends.", "Only group members", "up to 500 members. You can add 0 more"},
		"ja-JP": {"招待してもらってください", "外してください：u990402", "友だちの相手だけです", "メンバーだけ", "最大 500 人です。あと 0 人"},
	} {
		got := []keyTestResp{
			send(lang, "/groups/join", syncBob, `{}`),
			send(lang, "/groups/invite", syncAlice, invite(syncBob)),
			send(lang, "/groups/invite", syncAlice, invite(syncCarol)),
			send(lang, "/groups/invite", syncBob, invite(syncCarol)),
		}
		e.relate(t, syncAlice, syncCarol, social.FriendshipAccepted, social.FriendshipAccepted)
		rows := make([]string, 0, social.GroupMaxMembers-1)
		for i := 1; i < social.GroupMaxMembers; i++ {
			rows = append(rows, fmt.Sprintf("(%d, %d, NOW())", syncGroup, i))
		}
		sessionExec(t, e.o, "INSERT INTO group_members (group_id, user_id, joined_at) VALUES "+strings.Join(rows, ","))
		got = append(got, send(lang, "/groups/invite", syncAlice, invite(syncCarol)))
		sessionExec(t, e.o, `DELETE FROM group_members WHERE user_id <> ?`, syncAlice)
		sessionExec(t, e.o, `DELETE FROM friendships WHERE user_id = ? OR friend_id = ?`, syncCarol, syncCarol)
		for i, r := range got {
			if !strings.Contains(r.Msg, want[i]) {
				t.Errorf("%s 第 %d 条: code=%d msg=%s", lang, i+1, r.Code, r.Msg)
			}
		}
	}
}
