// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package social

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
)

// ErrFriendRequestNotAcceptable 表示好友请求不可接受：
// 记录不存在、状态非 pending，或当前用户不是被请求方（发起方不能接受自己发的请求）。
var ErrFriendRequestNotAcceptable = errors.New("好友请求不存在或无权接受")

// ErrFriendRequestNotRejectable 没有可拒绝的好友请求：不存在、不是 pending，或发起方想拒绝自己发出的请求
var ErrFriendRequestNotRejectable = errors.New("好友请求不存在或无权拒绝")

// ErrBlockedByTarget 对方已屏蔽当前用户，不能向对方发好友请求
var ErrBlockedByTarget = errors.New("对方已屏蔽你")

// FriendshipStatus 好友状态
type FriendshipStatus string

const (
	FriendshipPending  FriendshipStatus = "pending"  // 待确认
	FriendshipAccepted FriendshipStatus = "accepted" // 已接受
	FriendshipRejected FriendshipStatus = "rejected" // 已拒绝
	FriendshipBlocked  FriendshipStatus = "blocked"  // 已屏蔽
	FriendshipDeleted  FriendshipStatus = "deleted"  // 已删除
)

// Friendship 好友关系模型
type Friendship struct {
	ID          int64            `orm:"pk;auto;column(id)" json:"id"`
	UserID      int64            `orm:"column(user_id);index" json:"user_id"`
	FriendID    int64            `orm:"column(friend_id);index" json:"friend_id"`
	Status      FriendshipStatus `orm:"column(status);size(20);index" json:"status"`
	InitiatorID int64            `orm:"column(initiator_id)" json:"initiator_id"`
	Message     string           `orm:"column(message);type(text);null" json:"message,omitempty"`
	CreatedAt   time.Time        `orm:"column(created_at);auto_now_add;type(datetime)" json:"created_at"`
	UpdatedAt   time.Time        `orm:"column(updated_at);auto_now;type(datetime)" json:"updated_at"`
}

// TableName 返回表名
func (f *Friendship) TableName() string {
	return "friendships"
}

func init() {
	orm.RegisterModel(new(Friendship))
}

// ==========================================
// 业务方法
// ==========================================

// SendFriendRequest 发送好友请求。
// 返回值 created 表示这次调用是否真的建立（或重新发起）了一条请求：
// 关系已存在而没有任何改动时为 false，调用方据此不再通知对方，避免重复调用反复推通知。
func SendFriendRequest(userID, friendID int64, message string) (*Friendship, bool, error) {
	o := orm.NewOrm()

	// 对方已屏蔽我：不建请求、不改任何一行，调用方据此不发通知。
	// 不拦的话，被屏蔽的人可以靠反复发请求给屏蔽方推通知，
	// 下面"重新发送请求"那条分支还会把对方的屏蔽行改回 pending，等于替对方解除了屏蔽。
	if IsBlocked(friendID, userID) {
		return nil, false, ErrBlockedByTarget
	}

	// 检查是否已存在好友关系
	existing := &Friendship{}
	err := o.QueryTable(new(Friendship)).
		Filter("user_id", userID).
		Filter("friend_id", friendID).
		One(existing)

	if err == nil {
		// 已存在，检查状态
		if existing.Status == FriendshipDeleted || existing.Status == FriendshipRejected {
			// 重新发送请求（已删除或已拒绝的情况）：正反两条更新用事务包裹，
			// 任一失败整体回滚，避免单向更新成功留下半残关系（反向错误不再吞）
			existing.Status = FriendshipPending
			existing.InitiatorID = userID
			existing.Message = message

			txErr := o.DoTx(func(ctx context.Context, txOrm orm.TxOrmer) error {
				if _, err := txOrm.Update(existing); err != nil {
					logs.Error("[Friendship] 更新好友请求失败: error=%v", err)
					return err
				}
				// 同时更新反向记录（对方的屏蔽行只能由对方自己改，见 DeleteFriend 的说明）
				if _, err := txOrm.QueryTable(new(Friendship)).
					Filter("user_id", friendID).
					Filter("friend_id", userID).
					Exclude("status", FriendshipBlocked).
					Update(orm.Params{
						"status":       FriendshipPending,
						"initiator_id": userID,
						"message":      message,
					}); err != nil {
					logs.Error("[Friendship] 更新反向好友请求失败: error=%v", err)
					return err
				}
				return nil
			})
			if txErr != nil {
				return nil, false, txErr
			}

			return existing, true, nil
		}
		logs.Warn("[Friendship] 好友关系已存在: user=%d, friend=%d, status=%s", userID, friendID, existing.Status)
		return existing, false, nil
	}

	// 创建双向好友关系（一方为 pending，另一方也为 pending）
	friendship1 := &Friendship{
		UserID:      userID,
		FriendID:    friendID,
		Status:      FriendshipPending,
		InitiatorID: userID,
		Message:     message,
	}

	friendship2 := &Friendship{
		UserID:      friendID,
		FriendID:    userID,
		Status:      FriendshipPending,
		InitiatorID: userID,
		Message:     message,
	}

	// 双向两条 insert 用事务包裹：任一失败整体回滚，避免只写入单向的半残关系
	txErr := o.DoTx(func(ctx context.Context, txOrm orm.TxOrmer) error {
		if _, err := txOrm.Insert(friendship1); err != nil {
			logs.Error("[Friendship] 创建好友请求失败: error=%v", err)
			return err
		}
		if _, err := txOrm.Insert(friendship2); err != nil {
			logs.Error("[Friendship] 创建反向好友请求失败: error=%v", err)
			return err
		}
		return nil
	})
	if txErr != nil {
		return nil, false, txErr
	}

	logs.Info("[Friendship] 好友请求已发送: user=%d → friend=%d", userID, friendID)
	return friendship1, true, nil
}

