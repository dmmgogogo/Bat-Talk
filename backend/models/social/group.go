package social

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"strings"
	"time"

	syncevent "secure-chat/models/sync"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
)

// MemberRole 成员角色
type MemberRole string

const (
	RoleOwner  MemberRole = "owner"  // 群主
	RoleAdmin  MemberRole = "admin"  // 管理员
	RoleMember MemberRole = "member" // 普通成员
)

// Group 群组模型
type Group struct {
	ID          int64     `orm:"pk;auto;column(id)" json:"id"`
	GroupName   string    `orm:"column(group_name);size(100)" json:"group_name"`
	Description string    `orm:"column(description);type(text);null" json:"description,omitempty"`
	Avatar      string    `orm:"column(avatar);size(500);null" json:"avatar,omitempty"`
	OwnerID     int64     `orm:"column(owner_id);index" json:"owner_id"`
	MaxMembers  int       `orm:"column(max_members);default(500)" json:"max_members"`
	IsPrivate   bool      `orm:"column(is_private);default(false)" json:"is_private"`
	InviteCode  string    `orm:"column(invite_code);size(50);null;unique" json:"invite_code,omitempty"`
	Settings    string    `orm:"column(settings);type(jsonb);null" json:"settings,omitempty"`
	CreatedAt   time.Time `orm:"column(created_at);auto_now_add;type(datetime)" json:"created_at"`
	UpdatedAt   time.Time `orm:"column(updated_at);auto_now;type(datetime)" json:"updated_at"`
}

// TableName 返回表名
func (g *Group) TableName() string {
	return "groups"
}

// GroupMember 群组成员模型
type GroupMember struct {
	ID         int64      `orm:"pk;auto;column(id)" json:"id"`
	GroupID    int64      `orm:"column(group_id);index" json:"group_id"`
	UserID     int64      `orm:"column(user_id);index" json:"user_id"`
	Role       MemberRole `orm:"column(role);size(20)" json:"role"`
	Nickname   string     `orm:"column(nickname);size(100);null" json:"nickname,omitempty"`
	JoinedAt   time.Time  `orm:"column(joined_at);auto_now_add;type(datetime)" json:"joined_at"`
	MutedUntil *time.Time `orm:"column(muted_until);null;type(datetime)" json:"muted_until,omitempty"`
	IsBanned   bool       `orm:"column(is_banned);default(false)" json:"is_banned"`
}

// TableName 返回表名
func (gm *GroupMember) TableName() string {
	return "group_members"
}

// GroupEncryptedKey 群组加密密钥分发记录
// 存储每个成员收到的 ECDH 加密后的群组对称密钥（AES-256）
type GroupEncryptedKey struct {
	ID                int64     `orm:"pk;auto;column(id)" json:"id"`
	GroupID           int64     `orm:"column(group_id);index" json:"group_id"`
	UserID            int64     `orm:"column(user_id);index" json:"user_id"`
	EncryptedKey      string    `orm:"column(encrypted_key);type(text)" json:"encrypted_key"`
	DistributorUserID int64     `orm:"column(distributor_user_id)" json:"distributor_user_id"`
	KeyVersion        int       `orm:"column(key_version);default(1)" json:"key_version"`
	CreatedAt         time.Time `orm:"column(created_at);auto_now_add;type(datetime)" json:"created_at"`
}

func (gek *GroupEncryptedKey) TableName() string {
	return "group_encrypted_keys"
}

func init() {
	orm.RegisterModel(new(Group), new(GroupMember), new(GroupEncryptedKey))
}

// ==========================================
// 辅助函数
// ==========================================

// randomCode 生成 8 位大小写字母+数字随机字符串（不检查唯一性）
func randomCode() string {
	const charset = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
	code := make([]byte, 8)
	randomBytes := make([]byte, 8)
	rand.Read(randomBytes)
	for i := 0; i < 8; i++ {
		code[i] = charset[int(randomBytes[i])%len(charset)]
	}
	return string(code)
}

