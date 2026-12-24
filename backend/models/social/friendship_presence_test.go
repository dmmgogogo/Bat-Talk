// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package social

import "testing"

// 集成测试：好友列表 is_online 的可见范围（需真实 MySQL，TEST_MYSQL_DSN，未设置则跳过）。
// 口径必须和 Hub.notifyOnlineStatus 的扇出一致：对方那一侧与我为 accepted，
// 我才收得到对方的上下线事件，也才该拿到对方的在线快照。
//
//	TEST_MYSQL_DSN='root@tcp(127.0.0.1:3307)/social_it_test?charset=utf8mb4&parseTime=true&loc=Local' \
//	  go test ./models/social/ -run TestGetUserIDsAcceptingFriend

func makeFriends(t *testing.T, a, b int64) {
	t.Helper()
	if _, _, err := SendFriendRequest(a, b, ""); err != nil {
		t.Fatalf("发送好友请求失败: %d→%d err=%v", a, b, err)
	}
	if _, err := AcceptFriendRequest(b, a); err != nil {
		t.Fatalf("接受好友请求失败: %d←%d err=%v", b, a, err)
	}
}

func TestGetUserIDsAcceptingFriend(t *testing.T) {
	setupFriendshipTestDB(t)

	const me = int64(10)
	const (
		mutual    = int64(11) // 互为好友
		blockedMe = int64(12) // 对方拉黑了我：我这一侧仍是 accepted，对方那一侧是 blocked
		iBlocked  = int64(13) // 我拉黑了对方：对方那一侧仍是 accepted，对方的事件照样推给我
		deleted   = int64(14) // 已删除（双向 deleted）
		pending   = int64(15) // 我发出请求、对方还没接受
		notAsked  = int64(16) // 互为好友，但不在本次查询的 ids 里
		stranger  = int64(99) // 没有任何关系
	)
	for _, f := range []int64{mutual, blockedMe, iBlocked, deleted, notAsked} {
		makeFriends(t, me, f)
	}
	if err := BlockFriend(blockedMe, me); err != nil {
		t.Fatalf("对方拉黑我失败: %v", err)
	}
	if err := BlockFriend(me, iBlocked); err != nil {
		t.Fatalf("我拉黑对方失败: %v", err)
	}
	if err := DeleteFriend(me, deleted); err != nil {
		t.Fatalf("删除好友失败: %v", err)
	}
	if _, _, err := SendFriendRequest(me, pending, ""); err != nil {
		t.Fatalf("发送好友请求失败: %v", err)
	}

	got, err := GetUserIDsAcceptingFriend(me, []int64{mutual, blockedMe, iBlocked, deleted, pending, stranger})
	if err != nil {
		t.Fatalf("查询失败: %v", err)
	}
	want := map[int64]bool{mutual: true, iBlocked: true}
	if len(got) != len(want) {
		t.Fatalf("可见范围不对: got %v, want %v", got, want)
	}
	for id := range want {
		if !got[id] {
			t.Fatalf("可见范围不对: got %v, want %v", got, want)
		}
	}

	empty, err := GetUserIDsAcceptingFriend(me, nil)
	if err != nil || len(empty) != 0 {
		t.Fatalf("空入参应返回空集合: got %v, err=%v", empty, err)
	}
}
