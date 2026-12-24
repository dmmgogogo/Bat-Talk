// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package auth

import (
	"encoding/json"
	"errors"
	"os"
	"strings"
	"testing"
	"time"

	"secure-chat/pkg/redis"

	"secure-chat/utils/testenv"

	"github.com/beego/beego/v2/client/orm"
)

// 集成测试：新版设备按设备号一台一行，旧版按类型一行，两种行互不影响。需 TEST_MYSQL_DSN。

const (
	installA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	installB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
)

func queryIntForTest(t *testing.T, o orm.Ormer, query string, args ...interface{}) int {
	t.Helper()
	var n int
	if err := o.Raw(query, args...).QueryRow(&n); err != nil {
		t.Fatalf("查询失败: %v\nSQL: %s", err, query)
	}
	return n
}

func execForTest(t *testing.T, o orm.Ormer, query string, args ...interface{}) {
	t.Helper()
	if _, err := o.Raw(query, args...).Exec(); err != nil {
		t.Fatalf("执行失败: %v\nSQL: %s", err, query)
	}
}

func mustUpsert(t *testing.T, userID int64, installID, name, deviceType string) *Device {
	t.Helper()
	d, err := UpsertInstallDevice(userID, installID, name, deviceType)
	if err != nil {
		t.Fatalf("写设备行失败: %v", err)
	}
	return d
}

func readInstall(t *testing.T, o orm.Ormer, userID int64, installID string) *Device {
	t.Helper()
	d, err := getInstallDevice(o, userID, installID)
	if err != nil {
		t.Fatalf("查设备行失败: %v", err)
	}
	return d
}

// runBlockedOnUser 先占住 users 行锁，让所有 fn 都停在锁上，再同时放行，竞争必然发生。
func runBlockedOnUser(t *testing.T, o orm.Ormer, userID int64, n int, fn func(i int) error) {
	t.Helper()
	holder, err := o.Begin()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = holder.RollbackUnlessCommit() }()
	var id int64
	if err := holder.Raw(`SELECT id FROM users WHERE id = ? FOR UPDATE`, userID).QueryRow(&id); err != nil {
		t.Fatal(err)
	}
	ch := make(chan error, n)
	for i := 0; i < n; i++ {
		go func() { ch <- fn(i) }()
	}
	time.Sleep(300 * time.Millisecond)
	if done := len(ch); done != 0 {
		t.Errorf("users 行被锁住时不应有写入完成, 却完成了 %d 个", done)
	}
	if err := holder.Commit(); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < n; i++ {
		select {
		case err := <-ch:
			if err != nil {
				t.Errorf("并发写入失败: %v", err)
			}
		case <-time.After(20 * time.Second):
			t.Fatal("并发写入超时")
		}
	}
}

func TestInstallDevice_TwoSameTypeDevicesEachHaveRow(t *testing.T) {
	o := setupDeviceTestDB(t)
	mustUpsert(t, 100, installA, "手机一", "ios")
	mustUpsert(t, 100, installB, "手机二", "ios")
	if n := queryIntForTest(t, o, `SELECT COUNT(*) FROM devices WHERE user_id = 100 AND device_type = 'ios' AND device_id = install_id`); n != 2 {
		t.Fatalf("两台同类型设备应各有一行, got %d", n)
	}
	// 同一设备号在另一个账号下是另一行
	mustUpsert(t, 200, installA, "手机一", "ios")
	if n := queryIntForTest(t, o, `SELECT COUNT(*) FROM devices`); n != 3 {
		t.Fatalf("got %d 行, want 3", n)
	}
}

func TestUpsertInstallDevice_KeepsTokenAndVersion(t *testing.T) {
	o := setupDeviceTestDB(t)
	first := mustUpsert(t, 100, installA, "旧名称", "ios")
	execForTest(t, o, `UPDATE devices SET push_token = 'tk', session_version = 7, identity_fp = 'fp', is_active = 0 WHERE id = ?`, first.ID)

	got := mustUpsert(t, 100, installA, "新名称", "ios")
	if got.ID != first.ID || got.SessionVersion != 7 || got.IdentityFP != "fp" {
		t.Fatalf("应复用原来的行, got %+v", got)
	}
	d := readInstall(t, o, 100, installA)
	if d.PushToken != "tk" || d.SessionVersion != 7 || d.IdentityFP != "fp" || d.DeviceName != "新名称" || !d.IsActive {
		t.Fatalf("落库结果不符, got %+v", d)
	}
	mustUpsert(t, 100, installA, "", "ios")
	if d := readInstall(t, o, 100, installA); d.DeviceName != "新名称" {
		t.Fatalf("没报名称时不应清空, got %q", d.DeviceName)
	}
}

