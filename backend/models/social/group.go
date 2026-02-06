package social

import (
	"crypto/rand"
	"time"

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

func init() {
	orm.RegisterModel(new(Group), new(GroupMember))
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

// CreateGroup 创建群组
func CreateGroup(ownerID int64, groupName, description, avatar string, isPrivate bool, maxMembers int) (*Group, error) {
	o := orm.NewOrm()

	if maxMembers == 0 {
		maxMembers = 500
	}

	group := &Group{
		GroupName:   groupName,
		Description: description,
		Avatar:      avatar,
		OwnerID:     ownerID,
		MaxMembers:  maxMembers,
		IsPrivate:   isPrivate,
		// groups.invite_code 上有唯一索引，MySQL 下空字符串会触发重复键冲突。
		// 统一生成唯一邀请码，避免公开群写入空字符串导致创建失败。
		InviteCode: generateInviteCode(),
	}

	// 插入群组
	id, err := o.Insert(group)
	if err != nil {
		logs.Error("[Group] 创建群组失败: error=%v", err)
		return nil, err
	}
	group.ID = id

	// 添加群主为成员
	member := &GroupMember{
		GroupID:  group.ID,
		UserID:   ownerID,
		Role:     RoleOwner,
		IsBanned: false,
	}

	_, err = o.Insert(member)
	if err != nil {
		logs.Error("[Group] 添加群主失败: error=%v", err)
		return nil, err
	}

	logs.Info("[Group] 群组已创建: id=%d, name=%s, owner=%d", group.ID, groupName, ownerID)
	return group, nil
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

	// 删除群组（级联删除成员和消息）
	_, err := o.Delete(&Group{ID: groupID})
	if err != nil {
		logs.Error("[Group] 删除群组失败: error=%v", err)
		return err
	}

	logs.Info("[Group] 群组已删除: id=%d", groupID)
	return nil
}

// GetUserGroups 获取用户加入的群组列表
func GetUserGroups(userID int64) ([]*Group, error) {
	o := orm.NewOrm()

	// 查询用户的群组成员记录
	var members []*GroupMember
	_, err := o.QueryTable(new(GroupMember)).
		Filter("user_id", userID).
		Filter("is_banned", false).
		All(&members)

	if err != nil {
		logs.Error("[Group] 获取用户群组失败: error=%v", err)
		return nil, err
	}

	// 获取群组详情
	var groups []*Group
	for _, member := range members {
		group, err := GetGroupByID(member.GroupID)
		if err != nil {
			continue
		}
		groups = append(groups, group)
	}

	return groups, nil
}

// ==========================================
// 群组成员业务方法
// ==========================================

// AddGroupMember 添加群组成员
func AddGroupMember(groupID, userID int64, role MemberRole, nickname string) error {
	o := orm.NewOrm()

	// 检查群组是否存在
	group, err := GetGroupByID(groupID)
	if err != nil {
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

	if int(count) >= group.MaxMembers {
		logs.Warn("[Group] 群组已满: group=%d, max=%d", groupID, group.MaxMembers)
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

// RemoveGroupMember 移除群组成员
func RemoveGroupMember(groupID, userID int64) error {
	o := orm.NewOrm()

	_, err := o.QueryTable(new(GroupMember)).
		Filter("group_id", groupID).
		Filter("user_id", userID).
		Delete()

	if err != nil {
		logs.Error("[Group] 移除群组成员失败: error=%v", err)
		return err
	}

	logs.Info("[Group] 成员已移除: group=%d, user=%d", groupID, userID)
	return nil
}

// GetGroupMembers 获取群组成员列表
// GroupMemberWithUser 带用户信息的群成员（用于 API 返回）
type GroupMemberWithUser struct {
	ID         int64      `json:"id"`
	GroupID    int64      `json:"group_id"`
	UserID     int64      `json:"user_id"`
	Username   string     `json:"username"`
	Avatar     string     `json:"avatar,omitempty"`
	Role       MemberRole `json:"role"`
	Nickname   string     `json:"nickname,omitempty"`
	JoinedAt   time.Time  `json:"joined_at"`
	MutedUntil *time.Time `json:"muted_until,omitempty"`
	IsBanned   bool       `json:"is_banned"`
}

func GetGroupMembers(groupID int64) ([]*GroupMemberWithUser, error) {
	o := orm.NewOrm()

	var results []struct {
		ID         int64      `orm:"column(id)"`
		GroupID    int64      `orm:"column(group_id)"`
		UserID     int64      `orm:"column(user_id)"`
		Username   string     `orm:"column(username)"`
		Avatar     string     `orm:"column(avatar_url)"`
		Role       string     `orm:"column(role)"`
		Nickname   string     `orm:"column(nickname)"`
		JoinedAt   time.Time  `orm:"column(joined_at)"`
		MutedUntil *time.Time `orm:"column(muted_until)"`
		IsBanned   bool       `orm:"column(is_banned)"`
	}

	_, err := o.Raw(`
		SELECT gm.id, gm.group_id, gm.user_id, 
		       u.username, u.avatar_url,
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
			ID:         r.ID,
			GroupID:    r.GroupID,
			UserID:     r.UserID,
			Username:   r.Username,
			Avatar:     r.Avatar,
			Role:       MemberRole(r.Role),
			Nickname:   r.Nickname,
			JoinedAt:   r.JoinedAt,
			MutedUntil: r.MutedUntil,
			IsBanned:   r.IsBanned,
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