// generateInviteCode 生成全局唯一的 8 位随机邀请码（查库去重，最多重试 10 次）
func generateInviteCode() string {
	o := orm.NewOrm()
	for i := 0; i < 10; i++ {
		code := randomCode()
		count, err := o.QueryTable(new(Group)).Filter("invite_code", code).Count()
		if err != nil || count == 0 {
			return code
		}
		logs.Warn("[Group] 邀请码冲突，重试: code=%s, attempt=%d", code, i+1)
	}
	// 极端情况：10 次都冲突，返回最后一次生成的（数据库 unique 约束兜底）
	return randomCode()
}

// GetGroupMemberCount 获取群组成员数量
func GetGroupMemberCount(groupID int64) int {
	o := orm.NewOrm()
	count, err := o.QueryTable(new(GroupMember)).
		Filter("group_id", groupID).
		Filter("is_banned", false).
		Count()
	if err != nil {
		return 0
	}
	return int(count)
}

// GetGroupByInviteCode 通过邀请码查询群组
func GetGroupByInviteCode(inviteCode string) (*Group, error) {
	o := orm.NewOrm()
	group := &Group{}
	err := o.QueryTable(new(Group)).
		Filter("invite_code", inviteCode).
		One(group)
	if err != nil {
		if err == orm.ErrNoRows {
			return nil, nil
		}
		logs.Error("[Group] 通过邀请码查询群组失败: error=%v", err)
		return nil, err
	}
	return group, nil
}

// isAlphanumeric 检查字符串是否只包含字母和数字
func isAlphanumeric(s string) bool {
	for _, c := range s {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) {
			return false
		}
	}
	return true
}

// ==========================================
// 群组业务方法
// ==========================================

// GroupMaxMembers 群成员上限，由服务器统一规定，不接受客户端指定
const GroupMaxMembers = 500

// CreateGroup 创建群组
func CreateGroup(ownerID int64, groupName, description, avatar string, isPrivate bool) (*Group, error) {
	o := orm.NewOrm()

	group := &Group{
		GroupName:   groupName,
		Description: description,
		Avatar:      avatar,
		OwnerID:     ownerID,
		MaxMembers:  GroupMaxMembers,
		IsPrivate:   isPrivate,
		// groups.invite_code 上有唯一索引，MySQL 下空字符串会触发重复键冲突。
		// 统一生成唯一邀请码，避免公开群写入空字符串导致创建失败。
		InviteCode: generateInviteCode(),
	}

	// 群 + 群主成员两次写入用事务包裹：群主成员插入失败则整体回滚，避免留下孤儿群
	err := o.DoTx(func(ctx context.Context, txOrm orm.TxOrmer) error {
		id, err := txOrm.Insert(group)
		if err != nil {
			logs.Error("[Group] 创建群组失败: error=%v", err)
			return err
		}
		group.ID = id

		// 添加群主为成员
		member := &GroupMember{
			GroupID:  group.ID,
			UserID:   ownerID,
			Role:     RoleOwner,
			IsBanned: false,
		}
		if _, err := txOrm.Insert(member); err != nil {
			logs.Error("[Group] 添加群主失败: error=%v", err)
			return err
		}
		return nil
	})
	if err != nil {
		return nil, err
	}

	logs.Info("[Group] 群组已创建: id=%d, name=%s, owner=%d", group.ID, groupName, ownerID)
	return group, nil
}

// IsGroupPubliclyJoinable 是否允许不带邀请码、通过 group_id 直接加入。
// 仅公开群（is_private=false）允许；私有群必须凭邀请码加入。群组不存在返回错误。
func IsGroupPubliclyJoinable(groupID int64) (bool, error) {
	group, err := GetGroupByID(groupID)
	if err != nil {
		return false, err
	}
	return !group.IsPrivate, nil
}

// GetGroupByID 根据 ID 获取群组
func GetGroupByID(groupID int64) (*Group, error) {
	o := orm.NewOrm()

	group := &Group{ID: groupID}
	err := o.Read(group)
	if err != nil {
		logs.Error("[Group] 获取群组失败: error=%v", err)
		return nil, err
	}

	return group, nil
}