func TestUpsertInstallDevice_ConcurrentSameDevice(t *testing.T) {
	o := setupDeviceTestDB(t)
	runBlockedOnUser(t, o, 100, 6, func(int) error {
		_, err := UpsertInstallDevice(100, installA, "x", "ios")
		return err
	})
	if n := queryIntForTest(t, o, `SELECT COUNT(*) FROM devices`); n != 1 {
		t.Fatalf("got %d 行, want 1", n)
	}
}

// 旧唯一键已删，防重只靠 users 行锁
func TestRegisterLegacyDevice_ConcurrentOnlyOneRow(t *testing.T) {
	o := setupDeviceTestDB(t)
	runBlockedOnUser(t, o, 100, 6, func(int) error {
		_, err := RegisterOrUpdateDevice(100, "default-device", "iPhone", "ios", "", "")
		return err
	})
	if n := queryIntForTest(t, o, `SELECT COUNT(*) FROM devices WHERE user_id = 100`); n != 1 {
		t.Fatalf("并发注册应只有一行, got %d", n)
	}
}

// install_id 必须写成 NULL 而不是空串：空串会让同一用户的两条旧版行撞唯一键
func TestRegisterLegacyDevice_InstallIDIsNull(t *testing.T) {
	o := setupDeviceTestDB(t)
	for _, typ := range []string{"ios", "android"} {
		if _, err := RegisterOrUpdateDevice(100, "default-device", "x", typ, "", ""); err != nil {
			t.Fatalf("%s 注册失败: %v", typ, err)
		}
	}
	if n := queryIntForTest(t, o, `SELECT COUNT(*) FROM devices WHERE install_id IS NULL`); n != 2 {
		t.Fatalf("两条旧版行的 install_id 都应是 NULL, got %d", n)
	}
}

func TestLegacyAndInstallRowsDoNotInterfere(t *testing.T) {
	o := setupDeviceTestDB(t)
	mustUpsert(t, 100, installA, "新版", "ios")
	mustUpsert(t, 100, installB, "新版二", "ios")
	if err := UpdateInstallPushToken(100, InstallSession{InstallID: installA}, "ios", "", "tk-a"); err != nil {
		t.Fatal(err)
	}
	if err := UpdateInstallPushToken(100, InstallSession{InstallID: installB}, "ios", "", "tk-b"); err != nil {
		t.Fatal(err)
	}

	// 没有旧版行时，旧版更新 token 必须报错，不能落到新版行上
	if err := UpdateDevicePushToken(100, "ios", "", "tk-legacy"); !errors.Is(err, ErrDeviceNotFound) {
		t.Fatalf("err got %v, want ErrDeviceNotFound", err)
	}
	if _, err := RegisterOrUpdateDevice(100, "default-device", "旧版", "ios", "", ""); err != nil {
		t.Fatal(err)
	}
	if err := UpdateDevicePushToken(100, "ios", "", "tk-legacy"); err != nil {
		t.Fatal(err)
	}
	if err := DeactivateDevice(100, "ios"); err != nil {
		t.Fatal(err)
	}
	if n := queryIntForTest(t, o, `SELECT COUNT(*) FROM devices WHERE install_id IS NULL AND is_active = 0 AND push_token = ''`); n != 1 {
		t.Fatal("旧版行应已停用")
	}
	for id, tk := range map[string]string{installA: "tk-a", installB: "tk-b"} {
		if d := readInstall(t, o, 100, id); !d.IsActive || d.PushToken != tk {
			t.Fatalf("旧版操作不应影响新版行, got %+v", d)
		}
	}

	// 停用一台新版设备并作废它的会话，另一台不受影响
	// Redis 连不上时缓存删不掉，不能算停用失败
	redis.Init(&redis.Opt{AliasName: "default", Addrs: []string{"127.0.0.1:1"}, PoolSize: 1})
	if ok, err := DeactivateInstallDevice(100, installA, 0, false); err != nil || !ok {
		t.Fatalf("got %v %v", ok, err)
	}
	// 重新登录后（dv 已是 1），拿旧 dv 的重复登出不能再停用
	mustUpsert(t, 100, installA, "", "ios")
	if ok, err := DeactivateInstallDevice(100, installA, 0, false); err != nil || ok {
		t.Fatalf("旧 dv 不应停用, got %v %v", ok, err)
	}
	if d := readInstall(t, o, 100, installA); !d.IsActive || d.SessionVersion != 1 {
		t.Fatalf("重新登录后的会话不应受影响, got %+v", d)
	}
	if ok, err := DeactivateInstallDevice(100, installA, 1, false); err != nil || !ok {
		t.Fatalf("got %v %v", ok, err)
	}
	if d := readInstall(t, o, 100, installA); d.IsActive || d.PushToken != "" || d.SessionVersion != 2 {
		t.Fatalf("got %+v", d)
	}
	if d := readInstall(t, o, 100, installB); !d.IsActive || d.PushToken != "tk-b" || d.SessionVersion != 0 {
		t.Fatalf("另一台不应受影响, got %+v", d)
	}
}

