// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"slices"
	"strconv"
	"strings"

	"secure-chat/conf"
	"secure-chat/dto"
	"secure-chat/models/key"
	"secure-chat/services/ratelimit"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
)

const (
	keyLookupMaxUsers      = 100
	keyLookupUserMaxPerMin = 300
)

var keyLookupLimiter = ratelimit.New(keyLookupUserMaxPerMin, rateLimitWindow)

// KeyLookupController 查询联系人当前公钥
// 规格见 docs/multi-device-implementation.md 5.6。只接受正式 token。
type KeyLookupController struct {
	BaseController
}

// LookupIdentityKeys 批量查询当前身份公钥
// @Title 批量查询当前身份公钥
// @Description 只返回好友、同群成员、有过会话的用户；其余的不出现在结果里，不区分原因。不消耗 PreKey
// @Param body body dto.LookupIdentityKeysReq true "请求参数，最多 100 个用户"
// @Success 200 {object} dto.LookupIdentityKeysResp "成功响应"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 2105 {object} map[string]interface{} "操作过于频繁"
// @Failure 2204 {object} map[string]interface{} "设备待授权"
// @router /api/v1/keys/identity/lookup [post]
func (c *KeyLookupController) LookupIdentityKeys() {
	claims := requireAuthorizedDevice(&c.BaseController)
	if claims == nil {
		return
	}
	if !keyLookupLimiter.Allow("keylookup:" + strconv.FormatInt(claims.UserID, 10)) {
		c.Error(conf.SMS_SEND_TOO_FREQUENT, "操作过于频繁，请稍后再试")
		return
	}
	var req dto.LookupIdentityKeysReq
	if err := c.ParseJson(&req); err != nil {
		c.Error(conf.PARAMS_ERROR, "参数解析失败")
		return
	}
	if len(req.UserIDs) == 0 || len(req.UserIDs) > keyLookupMaxUsers {
		c.Error(conf.PARAMS_ERROR, "user_ids 数量必须在 1 到 100 之间")
		return
	}

	keys, err := lookupRelatedIdentityKeys(claims.UserID, req.UserIDs)
	if err != nil {
		logs.Error("[LookupIdentityKeys] 查询失败: user=%d, err=%v", claims.UserID, err)
		c.Error(conf.SERVER_ERROR, "查询公钥失败")
		return
	}
	c.Success(dto.LookupIdentityKeysResp{Keys: keys})
}

// lookupRelatedIdentityKeys 固定两次查询：先筛出与 userID 有关系的，再取公钥。
func lookupRelatedIdentityKeys(userID int64, targets []int64) ([]dto.IdentityKeyItem, error) {
	items := []dto.IdentityKeyItem{}
	related, err := filterRelatedUsers(userID, targets)
	if err != nil || len(related) == 0 {
		return items, err
	}

	// 取值与 key.GetActiveIdentityKeyFingerprint（/keys/status）一致：每人 id 最小的一行
	var rows []struct {
		UserID         int64  `orm:"column(user_id)"`
		IdentityKey    string `orm:"column(identity_key)"`
		KeyFingerprint string `orm:"column(key_fingerprint)"`
	}
	in, args := inClause(related)
	_, err = orm.NewOrm().Raw(
		`SELECT user_id, identity_key, COALESCE(key_fingerprint, '') AS key_fingerprint FROM identity_keys
		WHERE user_id IN (`+in+`) AND device_id = ? AND is_active = true ORDER BY user_id, id`,
		append(args, key.DefaultDeviceID)...,
	).QueryRows(&rows)
	if err != nil {
		return nil, err
	}
	for _, r := range rows {
		if n := len(items); n > 0 && items[n-1].UserID == r.UserID {
			continue
		}
		if r.KeyFingerprint == "" {
			r.KeyFingerprint = key.ComputeKeyFingerprint(r.IdentityKey)
		}
		items = append(items, dto.IdentityKeyItem{UserID: r.UserID, IdentityKey: r.IdentityKey, Fingerprint: r.KeyFingerprint})
	}
	return items, nil
}

// relatedUsersSQL 四段分别是好友、会话的两个方向、同群成员。拆开写而不用 OR，每段都能走索引。
// %IN% 替换为占位符。
const relatedUsersSQL = `
	SELECT friend_id FROM friendships WHERE user_id = ? AND friend_id IN (%IN%) AND status = 'accepted'
	UNION
	SELECT user_2_id FROM conversations WHERE user_1_id = ? AND user_2_id IN (%IN%)
	UNION
	SELECT user_1_id FROM conversations WHERE user_2_id = ? AND user_1_id IN (%IN%)
	UNION
	SELECT other.user_id FROM group_members me
	JOIN group_members other ON other.group_id = me.group_id
	WHERE me.user_id = ? AND me.is_banned = false AND other.user_id IN (%IN%) AND other.is_banned = false`

// filterRelatedUsers 从 targets 里筛出与 userID 是好友、同群或有过会话的用户，不含 userID 自己。
func filterRelatedUsers(userID int64, targets []int64) ([]int64, error) {
	ids := slices.Clone(targets)
	slices.Sort(ids)
	ids = slices.DeleteFunc(slices.Compact(ids), func(id int64) bool { return id <= 0 || id == userID })
	if len(ids) == 0 {
		return nil, nil
	}

	in, idArgs := inClause(ids)
	var args []interface{}
	for range strings.Count(relatedUsersSQL, "%IN%") {
		args = append(append(args, userID), idArgs...)
	}
	var related []int64
	_, err := orm.NewOrm().Raw(strings.ReplaceAll(relatedUsersSQL, "%IN%", in), args...).QueryRows(&related)
	return related, err
}

// inClause 返回 IN 括号里的占位符和对应参数，ids 不能为空
func inClause(ids []int64) (string, []interface{}) {
	args := make([]interface{}, len(ids))
	for i, id := range ids {
		args[i] = id
	}
	return strings.TrimSuffix(strings.Repeat("?,", len(ids)), ","), args
}