// UpdateGroup 更新群组信息
func UpdateGroup(groupID int64, groupName, description, avatar string) error {
	o := orm.NewOrm()

	params := orm.Params{}
	if groupName != "" {
		params["group_name"] = groupName
	}
	if description != "" {
		params["description"] = description
	}
	if avatar != "" {
		params["avatar"] = avatar
	}

	_, err := o.QueryTable(new(Group)).
		Filter("id", groupID).
		Update(params)

	if err != nil {
		logs.Error("[Group] 更新群组失败: error=%v", err)
		return err
	}

	logs.Info("[Group] 群组已更新: id=%d", groupID)
	return nil
}

// DeleteGroup 删除群组
func DeleteGroup(groupID int64) error {
	o := orm.NewOrm()

	// 手动删除关联数据（MySQL 未启用外键级联）用事务包裹：任一步失败整体回滚，避免删一半留脏数据
	err := o.DoTx(func(ctx context.Context, txOrm orm.TxOrmer) error {
		if _, err := txOrm.QueryTable(new(GroupMessage)).Filter("group_id", groupID).Delete(); err != nil {
			return err
		}
		if _, err := txOrm.QueryTable(new(GroupMember)).Filter("group_id", groupID).Delete(); err != nil {
			return err
		}
		if _, err := txOrm.QueryTable(new(GroupEncryptedKey)).Filter("group_id", groupID).Delete(); err != nil {
			return err
		}
		if _, err := txOrm.Delete(&Group{ID: groupID}); err != nil {
			return err
		}
		return nil
	})
	if err != nil {
		logs.Error("[Group] 删除群组失败: error=%v", err)
		return err
	}

	logs.Info("[Group] 群组已删除(含消息/成员/密钥): id=%d", groupID)
	return nil
}

// GetUserGroups 获取用户加入的群组列表
//
// 一次 JOIN 取回全部群组，替代原先「查 group_members 再逐个 GetGroupByID」的 N+1。
// 顺序对齐旧实现：旧实现按 group_members 的默认遍历顺序（InnoDB 下等价于 gm.id 升序）
// 依次追加群组，故此处显式 ORDER BY gm.id ASC 保持结果顺序不变。
// INNER JOIN 天然排除了不存在的群组（旧实现中 GetGroupByID 失败即 continue 跳过），行为一致。
func GetUserGroups(userID int64) ([]*Group, error) {
	o := orm.NewOrm()

	var groups []*Group
	_, err := o.Raw("SELECT g.id, g.group_name, g.description, g.avatar, g.owner_id, "+
		"g.max_members, g.is_private, g.invite_code, g.settings, g.created_at, g.updated_at "+
		"FROM `groups` g "+
		"JOIN group_members gm ON g.id = gm.group_id "+
		"WHERE gm.user_id = ? AND gm.is_banned = false "+
		"ORDER BY gm.id ASC", userID).QueryRows(&groups)

	if err != nil {
		logs.Error("[Group] 获取用户群组失败: error=%v", err)
		return nil, err
	}

	return groups, nil
}

// GetGroupMemberCounts 批量获取多个群组的成员数量（仅统计未封禁成员）。
//
// 等价于对每个 groupID 调用 GetGroupMemberCount，但只用一次 GROUP BY 查询避免 N+1。
// 返回 group_id -> 成员数 的映射；无成员或不存在的群不在 map 中，调用方按零值 0 处理，
// 与 GetGroupMemberCount 出错/无记录返回 0 的行为一致。
func GetGroupMemberCounts(groupIDs []int64) map[int64]int {
	counts := make(map[int64]int, len(groupIDs))
	if len(groupIDs) == 0 {
		return counts
	}

	o := orm.NewOrm()
	placeholders := make([]string, len(groupIDs))
	args := make([]interface{}, len(groupIDs))
	for i, id := range groupIDs {
		placeholders[i] = "?"
		args[i] = id
	}

	var rows []struct {
		GroupID int64 `orm:"column(group_id)"`
		Cnt     int64 `orm:"column(cnt)"`
	}
	query := fmt.Sprintf(
		"SELECT group_id, COUNT(*) AS cnt FROM group_members "+
			"WHERE group_id IN (%s) AND is_banned = false GROUP BY group_id",
		strings.Join(placeholders, ","),
	)
	if _, err := o.Raw(query, args...).QueryRows(&rows); err != nil {
		logs.Error("[Group] 批量获取群成员数失败: error=%v", err)
		return counts
	}
	for _, r := range rows {
		counts[r.GroupID] = int(r.Cnt)
	}
	return counts
}

