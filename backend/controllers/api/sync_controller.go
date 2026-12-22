package api

import "secure-chat/conf"

// SyncController 多设备消息同步
// 规格见 docs/multi-device-implementation.md 3.6，由任务 B4 实现。
type SyncController struct {
	BaseController
}

// GetEvents 拉取同步事件
// @Title 拉取同步事件
// @Description 查询参数 after_id、limit（上限 200）。返回 {events, next_after_id, has_more, min_available_id}
// @Failure 501 {object} map[string]interface{} "尚未实现"
// @router /api/v1/sync/events [get]
func (c *SyncController) GetEvents() {
	c.Error(conf.NOT_IMPLEMENTED)
}
