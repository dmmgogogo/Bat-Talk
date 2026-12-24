// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package api

import (
	"secure-chat/conf"
	"secure-chat/services/websocket"
	"secure-chat/utils"

	syncevent "secure-chat/models/sync"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
)

func init() {
	// 钩子在 web.Run 里、数据库初始化之后执行；停机时 HTTP Server 的 Shutdown 会通知清理任务退出
	web.AddAPPStartHook(func() error {
		if syncevent.StartCleanup() {
			web.BeeApp.Server.RegisterOnShutdown(syncevent.StopCleanup)
		}
		return nil
	})
}

// SyncController 多设备消息同步
// 规格见 docs/multi-device-implementation.md 3.6。
type SyncController struct {
	BaseController
}

// sendToUserExcept 发给该用户除 exceptDeviceID 以外的在线设备，测试时替换
var sendToUserExcept = func(userID int64, exceptDeviceID string, msg *websocket.WebSocketMessage) (int, error) {
	hub := websocket.GetHub()
	if hub == nil {
		return 0, nil
	}
	return hub.SendToUserExcept(userID, exceptDeviceID, msg)
}

// notifySelfSync 通知该用户的其他设备去拉数据，内容只有 id。尽力而为：失败只记日志，设备重连后会自己补拉。
func notifySelfSync(userID int64, exceptDeviceID string, metadata map[string]interface{}) {
	if _, err := sendToUserExcept(userID, exceptDeviceID, &websocket.WebSocketMessage{
		Type:      websocket.MessageTypeSelfSync,
		Timestamp: syncevent.Now().Unix(),
		Metadata:  metadata,
	}); err != nil {
		logs.Warn("[SelfSync] 通知其他设备失败: user=%d, kind=%v, err=%v", userID, metadata["kind"], err)
	}
}

// notifySyncEvents 事件提交之后，通知接收者的全部在线设备来拉，发起操作的那台除外
func notifySyncEvents(actorID int64, actorDeviceID string, userIDs ...int64) {
	utils.SafeGo("SyncEvents.notify", func() {
		sent := map[int64]bool{}
		for _, uid := range userIDs {
			if sent[uid] {
				continue
			}
			sent[uid] = true
			except := ""
			if uid == actorID {
				except = actorDeviceID
			}
			notifySelfSync(uid, except, map[string]interface{}{"kind": "events"})
		}
	})
}

// requestDeviceID 发起当前请求的设备号。请求处理完之后 Ctx 会被复用，要在启动 goroutine 之前取。
func (c *BaseController) requestDeviceID() string {
	if claims := c.currentClaims(); claims != nil {
		return claims.DeviceID
	}
	return c.TokenDeviceID
}

// afterIDParam 读增量游标参数。游标可以是 0（初始化时还没有数据），所以按有没有传来判断是不是增量，不能看是不是大于 0。
// 没传、格式不对或是负数时 ok 为 false。
func (c *BaseController) afterIDParam(name string) (id int64, ok bool) {
	id, err := c.GetInt64(name)
	if err != nil || id < 0 {
		return 0, false
	}
	return id, true
}

// GetEvents 拉取同步事件
// @Title 拉取同步事件
// @Description 按 id 升序返回。不传 after_id 时不返回事件，next_after_id 是新设备的初始游标
// @Param after_id query int64 false "在此事件之后"
// @Param limit query int false "数量限制，默认和上限都是 200"
// @Success 200 {object} syncevent.Page "events、next_after_id、has_more、min_available_id"
// @Failure 400 {object} map[string]interface{} "参数错误"
// @Failure 401 {object} map[string]interface{} "未授权"
// @router /api/v1/sync/events [get]
func (c *SyncController) GetEvents() {
	userID := c.GetCurrentUserID()
	if userID == 0 {
		c.Error(conf.UNAUTHORIZED, "请先登录")
		return
	}

	// 传了但不合法必须报错：当成没传会返回初始游标，客户端就跳过了中间的事件
	var afterID *int64
	if c.GetString("after_id") != "" {
		id, ok := c.afterIDParam("after_id")
		if !ok {
			c.Error(conf.PARAMS_ERROR, "after_id 无效")
			return
		}
		afterID = &id
	}
	limit, err := c.GetInt("limit", syncevent.MaxPageSize)
	if err != nil || limit < 1 || limit > syncevent.MaxPageSize {
		limit = syncevent.MaxPageSize
	}

	page, err := syncevent.List(userID, afterID, limit)
	if err != nil {
		logs.Error("[SyncEvents] 查询失败: user=%d, err=%v", userID, err)
		c.Error(conf.SERVER_ERROR, "查询同步事件失败")
		return
	}
	c.Success(page)
}