// ==========================================
// 群组成员业务方法
// ==========================================

// AddGroupMember 添加群组成员
func AddGroupMember(groupID, userID int64, role MemberRole, nickname string) error {
	o := orm.NewOrm()

	// 检查是否已是群成员（防止重复插入）
	if IsGroupMember(groupID, userID) {
		logs.Info("[Group] 用户已是群成员，跳过重复添加: group=%d, user=%d", groupID, userID)
		return nil
	}

	// 检查群组是否存在
	if _, err := GetGroupByID(groupID); err != nil {
		return err
	}

	// 检查成员数量
	count, err := o.QueryTable(new(GroupMember)).
		Filter("group_id", groupID).
		Filter("is_banned", false).
		Count()

	if err != nil {
		logs.Error("[Group] 检查群组成员数量失败: error=%v", err)
		return err
	}

	// 统一按服务器上限判断：老群的 max_members 是旧版客户端自选的值，不再采信
	if int(count) >= GroupMaxMembers {
		logs.Warn("[Group] 群组已满: group=%d, max=%d", groupID, GroupMaxMembers)
		return orm.ErrNoRows // TODO: 返回自定义错误
	}

	// 添加成员
	member := &GroupMember{
		GroupID:  groupID,
		UserID:   userID,
		Role:     role,
		Nickname: nickname,
		IsBanned: false,
	}

	_, err = o.Insert(member)
	if err != nil {
		logs.Error("[Group] 添加群组成员失败: error=%v", err)
		return err
	}

	logs.Info("[Group] 成员已加入: group=%d, user=%d, role=%s", groupID, userID, role)
	return nil
}

// RemoveGroupMemberAndKey 移除群成员并清理其群密钥（事务）。
// 退群 / 被踢场景使用：移除成员与删除密钥两步任一失败整体回滚，
// 避免出现「成员已移除但密钥残留」或「密钥已删但成员仍在」的半残状态。
func RemoveGroupMemberAndKey(groupID, userID int64) error {
	o := orm.NewOrm()
	return o.DoTx(func(ctx context.Context, txOrm orm.TxOrmer) error {
		if _, err := txOrm.QueryTable(new(GroupMember)).
			Filter("group_id", groupID).
			Filter("user_id", userID).
			Delete(); err != nil {
			logs.Error("[Group] 移除群组成员失败: error=%v", err)
			return err
		}
		if _, err := txOrm.QueryTable(new(GroupEncryptedKey)).
			Filter("group_id", groupID).
			Filter("user_id", userID).
			Delete(); err != nil {
			logs.Error("[GroupKey] 清理成员密钥失败: error=%v", err)
			return err
		}
		return nil
	})
}

// GetGroupMembers 获取群组成员列表
// GroupMemberWithUser 带用户信息的群成员（用于 API 返回）
type GroupMemberWithUser struct {
	ID          int64      `json:"id"`
	GroupID     int64      `json:"group_id"`
	UserID      int64      `json:"user_id"`
	Username    string     `json:"username"`
	DisplayName string     `json:"display_name"`
	Avatar      string     `json:"avatar,omitempty"`
	Role        MemberRole `json:"role"`
	Nickname    string     `json:"nickname,omitempty"`
	JoinedAt    time.Time  `json:"joined_at"`
	MutedUntil  *time.Time `json:"muted_until,omitempty"`
	IsBanned    bool       `json:"is_banned"`
}

