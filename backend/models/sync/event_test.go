// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package syncevent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/beego/beego/v2/client/orm"
	_ "github.com/go-sql-driver/mysql"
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
		got := NextAfterID(tc.rows, now, SafeDelay)
		if (got == nil) != (tc.want == 0) || (got != nil && *got != tc.want) {
			t.Errorf("%s: got %v, want %d", tc.name, got, tc.want)
		}
	}
}

// 以下为集成测试，需 TEST_MYSQL_DSN，未设则跳过。

const (
	testUserA = int64(990410)
	testUserB = int64(990411)
)

var registerTestDB sync.Once

func exec(t *testing.T, o orm.QueryExecutor, query string, args ...interface{}) {
	t.Helper()
	if _, err := o.Raw(query, args...).Exec(); err != nil {
		t.Fatalf("执行 SQL 失败: %v\nSQL: %s", err, query)
	}
}

// setupDB 用迁移 022 的原文建表，返回固定的「现在」
func setupDB(t *testing.T) (orm.Ormer, time.Time) {
	t.Helper()
	dsn := os.Getenv("TEST_MYSQL_DSN")
	if dsn == "" {
		t.Skip("未设置 TEST_MYSQL_DSN，跳过 MySQL 集成测试")
	}
	registerTestDB.Do(func() {
		if err := orm.RegisterDataBase("default", "mysql", dsn); err != nil {
			t.Fatalf("注册测试数据库失败: %v", err)
		}
	})
	o := orm.NewOrm()
	exec(t, o, `DROP TABLE IF EXISTS sync_events`)
	exec(t, o, `DROP TABLE IF EXISTS tx_test_gek_blocker`) // models/social 的事务测试留下的外键表
	exec(t, o, `DROP TABLE IF EXISTS group_encrypted_keys`)
	// 没有执行到 010 唯一键的库
	exec(t, o, `CREATE TABLE group_encrypted_keys (
		id BIGINT AUTO_INCREMENT PRIMARY KEY, group_id BIGINT NOT NULL, user_id BIGINT NOT NULL, encrypted_key TEXT NOT NULL,
		distributor_user_id BIGINT NOT NULL, key_version INT NOT NULL DEFAULT 1, created_at DATETIME NOT NULL
	) ENGINE=InnoDB`)
	exec(t, o, `DROP TABLE IF EXISTS group_members`)
	exec(t, o, `CREATE TABLE group_members (
		id BIGINT AUTO_INCREMENT PRIMARY KEY, group_id BIGINT NOT NULL, user_id BIGINT NOT NULL, KEY (group_id), KEY (user_id)
	) ENGINE=InnoDB`)
	runMigration022(t)
	exec(t, o, `TRUNCATE TABLE sync_events`) // 占位事件单独测，其余用例自己指定 id
	now := time.Now().Truncate(time.Second)
	original := Now
	Now = func() time.Time { return now }
	t.Cleanup(func() { Now = original })
	return o, now
}

const migration022Path = "../../database/migrations/022_create_sync_events.sql"

