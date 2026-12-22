package syncevent

import (
	"testing"
	"time"
)

func TestNextAfterID(t *testing.T) {
	now := time.Date(2026, 12, 22, 12, 0, 0, 0, time.Local)
	row := func(id int64, age time.Duration) Row { return Row{ID: id, CreatedAt: now.Add(-age)} }
	for _, tc := range []struct {
		name string
		rows []Row
		want int64 // 0 表示不返回
	}{
		{"没有行", nil, 0},
		{"全部够旧", []Row{row(1, 20*time.Second), row(2, 6*time.Second)}, 2},
		{"第一行就太新", []Row{row(1, time.Second), row(2, 20*time.Second)}, 0},
		{"中间有太新的行，不能越过它", []Row{row(1, 20*time.Second), row(2, time.Second), row(3, 20*time.Second)}, 1},
		{"倒序传入结果一样", []Row{row(3, 20*time.Second), row(2, time.Second), row(1, 20*time.Second)}, 1},
		{"正好 5 秒不算", []Row{row(1, 6*time.Second), row(2, 5*time.Second)}, 1},
	} {
		got := NextAfterID(tc.rows, now)
		if (got == nil) != (tc.want == 0) || (got != nil && *got != tc.want) {
			t.Errorf("%s: got %v, want %d", tc.name, got, tc.want)
		}
	}
}