func GetGroupMembers(groupID int64) ([]*GroupMemberWithUser, error) {
	o := orm.NewOrm()

	var results []struct {
		ID          int64      `orm:"column(id)"`
		GroupID     int64      `orm:"column(group_id)"`
		UserID      int64      `orm:"column(user_id)"`
		Username    string     `orm:"column(username)"`
		DisplayName string     `orm:"column(display_name)"`
		Avatar      string     `orm:"column(avatar_url)"`
		Role        string     `orm:"column(role)"`
		Nickname    string     `orm:"column(nickname)"`
		JoinedAt    time.Time  `orm:"column(joined_at)"`
		MutedUntil  *time.Time `orm:"column(muted_until)"`
		IsBanned    bool       `orm:"column(is_banned)"`
	}

	_, err := o.Raw(`
		SELECT gm.id, gm.group_id, gm.user_id, 
		       u.username,
		       COALESCE(NULLIF(TRIM(gm.nickname),''), NULLIF(TRIM(u.nickname),''), u.username) as display_name,
		       u.avatar_url,
		       gm.role, gm.nickname, gm.joined_at, 
		       gm.muted_until, gm.is_banned
		FROM group_members gm
		LEFT JOIN users u ON gm.user_id = u.id
		WHERE gm.group_id = ? AND gm.is_banned = false
		ORDER BY gm.role ASC, gm.joined_at DESC
	`, groupID).QueryRows(&results)

	if err != nil {
		logs.Error("[Group] 获取群组成员失败: error=%v", err)
		return nil, err
	}

	members := make([]*GroupMemberWithUser, 0, len(results))
	for _, r := range results {
		members = append(members, &GroupMemberWithUser{
			ID:          r.ID,
			GroupID:     r.GroupID,
			UserID:      r.UserID,
			Username:    r.Username,
			DisplayName: r.DisplayName,
			Avatar:      r.Avatar,
			Role:        MemberRole(r.Role),
			Nickname:    r.Nickname,
			JoinedAt:    r.JoinedAt,
			MutedUntil:  r.MutedUntil,
			IsBanned:    r.IsBanned,
		})
	}

	return members, nil
}

// GetGroupMember 获取群组成员信息
func GetGroupMember(groupID, userID int64) (*GroupMember, error) {
	o := orm.NewOrm()

	member := &GroupMember{}
	err := o.QueryTable(new(GroupMember)).
		Filter("group_id", groupID).
		Filter("user_id", userID).
		One(member)

	if err != nil {
		if err == orm.ErrNoRows {
			return nil, nil
		}
		logs.Error("[Group] 获取群组成员信息失败: error=%v", err)
		return nil, err
	}

	return member, nil
}

// UpdateMemberRole 更新成员角色
func UpdateMemberRole(groupID, userID int64, role MemberRole) error {
	o := orm.NewOrm()

	_, err := o.QueryTable(new(GroupMember)).
		Filter("group_id", groupID).
		Filter("user_id", userID).
		Update(orm.Params{
			"role": role,
		})

	if err != nil {
		logs.Error("[Group] 更新成员角色失败: error=%v", err)
		return err
	}

	logs.Info("[Group] 成员角色已更新: group=%d, user=%d, role=%s", groupID, userID, role)
	return nil
}

// MuteGroupMember 禁言群组成员
func MuteGroupMember(groupID, userID int64, until time.Time) error {
	o := orm.NewOrm()

	_, err := o.QueryTable(new(GroupMember)).
		Filter("group_id", groupID).
		Filter("user_id", userID).
		Update(orm.Params{
			"muted_until": until,
		})

	if err != nil {
		logs.Error("[Group] 禁言成员失败: error=%v", err)
		return err
	}

	logs.Info("[Group] 成员已禁言: group=%d, user=%d, until=%v", groupID, userID, until)
	return nil
}

// UnmuteGroupMember 取消禁言
func UnmuteGroupMember(groupID, userID int64) error {
	o := orm.NewOrm()

	_, err := o.QueryTable(new(GroupMember)).
		Filter("group_id", groupID).
		Filter("user_id", userID).
		Update(orm.Params{
			"muted_until": nil,
		})

	if err != nil {
		logs.Error("[Group] 取消禁言失败: error=%v", err)
		return err
	}

	logs.Info("[Group] 成员已取消禁言: group=%d, user=%d", groupID, userID)
	return nil
}