// AcceptFriendRequest 接受好友请求。
// userID 为当前登录用户（应为被请求方），friendID 为发起方。
// 越权校验：必须存在 (user_id=userID, friend_id=friendID, status=pending) 且当前用户不是发起方，
// 否则拒绝（防止发起方自我批准、或对非 pending 关系重复置为 accepted）。
//
// 返回值 changed 表示这次调用是否真的把请求从 pending 改成了 accepted。
// 调用方只在 changed 为 true 时通知对方，重复接受（双击/网络重试）幂等成功但不再通知。
func AcceptFriendRequest(userID, friendID int64) (bool, error) {
	o := orm.NewOrm()

	// 校验当前用户是被请求方且请求处于 pending
	record := &Friendship{}
	err := o.QueryTable(new(Friendship)).
		Filter("user_id", userID).
		Filter("friend_id", friendID).
		One(record)
	if err == orm.ErrNoRows {
		return false, ErrFriendRequestNotAcceptable
	}
	if err != nil {
		logs.Error("[Friendship] 查询好友请求失败: error=%v", err)
		return false, err
	}
	if record.Status == FriendshipAccepted && record.InitiatorID != userID {
		// 已是好友且当前用户为接收方：幂等成功（双击/网络重试后重复接受），不报错
		return false, nil
	}
	if record.Status != FriendshipPending || record.InitiatorID == userID {
		// 非 pending（如被拒/拉黑），或发起方尝试接受自己发的请求 → 拒绝
		return false, ErrFriendRequestNotAcceptable
	}

	changed, err := transitionPendingRequest(o, userID, friendID, FriendshipAccepted)
	if err != nil {
		logs.Error("[Friendship] 接受好友请求失败: error=%v", err)
		return false, err
	}
	if changed {
		logs.Info("[Friendship] 好友请求已接受: user=%d ↔ friend=%d", userID, friendID)
	}
	return changed, nil
}

// RejectFriendRequest 拒绝好友请求。
// userID 为当前登录用户（应为被请求方），friendID 为发起方。
// 只有"对方发给我、且仍是 pending"的请求能拒绝，其余一律返回 ErrFriendRequestNotRejectable：
// 不校验的话，这个接口能把任意状态的关系（包括对方对我的屏蔽）改成 rejected。
//
// 返回值 changed 表示这次调用是否真的把请求从 pending 改成了 rejected。
// 调用方只在 changed 为 true 时通知对方，重复拒绝（双击/网络重试）幂等成功但不再通知。
func RejectFriendRequest(userID, friendID int64) (bool, error) {
	o := orm.NewOrm()

	record := &Friendship{}
	err := o.QueryTable(new(Friendship)).
		Filter("user_id", userID).
		Filter("friend_id", friendID).
		One(record)
	if err == orm.ErrNoRows {
		return false, ErrFriendRequestNotRejectable
	}
	if err != nil {
		logs.Error("[Friendship] 查询好友请求失败: error=%v", err)
		return false, err
	}
	if record.Status == FriendshipRejected && record.InitiatorID != userID {
		return false, nil
	}
	if record.Status != FriendshipPending || record.InitiatorID == userID {
		return false, ErrFriendRequestNotRejectable
	}

	// 双方都改成 rejected（保留记录，方便双方查看）
	changed, err := transitionPendingRequest(o, userID, friendID, FriendshipRejected)
	if err != nil {
		logs.Error("[Friendship] 拒绝好友请求失败: error=%v", err)
		return false, err
	}
	if changed {
		logs.Info("[Friendship] 好友请求已拒绝: user=%d → friend=%d", userID, friendID)
	}
	return changed, nil
}

