package social

import (
	"context"
	"errors"
	"time"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
)

// ErrFriendRequestNotAcceptable 表示好友请求不可接受：
// 记录不存在、状态非 pending，或当前用户不是被请求方（发起方不能接受自己发的请求）。
var ErrFriendRequestNotAcceptable = errors.New("好友请求不存在或无权接受")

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

// SendFriendRequest 发送好友请求
func SendFriendRequest(userID, friendID int64, message string) (*Friendship, error) {
	o := orm.NewOrm()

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
				// 同时更新反向记录
				if _, err := txOrm.QueryTable(new(Friendship)).
					Filter("user_id", friendID).
					Filter("friend_id", userID).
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
				return nil, txErr
			}

			return existing, nil
		}
		logs.Warn("[Friendship] 好友关系已存在: user=%d, friend=%d, status=%s", userID, friendID, existing.Status)
		return existing, nil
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
		return nil, txErr
	}

	logs.Info("[Friendship] 好友请求已发送: user=%d → friend=%d", userID, friendID)
	return friendship1, nil
}

// AcceptFriendRequest 接受好友请求。
// userID 为当前登录用户（应为被请求方），friendID 为发起方。
// 越权校验：必须存在 (user_id=userID, friend_id=friendID, status=pending) 且当前用户不是发起方，
// 否则拒绝（防止发起方自我批准、或对非 pending 关系重复置为 accepted）。
func AcceptFriendRequest(userID, friendID int64) error {
	o := orm.NewOrm()

	// 校验当前用户是被请求方且请求处于 pending
	record := &Friendship{}
	err := o.QueryTable(new(Friendship)).
		Filter("user_id", userID).
		Filter("friend_id", friendID).
		One(record)
	if err == orm.ErrNoRows {
		return ErrFriendRequestNotAcceptable
	}
	if err != nil {
		logs.Error("[Friendship] 查询好友请求失败: error=%v", err)
		return err
	}
	if record.Status == FriendshipAccepted && record.InitiatorID != userID {
		// 已是好友且当前用户为接收方：幂等成功（双击/网络重试后重复接受），不报错
		return nil
	}
	if record.Status != FriendshipPending || record.InitiatorID == userID {
		// 非 pending（如被拒/拉黑），或发起方尝试接受自己发的请求 → 拒绝
		return ErrFriendRequestNotAcceptable
	}

	// 更新双方状态为 accepted
	_, err = o.QueryTable(new(Friendship)).
		Filter("user_id", userID).
		Filter("friend_id", friendID).
		Update(orm.Params{
			"status": FriendshipAccepted,
		})

	if err != nil {
		logs.Error("[Friendship] 接受好友请求失败: error=%v", err)
		return err
	}

	_, err = o.QueryTable(new(Friendship)).
		Filter("user_id", friendID).
		Filter("friend_id", userID).
		Update(orm.Params{
			"status": FriendshipAccepted,
		})

	if err != nil {
		logs.Error("[Friendship] 更新反向好友状态失败: error=%v", err)
		return err
	}

	logs.Info("[Friendship] 好友请求已接受: user=%d ↔ friend=%d", userID, friendID)
	return nil
}

// RejectFriendRequest 拒绝好友请求
func RejectFriendRequest(userID, friendID int64) error {
	o := orm.NewOrm()

	// 更新双方状态为 rejected（保留记录，方便双方查看）
	_, err := o.QueryTable(new(Friendship)).
		Filter("user_id", userID).
		Filter("friend_id", friendID).
		Update(orm.Params{
			"status": FriendshipRejected,
		})

	if err != nil {
		logs.Error("[Friendship] 拒绝好友请求失败: error=%v", err)
		return err
	}

	_, err = o.QueryTable(new(Friendship)).
		Filter("user_id", friendID).
		Filter("friend_id", userID).
		Update(orm.Params{
			"status": FriendshipRejected,
		})

	if err != nil {
		logs.Error("[Friendship] 更新反向拒绝状态失败: error=%v", err)
	}

	logs.Info("[Friendship] 好友请求已拒绝: user=%d → friend=%d", userID, friendID)
	return nil
}

// DeleteFriend 删除好友
func DeleteFriend(userID, friendID int64) error {
	o := orm.NewOrm()

	// 更新双方状态为 deleted
	_, err := o.QueryTable(new(Friendship)).
		Filter("user_id", userID).
		Filter("friend_id", friendID).
		Update(orm.Params{
			"status": FriendshipDeleted,
		})

	if err != nil {
		logs.Error("[Friendship] 删除好友失败: error=%v", err)
		return err
	}

	_, err = o.QueryTable(new(Friendship)).
		Filter("user_id", friendID).
		Filter("friend_id", userID).
		Update(orm.Params{
			"status": FriendshipDeleted,
		})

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
		return false
	}
	return n > 0
}

// UnblockFriend 取消屏蔽好友
func UnblockFriend(userID, friendID int64) error {
	o := orm.NewOrm()

	_, err := o.QueryTable(new(Friendship)).
		Filter("user_id", userID).
		Filter("friend_id", friendID).
		Update(orm.Params{
			"status": FriendshipAccepted,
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