// IsMuted 检查成员是否被禁言
func IsMuted(groupID, userID int64) bool {
	member, err := GetGroupMember(groupID, userID)
	if err != nil || member == nil {
		return false
	}

	if member.MutedUntil == nil {
		return false
	}

	return member.MutedUntil.After(time.Now())
}

// IsGroupMember 检查是否是群组成员
func IsGroupMember(groupID, userID int64) bool {
	member, err := GetGroupMember(groupID, userID)
	if err != nil || member == nil {
		return false
	}
	return !member.IsBanned
}

// IsGroupAdmin 检查是否是群组管理员（包括群主）
func IsGroupAdmin(groupID, userID int64) bool {
	member, err := GetGroupMember(groupID, userID)
	if err != nil || member == nil {
		return false
	}
	return member.Role == RoleOwner || member.Role == RoleAdmin
}

// IsGroupOwner 检查是否是群主
func IsGroupOwner(groupID, userID int64) bool {
	member, err := GetGroupMember(groupID, userID)
	if err != nil || member == nil {
		return false
	}
	return member.Role == RoleOwner
}

// ==========================================
// 群组密钥分发方法
// ==========================================

// GroupKeyVersion 目前唯一允许的群密钥版本。取密钥时取最大版本，放开的话任一成员写一个版本 2 就能让全群取到假密钥。
const GroupKeyVersion = 1

// 群密钥包裹被拒的原因，也是返回给客户端的 reason
var (
	ErrGroupKeyNotMember   = errors.New("not_member")          // 目标不是群成员
	ErrGroupKeyOwnerOnly   = errors.New("owner_only")          // 目标是群主，只能群主自己写
	ErrGroupKeyNoOverwrite = errors.New("overwrite_forbidden") // 目标已有包裹，分发者不是原分发者、群主或管理员
)

// SaveGroupEncryptedKey 保存（或更新）某成员的加密群密钥。检查和写入在同一事务里，不通过返回上面三个错误之一。
func SaveGroupEncryptedKey(groupID, userID, distributorUserID int64, encryptedKey string, keyVersion int) error {
	err := syncevent.WithTx(func(tx *syncevent.Tx) error {
		// ⚠️ 必须是事务里的第一条语句：锁住目标的成员行，让同一目标的并发分发串行；
		// 否则两个人同时看到「还没有包裹」，后写的会绕过覆盖检查。快照也要在拿到锁之后才建立。
		var targetRole string
		err := tx.Raw(
			"SELECT role FROM group_members WHERE group_id = ? AND user_id = ? AND is_banned = false FOR UPDATE", groupID, userID,
		).QueryRow(&targetRole)
		if err == orm.ErrNoRows {
			return ErrGroupKeyNotMember
		}
		if err != nil {
			return err
		}
		if MemberRole(targetRole) == RoleOwner && distributorUserID != userID {
			return ErrGroupKeyOwnerOnly
		}

		var existingID, existingDistributor int64
		err = tx.Raw(
			"SELECT id, distributor_user_id FROM group_encrypted_keys WHERE group_id = ? AND user_id = ? AND key_version = ?",
			groupID, userID, keyVersion,
		).QueryRow(&existingID, &existingDistributor)
		if err == orm.ErrNoRows {
			_, err = tx.Insert(&GroupEncryptedKey{
				GroupID:           groupID,
				UserID:            userID,
				EncryptedKey:      encryptedKey,
				DistributorUserID: distributorUserID,
				KeyVersion:        keyVersion,
			})
			return err
		}
		if err != nil {
			return err
		}

		if existingDistributor != distributorUserID {
			var role string
			err = tx.Raw(
				"SELECT role FROM group_members WHERE group_id = ? AND user_id = ? AND is_banned = false", groupID, distributorUserID,
			).QueryRow(&role)
			if err != nil && err != orm.ErrNoRows {
				return err
			}
			if MemberRole(role) != RoleOwner && MemberRole(role) != RoleAdmin {
				return ErrGroupKeyNoOverwrite
			}
		}
		_, err = tx.Raw(
			"UPDATE group_encrypted_keys SET encrypted_key = ?, distributor_user_id = ? WHERE id = ?",
			encryptedKey, distributorUserID, existingID,
		).Exec()
		return err
	})
	if err != nil {
		logs.Error("[GroupKey] 保存群密钥失败: group=%d, user=%d, err=%v", groupID, userID, err)
		return err
	}
	logs.Info("[GroupKey] 密钥已保存: group=%d, user=%d, version=%d", groupID, userID, keyVersion)
	return nil
}

