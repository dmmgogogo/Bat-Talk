// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package social

import (
	"testing"

	"github.com/beego/beego/v2/client/orm"
)

// 集成测试：屏蔽是单方面的设置，只能由屏蔽方自己解除；拒绝 / 取消屏蔽要校验当前状态。
// 需真实 MySQL（TEST_MYSQL_DSN，未设置则跳过），复用 friendship_accept_test.go 的建表夹具。

func seedFriendship(t *testing.T, o orm.Ormer, userID, friendID int64, status FriendshipStatus, initiatorID int64) {
	t.Helper()
	_, err := o.Raw(
		"INSERT INTO friendships (user_id, friend_id, status, initiator_id, message, created_at, updated_at) VALUES (?, ?, ?, ?, '', NOW(), NOW())",
		userID, friendID, string(status), initiatorID,
	).Exec()
	if err != nil {
		t.Fatalf("预埋好友关系失败: user=%d friend=%d err=%v", userID, friendID, err)
	}
}

// TestDeleteFriend_KeepsPeerBlock 被屏蔽的人删除好友，不能把对方的屏蔽抹掉。
func TestDeleteFriend_KeepsPeerBlock(t *testing.T) {
	o := setupFriendshipTestDB(t)
	const blocked, blocker = int64(1), int64(2)

	seedFriendship(t, o, blocked, blocker, FriendshipAccepted, blocked)
	seedFriendship(t, o, blocker, blocked, FriendshipBlocked, blocked)

	if err := DeleteFriend(blocked, blocker); err != nil {
		t.Fatalf("DeleteFriend 失败: %v", err)
	}
	if s := statusOf(t, o, blocked, blocker); s != FriendshipDeleted {
		t.Fatalf("删除方自己那一行应为 deleted, got %s", s)
	}
	if s := statusOf(t, o, blocker, blocked); s != FriendshipBlocked {
		t.Fatalf("对方的屏蔽行不应被改写, got %s", s)
	}
	if !IsBlocked(blocker, blocked) {
		t.Fatal("删除好友后对方的屏蔽必须仍然生效")
	}

	// 对照：没有屏蔽时，删除好友照常把双方都置为 deleted
	const a, b = int64(11), int64(12)
	seedFriendship(t, o, a, b, FriendshipAccepted, a)
	seedFriendship(t, o, b, a, FriendshipAccepted, a)
	if err := DeleteFriend(a, b); err != nil {
		t.Fatalf("DeleteFriend 失败: %v", err)
	}
	if s := statusOf(t, o, b, a); s != FriendshipDeleted {
		t.Fatalf("没有屏蔽时对方那一行应为 deleted, got %s", s)
	}
}