// transitionPendingRequest 把一条仍是 pending 的好友请求改成 to（accepted / rejected），接受和拒绝共用。
// userID 是被请求方，friendID 是发起方。两条更新在一个事务里，任一失败整体回滚：
// 只改成一侧的话，重试会命中调用方的幂等分支直接返回，对方那一行就永远停在 pending。
//
// 两条都只改仍是 pending 的行：
//   - 自己这一行已经不是 pending（并发的重复请求、或另一台设备先点了接受 / 拒绝）时什么都不改，
//     返回 false，调用方据此不重复通知，也不会覆盖刚定下来的结果；
//   - 对方那一行若是 blocked（对方发出请求后又把我屏蔽了）保持不动，见 DeleteFriend 的说明。
func transitionPendingRequest(o orm.Ormer, userID, friendID int64, to FriendshipStatus) (bool, error) {
	changed := false
	txErr := o.DoTx(func(ctx context.Context, txOrm orm.TxOrmer) error {
		num, err := txOrm.QueryTable(new(Friendship)).
			Filter("user_id", userID).
			Filter("friend_id", friendID).
			Filter("status", FriendshipPending).
			Update(orm.Params{
				"status": to,
			})
		if err != nil {
			return err
		}
		if num == 0 {
			return nil
		}
		changed = true

		_, err = txOrm.QueryTable(new(Friendship)).
			Filter("user_id", friendID).
			Filter("friend_id", userID).
			Filter("status", FriendshipPending).
			Update(orm.Params{
				"status": to,
			})
		return err
	})
	if txErr != nil {
		return false, txErr
	}
	return changed, nil
}

// DeleteFriend 删除好友
func DeleteFriend(userID, friendID int64) error {
	o := orm.NewOrm()

	// 更新双方状态为 deleted。两条更新用事务包裹，任一失败整体回滚，
	// 避免只删了一侧：自己这边已删除，对方的好友列表里却还留着。
	txErr := o.DoTx(func(ctx context.Context, txOrm orm.TxOrmer) error {
		if _, err := txOrm.QueryTable(new(Friendship)).
			Filter("user_id", userID).
			Filter("friend_id", friendID).
			Update(orm.Params{
				"status": FriendshipDeleted,
			}); err != nil {
			return err
		}

		// 对方那一行若是 blocked 就不动：屏蔽是对方单方面的设置，只能由对方自己解除。
		// 改写它的话，被屏蔽的人删一次好友就把对方的屏蔽抹掉了，之后又能给对方发消息。
		// 发请求、接受、拒绝这几处更新对方那一行时同理。
		_, err := txOrm.QueryTable(new(Friendship)).
			Filter("user_id", friendID).
			Filter("friend_id", userID).
			Exclude("status", FriendshipBlocked).
			Update(orm.Params{
				"status": FriendshipDeleted,
			})
		return err
	})
	if txErr != nil {
		logs.Error("[Friendship] 删除好友失败: error=%v", txErr)
		return txErr
	}

	logs.Info("[Friendship] 好友已删除: user=%d ✗ friend=%d", userID, friendID)
	return nil
}

// BlockFriend 屏蔽好友
func BlockFriend(userID, friendID int64) error {
	o := orm.NewOrm()

	_, err := o.QueryTable(new(Friendship)).
		Filter("user_id", userID).
		Filter("friend_id", friendID).
		Update(orm.Params{
			"status": FriendshipBlocked,
		})

	if err != nil {
		logs.Error("[Friendship] 屏蔽好友失败: error=%v", err)
		return err
	}

	logs.Info("[Friendship] 好友已屏蔽: user=%d ⊗ friend=%d", userID, friendID)
	return nil
}