// DeleteMemberEncryptedKey 删除某成员在这个群的全部包裹，删掉后他重新出现在「缺密钥成员」里。没有行也返回 nil
func DeleteMemberEncryptedKey(groupID, userID int64) error {
	_, err := orm.NewOrm().Raw(
		"DELETE FROM group_encrypted_keys WHERE group_id = ? AND user_id = ?", groupID, userID,
	).Exec()
	return err
}

// GetGroupEncryptedKey 获取某成员的加密群密钥（最新版本）
func GetGroupEncryptedKey(groupID, userID int64) (*GroupEncryptedKey, error) {
	o := orm.NewOrm()

	record := &GroupEncryptedKey{}
	err := o.QueryTable(new(GroupEncryptedKey)).
		Filter("group_id", groupID).
		Filter("user_id", userID).
		OrderBy("-key_version").
		One(record)

	if err != nil {
		if err == orm.ErrNoRows {
			return nil, nil
		}
		logs.Error("[GroupKey] 获取群密钥失败: group=%d, user=%d, err=%v", groupID, userID, err)
		return nil, err
	}
	return record, nil
}

// GetGroupKeyVersion 获取群组当前最高密钥版本号
func GetGroupKeyVersion(groupID int64) (int, error) {
	o := orm.NewOrm()

	var maxVersion int
	err := o.Raw(`SELECT COALESCE(MAX(key_version), 0) FROM group_encrypted_keys WHERE group_id = ?`, groupID).QueryRow(&maxVersion)
	if err != nil {
		return 0, err
	}
	return maxVersion, nil
}

// DeleteGroupEncryptedKeys 删除群组所有密钥记录（解散群组时调用）
func DeleteGroupEncryptedKeys(groupID int64) error {
	o := orm.NewOrm()
	_, err := o.QueryTable(new(GroupEncryptedKey)).
		Filter("group_id", groupID).
		Delete()
	return err
}

// GetMembersWithoutKey 获取群组中尚未收到密钥的成员列表
func GetMembersWithoutKey(groupID int64) ([]int64, error) {
	o := orm.NewOrm()

	currentVersion, err := GetGroupKeyVersion(groupID)
	if err != nil {
		return nil, err
	}
	if currentVersion == 0 {
		// 没有任何密钥记录，所有成员都需要密钥
		var members []*GroupMember
		_, err := o.QueryTable(new(GroupMember)).
			Filter("group_id", groupID).
			Filter("is_banned", false).
			All(&members)
		if err != nil {
			return nil, err
		}
		userIDs := make([]int64, len(members))
		for i, m := range members {
			userIDs[i] = m.UserID
		}
		return userIDs, nil
	}

	var userIDs []int64
	_, err = o.Raw(`
		SELECT gm.user_id FROM group_members gm
		WHERE gm.group_id = ? AND gm.is_banned = false
		AND gm.user_id NOT IN (
			SELECT gek.user_id FROM group_encrypted_keys gek
			WHERE gek.group_id = ? AND gek.key_version = ?
		)
	`, groupID, groupID, currentVersion).QueryRows(&userIDs)

	if err != nil {
		logs.Error("[GroupKey] 查询缺少密钥成员失败: group=%d, err=%v", groupID, err)
		return nil, err
	}
	return userIDs, nil
}