// TestRejectFriendRequest_Preconditions 只有"对方发给我、且仍是 pending"的请求能拒绝。
func TestRejectFriendRequest_Preconditions(t *testing.T) {
	o := setupFriendshipTestDB(t)
	const initiator, recipient = int64(1), int64(2)

	// 没有任何关系行
	if changed, err := RejectFriendRequest(recipient, initiator); err != ErrFriendRequestNotRejectable || changed {
		t.Fatalf("不存在的请求应返回 ErrFriendRequestNotRejectable, got changed=%v err=%v", changed, err)
	}

	if _, _, err := SendFriendRequest(initiator, recipient, "hi"); err != nil {
		t.Fatalf("发送好友请求失败: %v", err)
	}

	// 发起方不能拒绝自己发的请求
	if changed, err := RejectFriendRequest(initiator, recipient); err != ErrFriendRequestNotRejectable || changed {
		t.Fatalf("发起方拒绝自己的请求应被拒, got changed=%v err=%v", changed, err)
	}
	if s := statusOf(t, o, recipient, initiator); s != FriendshipPending {
		t.Fatalf("越权拒绝后状态不应改变, got %s", s)
	}

	// 被请求方拒绝：双方都变 rejected，changed 为 true
	if changed, err := RejectFriendRequest(recipient, initiator); err != nil || !changed {
		t.Fatalf("被请求方拒绝应成功且 changed=true, got changed=%v err=%v", changed, err)
	}
	if s := statusOf(t, o, recipient, initiator); s != FriendshipRejected {
		t.Fatalf("拒绝后自己那一行应为 rejected, got %s", s)
	}
	if s := statusOf(t, o, initiator, recipient); s != FriendshipRejected {
		t.Fatalf("拒绝后对方那一行应为 rejected, got %s", s)
	}

	// 重复拒绝：幂等成功，但 changed 为 false（调用方据此不再通知）
	if changed, err := RejectFriendRequest(recipient, initiator); err != nil || changed {
		t.Fatalf("重复拒绝应幂等成功且 changed=false, got changed=%v err=%v", changed, err)
	}

	// 已是好友：不能用拒绝接口把关系改掉
	const a, b = int64(11), int64(12)
	seedFriendship(t, o, a, b, FriendshipAccepted, a)
	seedFriendship(t, o, b, a, FriendshipAccepted, a)
	if changed, err := RejectFriendRequest(b, a); err != ErrFriendRequestNotRejectable || changed {
		t.Fatalf("已是好友时拒绝应被拒, got changed=%v err=%v", changed, err)
	}
	if s := statusOf(t, o, a, b); s != FriendshipAccepted {
		t.Fatalf("已是好友的关系不应被拒绝接口改写, got %s", s)
	}

	// 被屏蔽的人不能靠拒绝接口抹掉对方的屏蔽
	const blocked, blocker = int64(21), int64(22)
	seedFriendship(t, o, blocked, blocker, FriendshipAccepted, blocked)
	seedFriendship(t, o, blocker, blocked, FriendshipBlocked, blocked)
	if changed, err := RejectFriendRequest(blocked, blocker); err != ErrFriendRequestNotRejectable || changed {
		t.Fatalf("被屏蔽方调拒绝应被拒, got changed=%v err=%v", changed, err)
	}
	if s := statusOf(t, o, blocker, blocked); s != FriendshipBlocked {
		t.Fatalf("对方的屏蔽行不应被改写, got %s", s)
	}
}

// TestRejectFriendRequest_KeepsInitiatorBlock 发起方发完请求又把我屏蔽了：我拒绝请求时不改写对方的屏蔽行。
func TestRejectFriendRequest_KeepsInitiatorBlock(t *testing.T) {
	o := setupFriendshipTestDB(t)
	const initiator, recipient = int64(1), int64(2)

	seedFriendship(t, o, initiator, recipient, FriendshipBlocked, initiator)
	seedFriendship(t, o, recipient, initiator, FriendshipPending, initiator)

	if changed, err := RejectFriendRequest(recipient, initiator); err != nil || !changed {
		t.Fatalf("拒绝应成功且 changed=true, got changed=%v err=%v", changed, err)
	}
	if s := statusOf(t, o, recipient, initiator); s != FriendshipRejected {
		t.Fatalf("自己那一行应为 rejected, got %s", s)
	}
	if s := statusOf(t, o, initiator, recipient); s != FriendshipBlocked {
		t.Fatalf("对方的屏蔽行不应被改写, got %s", s)
	}
}

// TestSendFriendRequest_BlockedByTarget 对方已屏蔽我时不能发好友请求，也不改任何一行。
func TestSendFriendRequest_BlockedByTarget(t *testing.T) {
	o := setupFriendshipTestDB(t)
	const blocked, blocker = int64(1), int64(2)

	// 删除好友之后再重新发请求：原实现的"重新发送"分支会把对方的屏蔽行改回 pending
	seedFriendship(t, o, blocked, blocker, FriendshipDeleted, blocked)
	seedFriendship(t, o, blocker, blocked, FriendshipBlocked, blocked)

	if fr, created, err := SendFriendRequest(blocked, blocker, "hi"); err != ErrBlockedByTarget || fr != nil || created {
		t.Fatalf("对方已屏蔽时应返回 ErrBlockedByTarget, got fr=%+v created=%v err=%v", fr, created, err)
	}
	if s := statusOf(t, o, blocked, blocker); s != FriendshipDeleted {
		t.Fatalf("被拒后自己那一行不应改变, got %s", s)
	}
	if s := statusOf(t, o, blocker, blocked); s != FriendshipBlocked {
		t.Fatalf("对方的屏蔽行不应被改写, got %s", s)
	}

	// 对照：双方都是 deleted（没有屏蔽）时，重新发请求照常把双方置为 pending
	const a, b = int64(11), int64(12)
	seedFriendship(t, o, a, b, FriendshipDeleted, a)
	seedFriendship(t, o, b, a, FriendshipDeleted, a)
	if _, created, err := SendFriendRequest(a, b, "hi"); err != nil || !created {
		t.Fatalf("没有屏蔽时重新发请求应成功且 created=true, got created=%v err=%v", created, err)
	}
	if s := statusOf(t, o, b, a); s != FriendshipPending {
		t.Fatalf("没有屏蔽时对方那一行应为 pending, got %s", s)
	}
}