// IsBlocked 是否已屏蔽：userID 是否将 friendID 设为屏蔽
func IsBlocked(userID, friendID int64) bool {
	o := orm.NewOrm()
	n, err := o.QueryTable(new(Friendship)).
		Filter("user_id", userID).
		Filter("friend_id", friendID).
		Filter("status", FriendshipBlocked).
		Count()
	if err != nil {
		// 查询失败按"未屏蔽"放行（与消息通道一贯的口径一致），但必须留日志：这期间屏蔽是失效的
		logs.Error("[Friendship] 查询屏蔽状态失败，按未屏蔽放行: user=%d friend=%d error=%v", userID, friendID, err)
		return false
	}
	return n > 0
}

// UnblockFriend 取消屏蔽好友。
// 只对自己这一行处于 blocked 时生效，并还原到屏蔽前的关系，而不是一律置为 accepted：
// 否则只要和对方有过任何关系行（比如刚发出一条还没被接受的请求），调一次本接口
// 就能把自己这一侧变成"已是好友"。
// 屏蔽前的关系从对方那一行读：两行在非屏蔽状态下总是成对变化。
// 对方那一行是 deleted / blocked、或根本没有时，无从证明双方曾是好友，按最保守的 deleted 处理：
// 对方也屏蔽着我时若默认还原成 accepted，双方各自"屏蔽再取消"一轮，就能在没人接受过请求的情况下变成好友。
// 代价是互相屏蔽的好友都取消屏蔽后要重新加一次。
func UnblockFriend(userID, friendID int64) error {
	o := orm.NewOrm()

	restored := FriendshipDeleted
	peer := &Friendship{}
	err := o.QueryTable(new(Friendship)).
		Filter("user_id", friendID).
		Filter("friend_id", userID).
		One(peer)
	if err != nil && err != orm.ErrNoRows {
		logs.Error("[Friendship] 查询对方一侧的好友关系失败: error=%v", err)
		return err
	}
	if err == nil {
		switch peer.Status {
		case FriendshipAccepted, FriendshipPending, FriendshipRejected:
			restored = peer.Status
		}
	}

	_, err = o.QueryTable(new(Friendship)).
		Filter("user_id", userID).
		Filter("friend_id", friendID).
		Filter("status", FriendshipBlocked).
		Update(orm.Params{
			"status": restored,
		})

	if err != nil {
		logs.Error("[Friendship] 取消屏蔽失败: error=%v", err)
		return err
	}

	logs.Info("[Friendship] 好友已取消屏蔽: user=%d ✓ friend=%d", userID, friendID)
	return nil
}

// GetFriendList 获取好友列表
func GetFriendList(userID int64, status FriendshipStatus) ([]*Friendship, error) {
	o := orm.NewOrm()

	var friendships []*Friendship
	qs := o.QueryTable(new(Friendship)).
		Filter("user_id", userID)

	if status != "" {
		qs = qs.Filter("status", status)
	}

	_, err := qs.OrderBy("-updated_at").All(&friendships)
	if err != nil {
		logs.Error("[Friendship] 获取好友列表失败: error=%v", err)
		return nil, err
	}

	return friendships, nil
}

// GetPendingRequests 获取好友请求列表（包含自己发出的和收到的、pending 和 rejected 状态）
func GetPendingRequests(userID int64) ([]*Friendship, error) {
	o := orm.NewOrm()

	var requests []*Friendship
	_, err := o.QueryTable(new(Friendship)).
		Filter("user_id", userID).
		Filter("status__in", FriendshipPending, FriendshipRejected).
		OrderBy("-created_at").
		All(&requests)

	if err != nil {
		logs.Error("[Friendship] 获取好友请求失败: error=%v", err)
		return nil, err
	}

	logs.Info("[Friendship] 获取好友请求: userID=%d, count=%d", userID, len(requests))
	return requests, nil
}

// IsFriend 检查是否是好友
func IsFriend(userID, friendID int64) bool {
	o := orm.NewOrm()

	count, err := o.QueryTable(new(Friendship)).
		Filter("user_id", userID).
		Filter("friend_id", friendID).
		Filter("status", FriendshipAccepted).
		Count()

	if err != nil {
		logs.Error("[Friendship] 检查好友关系失败: error=%v", err)
		return false
	}

	return count > 0
}