// runMigration022 整份执行一遍。脚本里有会话变量，全程要用同一条连接。
func runMigration022(t *testing.T) {
	t.Helper()
	db, err := orm.GetDB()
	if err != nil {
		t.Fatal(err)
	}
	conn, err := db.Conn(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	for _, stmt := range migration022(t) {
		if _, err := conn.ExecContext(context.Background(), stmt); err != nil {
			t.Fatalf("执行迁移 022 失败: %v\nSQL: %s", err, stmt)
		}
	}
}

// migration022 迁移 022 的各条语句
func migration022(t *testing.T) []string {
	t.Helper()
	raw, err := os.ReadFile(migration022Path)
	if err != nil {
		t.Fatal(err)
	}
	var lines []string
	for _, line := range strings.Split(string(raw), "\n") {
		if !strings.HasPrefix(line, "--") {
			lines = append(lines, line)
		}
	}
	var stmts []string
	for _, stmt := range strings.Split(strings.Join(lines, "\n"), ";") {
		if strings.TrimSpace(stmt) != "" {
			stmts = append(stmts, stmt)
		}
	}
	return stmts
}

func insertEvent(t *testing.T, o orm.Ormer, id, userID int64, createdAt time.Time) {
	t.Helper()
	exec(t, o, `INSERT INTO sync_events (id, user_id, type, payload, created_at) VALUES (?, ?, 'message_deleted', '{"message_id":1}', ?)`, id, userID, createdAt)
}

func eventIDs(t *testing.T, o orm.Ormer) []int64 {
	t.Helper()
	ids := []int64{}
	if _, err := o.Raw(`SELECT id FROM sync_events ORDER BY id`).QueryRows(&ids); err != nil {
		t.Fatal(err)
	}
	return ids
}

func TestMigration022_UniqueKey(t *testing.T) {
	o, _ := setupDB(t)
	insert := `INSERT INTO group_encrypted_keys (group_id, user_id, encrypted_key, distributor_user_id, key_version, created_at) VALUES (1, ?, 'x', 1, 1, NOW())`
	exec(t, o, insert, testUserA)
	if _, err := o.Raw(insert, testUserA).Exec(); err == nil || !strings.Contains(err.Error(), "uk_group_user_version") {
		t.Fatalf("重复的包裹应撞唯一键, got %v", err)
	}
	exec(t, o, insert, testUserB)
}

// 表里只有占位事件时，初始游标不能越过还没提交的小 id；占位事件重复执行不多插，也没人拉得到
func TestMigration022_Placeholder(t *testing.T) {
	o, now := setupDB(t)
	exec(t, o, `DROP TABLE sync_events`)
	for i := 0; i < 2; i++ {
		runMigration022(t)
	}
	if ids := eventIDs(t, o); !reflect.DeepEqual(ids, []int64{1}) {
		t.Fatalf("应只有一行占位事件, got %v", ids)
	}
	Now = func() time.Time { return now.Add(10 * time.Second) } // 占位事件已满 5 秒

	event := Event{UserID: testUserA, Type: TypeMessageDeleted, Payload: Payload{"message_id": 1}}
	var initial *Page
	if err := WithTx(func(tx *Tx) error {
		if err := tx.AppendEvents(event); err != nil { // id 2，还没提交
			return err
		}
		if err := WithTx(func(tx2 *Tx) error { return tx2.AppendEvents(event) }); err != nil { // id 3
			return err
		}
		var err error
		initial, err = List(testUserA, nil, 10)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	page, err := List(testUserA, initial.NextAfterID, 10)
	if err != nil {
		t.Fatal(err)
	}
	if *initial.NextAfterID != 1 || len(page.Events) != 2 {
		t.Fatalf("后提交的 id 2 被漏掉: 初始游标=%d events=%+v", *initial.NextAfterID, page.Events)
	}
	zero := int64(0)
	if page, err = List(testUserA, &zero, 10); err != nil || len(page.Events) != 2 {
		t.Fatalf("占位事件不应返回给用户: %+v err=%v", page, err)
	}
}

func TestList(t *testing.T) {
	type row struct {
		id, user int64
		age      time.Duration
	}
	const old, fresh = time.Minute, 2 * time.Second
	id := func(v int64) *int64 { return &v }
	for _, tc := range []struct {
		name    string
		rows    []row
		after   *int64
		limit   int
		ids     []int64
		next    int64 // -1 表示不返回
		hasMore bool
		min     int64
	}{
		{"初始化：空表", nil, nil, 10, []int64{}, 0, false, 0},
		{"初始化：有够旧的行，取其中最大的", []row{{7, testUserB, old}, {8, testUserB, old}, {9, testUserB, fresh}}, nil, 10, []int64{}, 8, false, 7},
		{"初始化：都不满 5 秒，取最小 id 减 1", []row{{7, testUserB, fresh}, {8, testUserB, fresh}}, nil, 10, []int64{}, 6, false, 7},
		{"游标为 0 能拉到事件", []row{{7, testUserA, old}}, id(0), 10, []int64{7}, 7, false, 7},
		{"没有自己的事件时游标随全表推进", []row{{7, testUserB, old}, {8, testUserB, old}}, id(5), 10, []int64{}, 8, false, 7},
		{"没有更多时用全表水位，不越过太新的行", []row{{7, testUserA, old}, {8, testUserB, old}, {9, testUserA, fresh}}, id(0), 10, []int64{7, 9}, 8, false, 7},
		{"还有更多时只算本页", []row{{7, testUserA, old}, {8, testUserA, old}, {9, testUserB, old}, {10, testUserA, old}}, id(0), 2, []int64{7, 8}, 8, true, 7},
		{"还有更多且第一行太新时不返回", []row{{7, testUserA, fresh}, {8, testUserA, fresh}}, id(0), 1, []int64{7}, -1, true, 7},
	} {
		t.Run(tc.name, func(t *testing.T) {
			o, now := setupDB(t)
			for _, r := range tc.rows {
				insertEvent(t, o, r.id, r.user, now.Add(-r.age))
			}
			page, err := List(testUserA, tc.after, tc.limit)
			if err != nil {
				t.Fatal(err)
			}
			ids := []int64{}
			for _, e := range page.Events {
				ids = append(ids, e.ID)
			}
			next := int64(-1)
			if page.NextAfterID != nil {
				next = *page.NextAfterID
			}
			if !reflect.DeepEqual(ids, tc.ids) || next != tc.next || page.HasMore != tc.hasMore || page.MinAvailableID != tc.min {
				t.Fatalf("got ids=%v next=%d more=%v min=%d", ids, next, page.HasMore, page.MinAvailableID)
			}
			if b, _ := json.Marshal(page); !strings.Contains(string(b), `"events":[`) {
				t.Fatalf("events 不能是 null: %s", b)
			}
		})
	}
}

// 两个事务乱序提交：id 小的后提交，按 next_after_id 推进游标不能漏掉它
func TestList_OutOfOrderCommit(t *testing.T) {
	o, now := setupDB(t)
	insertEvent(t, o, 1, testUserB, now.Add(-time.Minute))
	inserted, release, slowDone := make(chan struct{}), make(chan struct{}), make(chan error, 1)
	event := func(n int) Event {
		return Event{UserID: testUserA, Type: TypeMessageDeleted, Payload: Payload{"message_id": n}}
	}
	go func() {
		slowDone <- WithTx(func(tx *Tx) error {
			err := tx.AppendEvents(event(1)) // id 2
			close(inserted)
			<-release
			return err
		})
	}()
	<-inserted
	if err := WithTx(func(tx *Tx) error { return tx.AppendEvents(event(2)) }); err != nil { // id 3
		t.Fatal(err)
	}

	cursor, seen := int64(0), map[int64]bool{}
	pull := func() {
		page, err := List(testUserA, &cursor, 10)
		if err != nil {
			t.Fatal(err)
		}
		for _, e := range page.Events {
			seen[e.ID] = true
		}
		if page.NextAfterID != nil {
			cursor = *page.NextAfterID
		}
	}
	pull()
	if !seen[3] || cursor != 1 {
		t.Fatalf("应先看到 id 3 且游标不越过它, seen=%v cursor=%d", seen, cursor)
	}
	close(release)
	if err := <-slowDone; err != nil {
		t.Fatal(err)
	}
	Now = func() time.Time { return now.Add(6 * time.Second) }
	pull()
	if !seen[2] || cursor != 3 {
		t.Fatalf("后提交的 id 2 被漏掉, seen=%v cursor=%d", seen, cursor)
	}
}

// 创建时间必须精确到毫秒：只存到秒的话，实际才过 4 秒多的事件会被当成满 5 秒，游标越过还没提交的小 id
func TestEventTime_MillisecondPrecision(t *testing.T) {
	o, base := setupDB(t)
	at := func(d time.Duration) { Now = func() time.Time { return base.Add(d) } }
	event := Event{UserID: testUserA, Type: TypeMessageDeleted, Payload: Payload{"message_id": 1}}
	exec(t, o, `INSERT INTO group_members (group_id, user_id) VALUES (1, ?)`, testUserA)

	at(950*time.Millisecond + 789*time.Microsecond)
	if err := WithTx(func(tx *Tx) error { return tx.AppendEvents(event) }); err != nil { // id 1
		t.Fatal(err)
	}
	if err := WithTx(func(tx *Tx) error { return tx.AppendGroupEvent(1, TypeGroupMessageRecalled, event.Payload) }); err != nil { // id 2
		t.Fatal(err)
	}
	var stored []string
	if _, err := o.Raw(`SELECT DATE_FORMAT(created_at, '%f') FROM sync_events ORDER BY id`).QueryRows(&stored); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(stored, []string{"950000", "950000"}) {
		t.Fatalf("两种写入都应存到毫秒, got %v", stored)
	}

	zero := int64(0)
	next := func(after *int64, limit int) int64 {
		t.Helper()
		page, err := List(testUserA, after, limit)
		if err != nil {
			t.Fatal(err)
		}
		if page.NextAfterID == nil {
			return -1
		}
		return *page.NextAfterID
	}
	at(5900 * time.Millisecond) // 实际过了 4.95 秒
	if a, b := next(nil, 10), next(&zero, 1); a != 0 || b != -1 {
		t.Errorf("不满 5 秒：全表水位 got %d want 0，本页 got %d want -1", a, b)
	}
	at(6 * time.Second) // 5.05 秒
	if a, b := next(nil, 10), next(&zero, 1); a != 2 || b != 1 {
		t.Errorf("满 5 秒：全表水位 got %d want 2，本页 got %d want 1", a, b)
	}
}

// 按 (group_id, user_id) 锁成员行时不能锁住同群的其他成员
func TestMigration022_MemberIndex(t *testing.T) {
	o, _ := setupDB(t)
	var cols []string
	if _, err := o.Raw(`SELECT column_name FROM information_schema.statistics WHERE table_schema = DATABASE()
		AND table_name = 'group_members' AND index_name = 'idx_group_members_group_user' ORDER BY seq_in_index`).QueryRows(&cols); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(cols, []string{"group_id", "user_id"}) {
		t.Fatalf("got %v", cols)
	}
}

func TestWithTx_FailuresLeaveNothing(t *testing.T) {
	o, _ := setupDB(t)
	event := Event{UserID: testUserA, Type: TypeMessageDeleted, Payload: Payload{"message_id": 1}}
	boom := errors.New("boom")
	for _, tc := range []struct {
		name string
		want error // nil 表示任意错误
		fn   func(tx *Tx) error
	}{
		{"fn 返回错误", boom, func(tx *Tx) error { return boom }},
		{"拖得太久", ErrCommitTooSlow, func(tx *Tx) error { tx.stampedAt = tx.stampedAt.Add(-maxCommitDelay); return nil }},
		{"提交失败必须返回错误", nil, func(tx *Tx) error {
			var id int64
			if err := tx.Raw(`SELECT CONNECTION_ID()`).QueryRow(&id); err != nil {
				return nil
			}
			_, _ = o.Raw(fmt.Sprintf("KILL %d", id)).Exec()
			return nil
		}},
	} {
		err := WithTx(func(tx *Tx) error {
			if err := tx.AppendEvents(event); err != nil {
				return err
			}
			return tc.fn(tx)
		})
		if err == nil || (tc.want != nil && !errors.Is(err, tc.want)) {
			t.Errorf("%s: err got %v", tc.name, err)
		}
		if ids := eventIDs(t, o); len(ids) != 0 {
			t.Errorf("%s: 回滚后还有事件 %v", tc.name, ids)
		}
	}
	if err := WithTx(func(tx *Tx) error {
		return tx.AppendEvents(Event{UserID: testUserA, Type: "x", Payload: Payload{"s": strings.Repeat("a", maxPayloadLen)}})
	}); err == nil {
		t.Error("内容过长应报错")
	}
}

func TestCleanup_KeepsMaxRow(t *testing.T) {
	o, now := setupDB(t)
	originalBatch := cleanupBatch
	cleanupBatch = 2
	t.Cleanup(func() { cleanupBatch = originalBatch })
	expired := now.Add(-retention - time.Hour)
	for id := int64(1); id <= 5; id++ {
		insertEvent(t, o, id, testUserA, expired)
	}
	insertEvent(t, o, 6, testUserA, now.Add(-retention+time.Hour)) // 没到期
	insertEvent(t, o, 7, testUserA, expired)
	if n, err := Cleanup(context.Background()); err != nil || n != 5 {
		t.Fatalf("n=%d err=%v", n, err)
	}
	if ids := eventIDs(t, o); !reflect.DeepEqual(ids, []int64{6, 7}) {
		t.Fatalf("应只剩没到期的 6 和 id 最大的 7, got %v", ids)
	}
	exec(t, o, `DELETE FROM sync_events WHERE id = 6`)
	if _, err := Cleanup(context.Background()); err != nil {
		t.Fatal(err)
	}
	page, err := List(testUserA, nil, 10)
	if err != nil || page.MinAvailableID != 7 || *page.NextAfterID != 7 {
		t.Fatalf("全部过期时 id 最大的一行也要保留, page=%+v err=%v", page, err)
	}
}

func TestStartCleanup_OnceAndStops(t *testing.T) {
	o, now := setupDB(t)
	originalInterval := cleanupInterval
	cleanupInterval = 10 * time.Millisecond
	t.Cleanup(func() { StopCleanup(); cleanupInterval = originalInterval })
	seed := func(first int64) {
		for id := first; id < first+2; id++ {
			insertEvent(t, o, id, testUserA, now.Add(-retention-time.Hour))
		}
	}
	waitOnly := func(want int64) {
		t.Helper()
		for i := 0; i < 200; i++ {
			if reflect.DeepEqual(eventIDs(t, o), []int64{want}) {
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatalf("清理任务没有执行, 剩 %v", eventIDs(t, o))
	}
	seed(1)
	if !StartCleanup() || StartCleanup() {
		t.Fatal("第一次应启动，第二次不应重复启动")
	}
	waitOnly(2)
	seed(3)
	waitOnly(4) // 定时触发
	StopCleanup()
	StopCleanup()
	seed(5)
	time.Sleep(50 * time.Millisecond)
	if n := len(eventIDs(t, o)); n != 3 {
		t.Fatalf("停止后不应再清理, 剩 %d 行", n)
	}
	if !StartCleanup() {
		t.Fatal("停止后应能再次启动")
	}
}