// 同一个推送 token 只留在最后写入的行，同账号的行也要清
func TestPushToken_OnlyLastWriterKeepsIt(t *testing.T) {
	o := setupDeviceTestDB(t)
	const token = "tk-shared"
	if _, err := RegisterOrUpdateDevice(100, "default-device", "旧版", "ios", "", token); err != nil {
		t.Fatal(err)
	}
	mustUpsert(t, 100, installA, "", "ios")
	mustUpsert(t, 100, installB, "", "ios")
	mustUpsert(t, 200, installA, "", "ios")

	assertOwner := func(step string, userID int64, installID string) {
		t.Helper()
		if n := countActiveWithToken(t, o, token); n != 1 {
			t.Fatalf("%s: 应只有一行持有 token, got %d", step, n)
		}
		if d := readInstall(t, o, userID, installID); d.PushToken != token || !d.IsActive {
			t.Fatalf("%s: 最后写入的行应持有 token, got %+v", step, d)
		}
	}
	if _, err := RegisterInstallDevice(100, InstallSession{InstallID: installA}, "", "ios", "", token); err != nil {
		t.Fatal(err)
	}
	assertOwner("旧版行到新版行", 100, installA)
	if err := UpdateInstallPushToken(100, InstallSession{InstallID: installB}, "ios", "", token); err != nil {
		t.Fatal(err)
	}
	assertOwner("同账号两台", 100, installB)
	if err := UpdateInstallPushToken(200, InstallSession{InstallID: installA}, "ios", "", token); err != nil {
		t.Fatal(err)
	}
	assertOwner("换账号", 200, installA)

	// 被摘掉 token 的新版行仍在用，否则会从登录设备列表里消失；旧版行照旧停用
	for _, id := range []string{installA, installB} {
		if d := readInstall(t, o, 100, id); !d.IsActive || d.PushToken != "" || d.SessionVersion != 0 {
			t.Fatalf("新版行只应清掉 token, got %+v", d)
		}
	}
	if n := queryIntForTest(t, o, `SELECT COUNT(*) FROM devices WHERE install_id IS NULL AND is_active = 0 AND push_token = ''`); n != 1 {
		t.Fatal("旧版行应停用")
	}
}

// 两个账号同时写同一个 token：行锁各锁各的用户，唯一归属靠写入后加锁清理
func TestPushToken_ConcurrentAcrossUsers(t *testing.T) {
	o := setupDeviceTestDB(t)
	mustUpsert(t, 100, installA, "", "ios")
	mustUpsert(t, 200, installA, "", "ios")
	for round := 0; round < 30; round++ {
		execForTest(t, o, `UPDATE devices SET push_token = '', is_active = 1`)
		start, ch := make(chan struct{}), make(chan error, 2)
		for _, uid := range []int64{100, 200} {
			go func() {
				<-start
				ch <- UpdateInstallPushToken(uid, InstallSession{InstallID: installA}, "ios", "", "tk-race")
			}()
		}
		close(start)
		for i := 0; i < 2; i++ {
			if err := <-ch; err != nil {
				t.Fatalf("第 %d 轮写入失败: %v", round, err)
			}
		}
		if n := countActiveWithToken(t, o, "tk-race"); n != 1 {
			t.Fatalf("第 %d 轮: 应只有一行持有 token, got %d", round, n)
		}
	}
}

func TestRegisterInstallDevice(t *testing.T) {
	o := setupDeviceTestDB(t)
	if _, err := RegisterInstallDevice(100, InstallSession{InstallID: installA}, "", "ios", "", "tk"); !errors.Is(err, ErrTokenVersionChanged) {
		t.Fatalf("没有设备行时 err got %v, want ErrTokenVersionChanged", err)
	}
	mustUpsert(t, 100, installA, "", "macos")
	if _, err := RegisterInstallDevice(100, InstallSession{InstallID: installA}, "Mac", "macos", "apns", "tk"); err != nil {
		t.Fatal(err)
	}
	if d := readInstall(t, o, 100, installA); d.PushToken != "" || d.DeviceName != "Mac" {
		t.Fatalf("macos 的推送 token 应忽略, got %+v", d)
	}
}