// GetInvitableFriends 返回 userIDs 中可以被 inviterID 邀请进群的人：双方的行都是 accepted
// （屏蔽、删除都会改掉这个状态），且对方没有注销（注销不清理好友关系）。查询出错由调用方拒绝，不放行。
func GetInvitableFriends(inviterID int64, userIDs []int64) (map[int64]bool, error) {
	result := make(map[int64]bool, len(userIDs))
	if len(userIDs) == 0 {
		return result, nil
	}

	placeholders := strings.TrimSuffix(strings.Repeat("?,", len(userIDs)), ",")
	args := []interface{}{inviterID, FriendshipAccepted, FriendshipAccepted}
	for _, id := range userIDs {
		args = append(args, id)
	}
	var ids []int64
	_, err := orm.NewOrm().Raw(
		"SELECT f.friend_id FROM friendships f "+
			"JOIN friendships r ON r.user_id = f.friend_id AND r.friend_id = f.user_id "+
			"JOIN users u ON u.id = f.friend_id AND u.deleted_at IS NULL "+
			"WHERE f.user_id = ? AND f.status = ? AND r.status = ? AND f.friend_id IN ("+placeholders+")", args...,
	).QueryRows(&ids)
	if err != nil {
		logs.Error("[Friendship] 查询可邀请的好友失败: user=%d error=%v", inviterID, err)
		return nil, err
	}
	for _, id := range ids {
		result[id] = true
	}
	return result, nil
}

// GetUserIDsAcceptingFriend 返回 userIDs 中「自己那一侧与 friendID 的关系为 accepted」的用户集合。
// 上下线事件按上下线那个人自己的 accepted 好友扇出（Hub.notifyOnlineStatus），
// 好友列表的 is_online 要用同一口径：对方拉黑或删除了你之后，你收不到对方后续的上下线事件，
// 这时再给你一份在线快照，展示会一直停在快照那一刻。
func GetUserIDsAcceptingFriend(friendID int64, userIDs []int64) (map[int64]bool, error) {
	result := make(map[int64]bool, len(userIDs))
	if len(userIDs) == 0 {
		return result, nil
	}

	var rows []*Friendship
	_, err := orm.NewOrm().QueryTable(new(Friendship)).
		Filter("user_id__in", userIDs).
		Filter("friend_id", friendID).
		Filter("status", FriendshipAccepted).
		All(&rows, "UserID")
	if err != nil {
		logs.Error("[Friendship] 查询对方一侧的好友关系失败: friend=%d error=%v", friendID, err)
		return nil, err
	}

	for _, r := range rows {
		result[r.UserID] = true
	}
	return result, nil
}

// GetFriendshipStatus 获取好友关系状态
func GetFriendshipStatus(userID, friendID int64) (FriendshipStatus, error) {
	o := orm.NewOrm()

	friendship := &Friendship{}
	err := o.QueryTable(new(Friendship)).
		Filter("user_id", userID).
		Filter("friend_id", friendID).
		One(friendship)

	if err == orm.ErrNoRows {
		return "", nil
	}

	if err != nil {
		logs.Error("[Friendship] 获取好友状态失败: error=%v", err)
		return "", err
	}

	return friendship.Status, nil
}

// GetUserByUsername 通过用户名查找用户（返回用户ID）
func GetUserByUsername(username string) (*struct{ ID int64 }, error) {
	o := orm.NewOrm()

	var userID int64
	err := o.Raw("SELECT id FROM users WHERE username = ?", username).QueryRow(&userID)

	if err == orm.ErrNoRows {
		logs.Info("[Friendship] 用户不存在: username=%s", username)
		return nil, err
	}

	if err != nil {
		logs.Error("[Friendship] 查询用户失败: username=%s, error=%v", username, err)
		return nil, err
	}

	return &struct{ ID int64 }{ID: userID}, nil
}

// GetUsernameByID 通过用户ID查找用户名
func GetUsernameByID(userID int64) (string, error) {
	o := orm.NewOrm()

	var username string
	err := o.Raw("SELECT username FROM users WHERE id = ?", userID).QueryRow(&username)

	if err == orm.ErrNoRows {
		logs.Info("[Friendship] 用户不存在: userID=%d", userID)
		return "", err
	}

	if err != nil {
		logs.Error("[Friendship] 查询用户名失败: userID=%d, error=%v", userID, err)
		return "", err
	}

	return username, nil
}