// TestAcceptFriendRequest_KeepsInitiatorBlock 发起方发完请求又把我屏蔽了：我接受请求时不改写对方的屏蔽行。
func TestAcceptFriendRequest_KeepsInitiatorBlock(t *testing.T) {
	o := setupFriendshipTestDB(t)
	const initiator, recipient = int64(1), int64(2)

	seedFriendship(t, o, initiator, recipient, FriendshipBlocked, initiator)
	seedFriendship(t, o, recipient, initiator, FriendshipPending, initiator)

	if changed, err := AcceptFriendRequest(recipient, initiator); err != nil || !changed {
		t.Fatalf("接受应成功且 changed=true, got changed=%v err=%v", changed, err)
	}
	if s := statusOf(t, o, recipient, initiator); s != FriendshipAccepted {
		t.Fatalf("自己那一行应为 accepted, got %s", s)
	}
	if s := statusOf(t, o, initiator, recipient); s != FriendshipBlocked {
		t.Fatalf("对方的屏蔽行不应被改写, got %s", s)
	}
}

// TestUnblockFriend_RestoresPreviousRelation 取消屏蔽只对 blocked 生效，并还原到屏蔽前的关系。
func TestUnblockFriend_RestoresPreviousRelation(t *testing.T) {
	cases := []struct {
		name       string
		mine, peer FriendshipStatus
		want       FriendshipStatus
	}{
		{"好友之间屏蔽后取消", FriendshipBlocked, FriendshipAccepted, FriendshipAccepted},
		// 对方也屏蔽着我：无从得知屏蔽前的关系，按最保守的 deleted 处理（见下面互相屏蔽的用例）
		{"对方也屏蔽了我", FriendshipBlocked, FriendshipBlocked, FriendshipDeleted},
		{"请求还没接受时屏蔽后取消", FriendshipBlocked, FriendshipPending, FriendshipPending},
		{"屏蔽期间被对方删除", FriendshipBlocked, FriendshipDeleted, FriendshipDeleted},
		{"屏蔽前请求已被拒绝", FriendshipBlocked, FriendshipRejected, FriendshipRejected},
		{"没屏蔽过：pending 不能变成好友", FriendshipPending, FriendshipPending, FriendshipPending},
		{"没屏蔽过：deleted 不能变成好友", FriendshipDeleted, FriendshipDeleted, FriendshipDeleted},
		// 下面两条自己没屏蔽过对方、而对方屏蔽着自己：对方那一行是 blocked，"还原"会算出 accepted，
		// 只有"当前必须是 blocked"这道校验能挡住。
		{"没屏蔽过：已删除且被对方屏蔽，不能变成好友", FriendshipDeleted, FriendshipBlocked, FriendshipDeleted},
		{"没屏蔽过：请求未接受且被对方屏蔽，不能变成好友", FriendshipPending, FriendshipBlocked, FriendshipPending},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			o := setupFriendshipTestDB(t)
			const me, other = int64(1), int64(2)
			seedFriendship(t, o, me, other, tc.mine, other)
			seedFriendship(t, o, other, me, tc.peer, other)

			if err := UnblockFriend(me, other); err != nil {
				t.Fatalf("UnblockFriend 失败: %v", err)
			}
			if s := statusOf(t, o, me, other); s != tc.want {
				t.Fatalf("自己那一行应为 %s, got %s", tc.want, s)
			}
			if s := statusOf(t, o, other, me); s != tc.peer {
				t.Fatalf("对方那一行不应改变, 应为 %s, got %s", tc.peer, s)
			}
		})
	}
}

