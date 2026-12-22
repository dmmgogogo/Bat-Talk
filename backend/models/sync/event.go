// Package syncevent 多设备同步：安全游标、同步事件的写入和读取。规格见 docs/multi-device-implementation.md 3.1、3.6。
package syncevent

import (
	"sort"
	"time"
)

// SafeDelay 自增 id 在插入时分配、提交时才可见，创建不满这个时长的行之前可能还有没提交的小 id，游标不能越过它。
const SafeDelay = 5 * time.Second

// Now 当前时间，测试时替换。
// 必须在查询之前取：查询之后再取，查询耗时会被算进 SafeDelay，等于缩短了等待。
var Now = time.Now

// Row 算安全游标要用的两列
type Row struct {
	ID        int64
	CreatedAt time.Time
}

// NextAfterID 按 id 升序，从头起连续满足「创建时间早于 now 5 秒」的最后一行的 id。
// 第一行就不满足（或没有行）时返回 nil，响应里不带这个字段。rows 的顺序不限。
func NextAfterID(rows []Row, now time.Time) *int64 {
	sorted := append([]Row(nil), rows...)
	sort.Slice(sorted, func(i, j int) bool { return sorted[i].ID < sorted[j].ID })
	cutoff := now.Add(-SafeDelay)
	var next *int64
	for i := range sorted {
		if !sorted[i].CreatedAt.Before(cutoff) {
			break
		}
		next = &sorted[i].ID
	}
	return next
}
