// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package auth

import (
	"errors"
	"os"
	"regexp"
	"testing"
)

// 集成测试：赞助记账。需 TEST_MYSQL_DSN。同一笔只算一次，不能记到别人名下；几笔同时到账不少算。
func TestAddSupportByTransaction(t *testing.T) {
	o := setupDeviceTestDB(t)
	schema, err := os.ReadFile("../../database/schema.sql")
	if err != nil {
		t.Fatal(err)
	}
	for _, table := range []string{"users", "support_orders"} {
		ddl := regexp.MustCompile("(?s)CREATE TABLE `" + table + "` .*?;").FindString(string(schema))
		execForTest(t, o, "DROP TABLE IF EXISTS "+table)
		execForTest(t, o, ddl)
	}
	t.Cleanup(func() {
		execForTest(t, o, "DROP TABLE support_orders")
		execForTest(t, o, "DROP TABLE users")
	})
	now := "2026-01-01 00:00:00"
	for id, name := range map[int]string{100: "alice", 200: "bob"} {
		execForTest(t, o, "INSERT INTO users (id, username, phone_number, created_at, updated_at) VALUES (?, ?, ?, ?, ?)", id, name, name, now, now)
	}
	add := func(userID int64, tx string) (bool, error) {
		_, created, err := AddSupportByTransaction(userID, "ios", "p", tx, 5, "r")
		return created, err
	}

	if created, err := add(100, "a"); err != nil || !created {
		t.Fatalf("第一次: created=%t err=%v", created, err)
	}
	if created, err := add(100, "a"); err != nil || created {
		t.Errorf("同一笔再来: created=%t err=%v", created, err)
	}
	if _, err := add(200, "a"); !errors.Is(err, ErrSupportOrderTaken) {
		t.Errorf("别人的付款: err=%v", err)
	}
	runBlockedOnUser(t, o, 100, 2, func(i int) error {
		_, err := add(100, []string{"b", "c"}[i])
		return err
	})
	if got := queryIntForTest(t, o, "SELECT CAST(support_total_amount AS SIGNED) FROM users WHERE id = 100"); got != 15 {
		t.Errorf("累计 %d, want 15", got)
	}
	if got := queryIntForTest(t, o, "SELECT CAST(support_total_amount AS SIGNED) FROM users WHERE id = 200"); got != 0 {
		t.Errorf("别人的累计 %d, want 0", got)
	}
}