func TestTouchDeviceLastSeen(t *testing.T) {
	o := setupDeviceTestDB(t)
	mustUpsert(t, 100, installA, "", "ios")
	mustUpsert(t, 100, installB, "", "ios")
	seedDevice(t, o, 100, "ios", "")
	touched := func(cond string) int {
		return queryIntForTest(t, o, `SELECT COUNT(*) FROM devices WHERE last_seen_at IS NOT NULL AND `+cond)
	}
	if err := TouchDeviceLastSeen(100, installA); err != nil {
		t.Fatal(err)
	}
	if touched("install_id = '"+installA+"'") != 1 || touched("1 = 1") != 1 {
		t.Fatal("应只更新当前设备号那一行")
	}
	if err := TouchDeviceLastSeen(100, "default-device"); err != nil {
		t.Fatal(err)
	}
	if touched("install_id IS NULL") != 1 || touched("1 = 1") != 2 {
		t.Fatal("旧版连接应只更新旧版行")
	}
}

func TestBindInstallDevice(t *testing.T) {
	o := setupDeviceTestDB(t)
	d, err := BindInstallDevice(100, 0, installA, "x", "ios")
	if err != nil {
		t.Fatal(err)
	}
	if got := readInstall(t, o, 100, installA); got.ID != d.ID || got.IdentityFP != "" {
		t.Fatalf("got %+v", got)
	}
	// 期间改过密码或重置过身份（token_version 变了）：不再写设备行
	execForTest(t, o, `UPDATE users SET token_version = 1 WHERE id = 100`)
	if _, err := BindInstallDevice(100, 0, installA, "新名字", "ios"); !errors.Is(err, ErrTokenVersionChanged) {
		t.Fatalf("err got %v, want ErrTokenVersionChanged", err)
	}
	if got := readInstall(t, o, 100, installA); got.DeviceName != "x" {
		t.Fatalf("被拒绝时不应写设备行, got %q", got.DeviceName)
	}
}

func TestDeviceSessionVersion_CacheAndInvalidate(t *testing.T) {
	o := setupDeviceTestDB(t)
	addr := os.Getenv("TEST_REDIS_ADDR")
	if addr == "" {
		t.Skip("未设置 TEST_REDIS_ADDR")
	}
	redis.Init(&redis.Opt{AliasName: "default", Addrs: []string{addr}, DB: testenv.RedisDB(), PoolSize: 5})
	_ = InvalidateDeviceSessionCache(100, installA)
	t.Cleanup(func() { _ = InvalidateDeviceSessionCache(100, installA) })

	if _, err := GetDeviceSessionVersion(100, installA); !errors.Is(err, ErrDeviceNotFound) {
		t.Fatalf("err got %v, want ErrDeviceNotFound", err)
	}
	mustUpsert(t, 100, installA, "", "ios")
	want := func(v int) {
		t.Helper()
		if got, err := GetDeviceSessionVersion(100, installA); err != nil || got != v {
			t.Fatalf("got %d %v, want %d", got, err, v)
		}
	}
	want(0)
	execForTest(t, o, `UPDATE devices SET session_version = 1`)
	want(0) // 还在读缓存
	if err := InvalidateDeviceSessionCache(100, installA); err != nil {
		t.Fatal(err)
	}
	want(1)
}

func TestInstallIDAndDeviceName(t *testing.T) {
	for id, want := range map[string]bool{
		installA: true, "0123456789abcdef0123456789abcdef": true, "": false, "default-device": false,
		strings.ToUpper(installA): false, installA[1:]: false, installA + "a": false, installA + "\n": false,
	} {
		if IsValidInstallID(id) != want {
			t.Errorf("IsValidInstallID(%q) want %v", id, want)
		}
	}
	if got := NormalizeDeviceName(" 我的\n iPhone\x00\u202e "); got != "我的 iPhone" {
		t.Errorf("got %q", got)
	}
	if got := NormalizeDeviceName(strings.Repeat("长", 150)); len([]rune(got)) != 100 {
		t.Errorf("应截断到 100 个字符, got %d", len([]rune(got)))
	}
}

// /devices/list 直接返回 Device，新加的列不能出现在旧版客户端的响应里
func TestDeviceJSON_HidesNewColumns(t *testing.T) {
	id := installA
	b, err := json.Marshal(Device{InstallID: &id, SessionVersion: 3, IdentityFP: "fp-secret"})
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]interface{}
	if err := json.Unmarshal(b, &m); err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"install_id", "InstallID", "session_version", "SessionVersion", "identity_fp", "IdentityFP"} {
		if _, ok := m[k]; ok {
			t.Errorf("响应里不应有 %s", k)
		}
	}
}
