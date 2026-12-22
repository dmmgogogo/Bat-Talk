package api

import (
	"secure-chat/conf"
	"secure-chat/services/websocket"

	syncevent "secure-chat/models/sync"

	"github.com/beego/beego/v2/core/logs"
)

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
// @Description 查询参数 after_id、limit（上限 200）。返回 {events, next_after_id, has_more, min_available_id}
// @Failure 501 {object} map[string]interface{} "尚未实现"
// @router /api/v1/sync/events [get]
func (c *SyncController) GetEvents() {
	c.Error(conf.NOT_IMPLEMENTED)
}