// TestUnblockFriend_MutualBlockCannotCreateFriendship 一条没人接受过的请求，
// 不能靠双方各自"屏蔽再取消"变成好友。
func TestUnblockFriend_MutualBlockCannotCreateFriendship(t *testing.T) {
	o := setupFriendshipTestDB(t)
	const a, b = int64(1), int64(2)

	if _, _, err := SendFriendRequest(a, b, "hi"); err != nil {
		t.Fatalf("发送好友请求失败: %v", err)
	}
	for _, step := range []struct {
		name string
		fn   func() error
	}{
		{"b 屏蔽 a", func() error { return BlockFriend(b, a) }},
		{"a 屏蔽 b", func() error { return BlockFriend(a, b) }},
		{"a 取消屏蔽", func() error { return UnblockFriend(a, b) }},
		{"b 取消屏蔽", func() error { return UnblockFriend(b, a) }},
	} {
		if err := step.fn(); err != nil {
			t.Fatalf("%s 失败: %v", step.name, err)
		}
	}

	if s := statusOf(t, o, a, b); s == FriendshipAccepted {
		t.Fatalf("a 一侧不应变成 accepted, got %s", s)
	}
	if s := statusOf(t, o, b, a); s == FriendshipAccepted {
		t.Fatalf("b 一侧不应变成 accepted（b 从未接受过请求）, got %s", s)
	}
	if IsFriend(a, b) || IsFriend(b, a) {
		t.Fatal("双方不应成为好友")
	}
}

// TestAcceptFriendRequest_ChangedOnlyOnce 接受只在第一次返回 changed=true，重复接受幂等成功但 changed=false。
func TestAcceptFriendRequest_ChangedOnlyOnce(t *testing.T) {
	setupFriendshipTestDB(t)
	const initiator, recipient = int64(1), int64(2)

	if _, _, err := SendFriendRequest(initiator, recipient, "hi"); err != nil {
		t.Fatalf("发送好友请求失败: %v", err)
	}
	if changed, err := AcceptFriendRequest(recipient, initiator); err != nil || !changed {
		t.Fatalf("第一次接受应 changed=true, got changed=%v err=%v", changed, err)
	}
	if changed, err := AcceptFriendRequest(recipient, initiator); err != nil || changed {
		t.Fatalf("重复接受应幂等成功且 changed=false, got changed=%v err=%v", changed, err)
	}
}

// TestSendFriendRequest_CreatedFlag 只有真的建立或重新发起请求时 created 才为 true。
func TestSendFriendRequest_CreatedFlag(t *testing.T) {
	setupFriendshipTestDB(t)
	const a, b = int64(1), int64(2)

	if _, created, err := SendFriendRequest(a, b, "hi"); err != nil || !created {
		t.Fatalf("首次发请求应 created=true, got created=%v err=%v", created, err)
	}
	if _, created, err := SendFriendRequest(a, b, "hi"); err != nil || created {
		t.Fatalf("请求仍是 pending 时重复发送应 created=false, got created=%v err=%v", created, err)
	}
	if _, err := RejectFriendRequest(b, a); err != nil {
		t.Fatalf("拒绝失败: %v", err)
	}
	if _, created, err := SendFriendRequest(a, b, "hi"); err != nil || !created {
		t.Fatalf("被拒后重新发请求应 created=true, got created=%v err=%v", created, err)
	}
	if _, err := AcceptFriendRequest(b, a); err != nil {
		t.Fatalf("接受失败: %v", err)
	}
	if _, created, err := SendFriendRequest(a, b, "hi"); err != nil || created {
		t.Fatalf("已是好友时发请求应 created=false, got created=%v err=%v", created, err)
	}
}

// TestTransitionPendingRequest_OnlyFromPending 自己这一行已经不是 pending 时什么都不改
// （并发的另一个请求已经把这条请求处理掉了），返回 changed=false。
func TestTransitionPendingRequest_OnlyFromPending(t *testing.T) {
	o := setupFriendshipTestDB(t)
	const initiator, recipient = int64(1), int64(2)

	// 模拟"另一台设备刚点了接受"：自己这一行已是 accepted，对方那一行还没来得及读到
	seedFriendship(t, o, recipient, initiator, FriendshipAccepted, initiator)
	seedFriendship(t, o, initiator, recipient, FriendshipPending, initiator)

	changed, err := transitionPendingRequest(o, recipient, initiator, FriendshipRejected)
	if err != nil || changed {
		t.Fatalf("自己这一行不是 pending 时应 changed=false, got changed=%v err=%v", changed, err)
	}
	if s := statusOf(t, o, recipient, initiator); s != FriendshipAccepted {
		t.Fatalf("自己这一行不应被改写, got %s", s)
	}
	if s := statusOf(t, o, initiator, recipient); s != FriendshipPending {
		t.Fatalf("对方那一行不应被改写, got %s", s)
	}
}
