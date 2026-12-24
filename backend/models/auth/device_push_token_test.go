// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package auth

import (
	"os"
	"strings"
	"sync"
	"testing"

	"secure-chat/pkg/redis"

	"github.com/beego/beego/v2/client/orm"
	_ "github.com/go-sql-driver/mysql"
)

// 集成测试：推送 token 是设备级凭据，同一时刻只能挂在一台设备（一行）上。
// 需 TEST_MYSQL_DSN，未设则跳过。
//
// 覆盖的核心场景是线上实际发生的那个：A 登出（后端收不到任何通知）、
// B 在同一台手机登录，此前发给 A 的推送会弹在 B 的锁屏上。

var devicePushTestOnce sync.Once

func setupDeviceTestDB(t *testing.T) orm.Ormer {
	t.Helper()
	dsn := os.Getenv("TEST_MYSQL_DSN")
	if dsn == "" {
		t.Skip("未设置 TEST_MYSQL_DSN，跳过设备推送 token 测试")
	}
	// 本文件会 DROP TABLE devices。DSN 完全来自环境变量，万一有人把正式库的
	// DSN 导进来跑 go test，全站推送凭据就没了。要求库名里带 test 作为机械保证。
	if !strings.Contains(dsn, "test") {
		t.Fatalf("TEST_MYSQL_DSN 的库名必须含 test（本测试会 DROP TABLE devices），当前 DSN 不符合")
	}
	devicePushTestOnce.Do(func() {
		if err := orm.RegisterDataBase("default", "mysql", dsn); err != nil {
			t.Fatalf("注册测试库失败: %v", err)
		}
	})
	o := orm.NewOrm()
	for _, stmt := range []string{
		`DROP TABLE IF EXISTS devices`,
		// 迁移 021 完成之后的结构：旧的 (user_id, device_type) 唯一键已删，
		// 旧版行的防重只靠 users 行锁，测试里不能留着旧键兜底。
		// 其余列按 ORM tag 和 012 迁移反推——仓库里两份 devices 建表脚本是 PG 方言且互相矛盾，
		// 没有可直接对照的 MySQL DDL。
		`CREATE TABLE devices (
			id BIGINT PRIMARY KEY AUTO_INCREMENT,
			user_id BIGINT NOT NULL,
			device_id VARCHAR(100) NOT NULL,
			device_name VARCHAR(100) NULL,
			device_type VARCHAR(50) NULL,
			push_provider VARCHAR(20) NOT NULL DEFAULT 'auto',
			push_token VARCHAR(500) NULL,
			is_active TINYINT(1) NOT NULL DEFAULT 1,
			created_at DATETIME NOT NULL,
			updated_at DATETIME NOT NULL,
			last_seen_at DATETIME NULL,
			install_id CHAR(32) NULL,
			session_version INT NOT NULL DEFAULT 0,
			identity_fp VARCHAR(16) NOT NULL DEFAULT '',
			voip_token VARCHAR(200) NOT NULL DEFAULT '',
			call_push TINYINT NOT NULL DEFAULT 0,
			UNIQUE KEY uk_devices_user_install (user_id, install_id),
			KEY idx_devices_push_token (push_token),
			KEY idx_devices_voip_token (voip_token)
		) ENGINE=InnoDB`,
		`DROP TABLE IF EXISTS users`,
		`CREATE TABLE users (id BIGINT PRIMARY KEY AUTO_INCREMENT, token_version INT NOT NULL DEFAULT 0) ENGINE=InnoDB`,
		`INSERT INTO users (id) VALUES (100), (200), (300)`,
	} {
		if _, err := o.Raw(stmt).Exec(); err != nil {
			t.Fatalf("建表失败: %v\nSQL: %s", err, stmt)
		}
	}
	return o
}

// seedDevice 直接插一行活跃设备，模拟"某账号已在某台机器上登录过"
func seedDevice(t *testing.T, o orm.Ormer, userID int64, deviceType, pushToken string) {
	t.Helper()
	_, err := o.Raw(`INSERT INTO devices
		(user_id, device_id, device_name, device_type, push_provider, push_token, is_active, created_at, updated_at)
		VALUES (?, 'default-device', 'iPhone', ?, 'apns', ?, 1, NOW(), NOW())`,
		userID, deviceType, pushToken).Exec()
	if err != nil {
		t.Fatalf("插入设备失败: %v", err)
	}
}

func releaseForTest(o orm.Ormer, owner *Device, pushToken string) error {
	tx, err := o.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.RollbackUnlessCommit() }()
	if err := releasePushTokenFromOtherDevices(tx, owner, pushToken); err != nil {
		return err
	}
	return tx.Commit()
}

type deviceRow struct {
	PushToken string
	IsActive  bool
}

func readDevice(t *testing.T, o orm.Ormer, userID int64, deviceType string) deviceRow {
	t.Helper()
	var r deviceRow
	err := o.Raw(`SELECT push_token, is_active FROM devices WHERE user_id = ? AND device_type = ?`,
		userID, deviceType).QueryRow(&r)
	if err != nil {
		t.Fatalf("查设备失败 (user=%d type=%s): %v", userID, deviceType, err)
	}
	return r
}

func countActiveWithToken(t *testing.T, o orm.Ormer, token string) int {
	t.Helper()
	var n int
	if err := o.Raw(`SELECT COUNT(*) FROM devices WHERE push_token = ? AND is_active = 1`, token).
		QueryRow(&n); err != nil {
		t.Fatalf("计数失败: %v", err)
	}
	return n
}

// ⚠️ 本次改动唯一的灾难性失败模式：空 token 漏守卫时，Filter("push_token", "")
// 会命中线上每一台冷启动尚未拿到 token 的设备，把它们全部停用。
func TestReleasePushToken_EmptyTokenTouchesNothing(t *testing.T) {
	o := setupDeviceTestDB(t)
	// 三台设备都还没拿到 token（iOS 冷启动的真实状态）
	seedDevice(t, o, 100, "ios", "")
	seedDevice(t, o, 200, "ios", "")
	seedDevice(t, o, 300, "android", "")

	if err := releaseForTest(o, &Device{UserID: 999}, ""); err != nil {
		t.Fatalf("空 token 不该报错: %v", err)
	}
	for _, c := range []struct {
		uid int64
		typ string
	}{{100, "ios"}, {200, "ios"}, {300, "android"}} {
		if got := readDevice(t, o, c.uid, c.typ); !got.IsActive {
			t.Fatalf("user %d 的 %s 设备被误停用", c.uid, c.typ)
		}
	}

	// 纯空白串同理（TrimSpace 之后仍是空）
	if err := releaseForTest(o, &Device{UserID: 999}, "   "); err != nil {
		t.Fatalf("纯空白 token 不该报错: %v", err)
	}
	for _, c := range []struct {
		uid int64
		typ string
	}{{100, "ios"}, {200, "ios"}, {300, "android"}} {
		if got := readDevice(t, o, c.uid, c.typ); !got.IsActive {
			t.Fatalf("user %d 的 %s 设备被纯空白 token 误停用", c.uid, c.typ)
		}
	}
}

// 生产历史行的 push_token 是 NULL（012 迁移的 ADD COLUMN 没给 DEFAULT），
// 而 seedDevice 只能产生空串，所以"无 token"在库里有两种表示。
// 这条用例把 NULL 那种也钉住：无论释放空 token 还是释放一个真 token，都不能碰到它。
func TestReleasePushToken_NullTokenRowsUntouched(t *testing.T) {
	o := setupDeviceTestDB(t)
	if _, err := o.Raw(`INSERT INTO devices
		(user_id, device_id, device_name, device_type, push_provider, push_token, is_active, created_at, updated_at)
		VALUES (100, 'default-device', 'iPhone', 'ios', 'apns', NULL, 1, NOW(), NOW())`).Exec(); err != nil {
		t.Fatalf("插入 NULL token 设备失败: %v", err)
	}

	if err := releaseForTest(o, &Device{UserID: 200}, ""); err != nil {
		t.Fatalf("释放空 token 不该报错: %v", err)
	}
	if got := readDevice(t, o, 100, "ios"); !got.IsActive {
		t.Fatalf("NULL token 的行被空 token 误停用, got %+v", got)
	}

	if err := releaseForTest(o, &Device{UserID: 200}, "apns-token-REAL"); err != nil {
		t.Fatalf("释放真 token 不该报错: %v", err)
	}
	if got := readDevice(t, o, 100, "ios"); !got.IsActive {
		t.Fatalf("NULL token 的行被别的 token 误停用, got %+v", got)
	}
}

func TestReleasePushToken_ReleasesOtherUserKeepsMine(t *testing.T) {
	o := setupDeviceTestDB(t)
	const token = "apns-token-SHARED"
	seedDevice(t, o, 100, "ios", token)   // 别人的（A）
	seedDevice(t, o, 200, "ios", token)   // 自己的（B，同一台机器换账号）
	seedDevice(t, o, 300, "ios", "other") // 不相干的 token

	owner := &Device{}
	if err := legacyDeviceQuery(o, 200, "ios").One(owner); err != nil {
		t.Fatal(err)
	}
	if err := releaseForTest(o, owner, token); err != nil {
		t.Fatalf("释放失败: %v", err)
	}

	// A：停用且 token 清空 —— 发给 A 的推送不再投到这台机器
	if got := readDevice(t, o, 100, "ios"); got.IsActive || got.PushToken != "" {
		t.Fatalf("A 的设备应停用且无 token, got %+v", got)
	}
	// B：自己的行一个字段都不能动（按行 id 排除）
	if got := readDevice(t, o, 200, "ios"); !got.IsActive || got.PushToken != token {
		t.Fatalf("B 自己的设备不该被影响, got %+v", got)
	}
	// 不相干的 token 不受影响
	if got := readDevice(t, o, 300, "ios"); !got.IsActive || got.PushToken != "other" {
		t.Fatalf("其他 token 的设备不该被影响, got %+v", got)
	}
	if n := countActiveWithToken(t, o, token); n != 1 {
		t.Fatalf("同一个 token 最多只能有 1 台活跃设备, got %d", n)
	}
}

// 用户报的现象，端到端复现：A 登录 → A"登出"（后端什么都没收到）→ B 在同一台手机登录
func TestRegisterDevice_SecondAccountTakesOverToken(t *testing.T) {
	o := setupDeviceTestDB(t)
	const token = "apns-token-SAME-PHONE"

	// A 登录并上报 token（走 Insert 分支）
	if _, err := RegisterOrUpdateDevice(100, "default-device", "iPhone", "ios", "apns", token); err != nil {
		t.Fatalf("A 注册设备失败: %v", err)
	}
	// A 登出：客户端只清本地，后端一无所知，所以这里什么都不做。
	// B 在同一台手机登录，拿到的是同一个 APNs token（Insert 分支，B 此前没有设备行）
	if _, err := RegisterOrUpdateDevice(200, "default-device", "iPhone", "ios", "apns", token); err != nil {
		t.Fatalf("B 注册设备失败: %v", err)
	}

	if got := readDevice(t, o, 100, "ios"); got.IsActive || got.PushToken != "" {
		t.Fatalf("A 的设备应被摘掉（否则发给 A 的推送会弹在 B 的锁屏上）, got %+v", got)
	}
	if got := readDevice(t, o, 200, "ios"); !got.IsActive || got.PushToken != token {
		t.Fatalf("B 应持有该 token, got %+v", got)
	}
	if n := countActiveWithToken(t, o, token); n != 1 {
		t.Fatalf("同一个 token 只能有 1 台活跃设备, got %d", n)
	}
}

// Update 分支：B 之前登录过（有设备行），再次登录时拿到 A 手上那个 token
func TestRegisterDevice_UpdateBranchAlsoTakesOver(t *testing.T) {
	o := setupDeviceTestDB(t)
	const token = "apns-token-REUSED"
	seedDevice(t, o, 100, "ios", token) // A 占着
	seedDevice(t, o, 200, "ios", "")    // B 有行但还没 token（冷启动空注册过）

	if _, err := RegisterOrUpdateDevice(200, "default-device", "iPhone", "ios", "apns", token); err != nil {
		t.Fatalf("B 更新设备失败: %v", err)
	}

	if got := readDevice(t, o, 100, "ios"); got.IsActive || got.PushToken != "" {
		t.Fatalf("A 的设备应被摘掉, got %+v", got)
	}
	if got := readDevice(t, o, 200, "ios"); !got.IsActive || got.PushToken != token {
		t.Fatalf("B 应持有该 token, got %+v", got)
	}
}

// iOS 真实链路：先空注册、拿到 APNs token 后走 UpdateDevicePushToken 补传
func TestUpdateDevicePushToken_AlsoTakesOver(t *testing.T) {
	o := setupDeviceTestDB(t)
	const token = "apns-token-LATE-REPORT"
	seedDevice(t, o, 100, "ios", token) // A 占着
	seedDevice(t, o, 200, "ios", "")    // B 空注册完成

	if err := UpdateDevicePushToken(200, "ios", "apns", token); err != nil {
		t.Fatalf("B 补传 token 失败: %v", err)
	}

	if got := readDevice(t, o, 100, "ios"); got.IsActive || got.PushToken != "" {
		t.Fatalf("A 的设备应被摘掉, got %+v", got)
	}
	if got := readDevice(t, o, 200, "ios"); !got.IsActive || got.PushToken != token {
		t.Fatalf("B 应持有该 token, got %+v", got)
	}
}

// 空注册不能牵连别人：B 冷启动上报空 token 时，A 的设备不该被停用
func TestRegisterDevice_EmptyTokenDoesNotTouchOthers(t *testing.T) {
	o := setupDeviceTestDB(t)
	const token = "apns-token-A-ONLY"
	seedDevice(t, o, 100, "ios", token)

	if _, err := RegisterOrUpdateDevice(200, "default-device", "iPhone", "ios", "apns", ""); err != nil {
		t.Fatalf("B 空注册失败: %v", err)
	}

	if got := readDevice(t, o, 100, "ios"); !got.IsActive || got.PushToken != token {
		t.Fatalf("B 上报空 token 不该影响 A, got %+v", got)
	}
}

func TestDeactivateDevice_ClearsPushToken(t *testing.T) {
	o := setupDeviceTestDB(t)
	seedDevice(t, o, 100, "ios", "apns-token-LOGOUT")
	seedDevice(t, o, 100, "android", "fcm-token-KEEP")

	if err := DeactivateDevice(100, "ios"); err != nil {
		t.Fatalf("停用设备失败: %v", err)
	}

	if got := readDevice(t, o, 100, "ios"); got.IsActive || got.PushToken != "" {
		t.Fatalf("停用后应无 token 且不活跃, got %+v", got)
	}
	// 只停指定平台，同账号另一台设备不受影响
	if got := readDevice(t, o, 100, "android"); !got.IsActive || got.PushToken != "fcm-token-KEEP" {
		t.Fatalf("另一平台的设备不该被影响, got %+v", got)
	}
}

// seedCallPush 给一行写上推送 token 和来电推送能力
func seedCallPush(t *testing.T, o orm.Ormer, id int64) {
	t.Helper()
	execForTest(t, o, `UPDATE devices SET push_token = CONCAT('tk-', id), voip_token = 'aabb', call_push = 1, is_active = 1 WHERE id = ?`, id)
}

func TestUpdateInstallCallPush(t *testing.T) {
	o := setupDeviceTestDB(t)
	ios := mustUpsert(t, 100, installA, "iPhone", "ios")
	mustUpsert(t, 100, installB, "Pixel", "android")
	mustUpsert(t, 200, installA, "Mac", "macos")
	str := func(s string) *string { return &s }
	num := func(n int) *int { return &n }
	check := func(step string, userID int64, installID, voip string, callPush int) {
		t.Helper()
		if d := readInstall(t, o, userID, installID); d.VoIPToken != voip || d.CallPush != callPush {
			t.Errorf("%s: voip=%q call_push=%d，应为 %q / %d", step, d.VoIPToken, d.CallPush, voip, callPush)
		}
	}
	update := func(userID int64, installID string, u CallPushUpdate) {
		t.Helper()
		if err := UpdateInstallCallPush(userID, InstallSession{InstallID: installID}, u); err != nil {
			t.Fatal(err)
		}
	}

	update(100, installA, CallPushUpdate{VoIPToken: str(" aabb "), CallPush: num(1)})
	check("上报", 100, installA, "aabb", 1)
	check("同账号的另一台不受影响", 100, installB, "", 0)
	update(100, installA, CallPushUpdate{})
	check("都没上报", 100, installA, "aabb", 1)
	update(100, installA, CallPushUpdate{CallPush: num(2)})
	check("只上报 call_push", 100, installA, "aabb", 2)
	update(100, installA, CallPushUpdate{VoIPToken: str("")})
	check("清空 voip_token", 100, installA, "", 2)
	update(100, installA, CallPushUpdate{CallPush: num(0)})
	check("清空 call_push", 100, installA, "", 0)

	update(100, installB, CallPushUpdate{VoIPToken: str("aabb"), CallPush: num(1)})
	check("安卓不存 voip_token", 100, installB, "", 1)
	update(200, installA, CallPushUpdate{VoIPToken: str("aabb"), CallPush: num(1)})
	check("电脑不接推送", 200, installA, "", 0)

	// 只更新推送 token、重新注册、重新登录都不改这两列
	seedCallPush(t, o, ios.ID)
	if err := UpdateInstallPushToken(100, InstallSession{InstallID: installA}, "ios", "", "tk-new"); err != nil {
		t.Fatal(err)
	}
	if _, err := RegisterInstallDevice(100, InstallSession{InstallID: installA}, "", "ios", "", "tk-new"); err != nil {
		t.Fatal(err)
	}
	mustUpsert(t, 100, installA, "iPhone", "ios")
	check("旧接口路径", 100, installA, "aabb", 1)

	execForTest(t, o, `UPDATE devices SET session_version = 5 WHERE id = ?`, ios.ID)
	if err := UpdateInstallCallPush(100, InstallSession{InstallID: installA}, CallPushUpdate{CallPush: num(0)}); err != ErrTokenVersionChanged {
		t.Errorf("会话已失效应拒绝, got %v", err)
	}
	check("会话已失效", 100, installA, "aabb", 1)
}

// 清 push_token 的每条路径都要一起清掉来电推送能力，否则退出登录后来电仍会让这台手机响
func TestCallPushClearedWithPushToken(t *testing.T) {
	// 退出登录会删会话缓存，连不上不算失败
	redis.Init(&redis.Opt{AliasName: "default", Addrs: []string{"127.0.0.1:1"}, PoolSize: 1})
	session := InstallSession{InstallID: installB}
	for name, clear := range map[string]func(token string) error{
		"新版停推送": func(string) error { return ClearInstallPushToken(100, installA) },
		"新版退出登录": func(string) error {
			_, err := DeactivateInstallDevice(100, installA, 0, false)
			return err
		},
		"移除设备": func(string) error {
			return RemoveInstallDevice(RemoveInstallDeviceParams{UserID: 100, CallerDeviceID: installB, TargetID: installA})
		},
		"推送 token 被别的设备拿走": func(token string) error { return UpdateInstallPushToken(100, session, "ios", "", token) },
	} {
		t.Run(name, func(t *testing.T) {
			o := setupDeviceTestDB(t)
			d := mustUpsert(t, 100, installA, "iPhone", "ios")
			other := mustUpsert(t, 100, installB, "iPhone", "ios")
			seedCallPush(t, o, d.ID)
			seedCallPush(t, o, other.ID)
			if err := clear(readInstall(t, o, 100, installA).PushToken); err != nil {
				t.Fatal(err)
			}
			if got := readInstall(t, o, 100, installA); got.PushToken != "" || got.VoIPToken != "" || got.CallPush != 0 {
				t.Errorf("没有清干净: push=%q voip=%q call_push=%d", got.PushToken, got.VoIPToken, got.CallPush)
			}
			if got := readInstall(t, o, 100, installB); got.VoIPToken != "aabb" || got.CallPush != 1 {
				t.Errorf("另一台设备不该受影响: voip=%q call_push=%d", got.VoIPToken, got.CallPush)
			}
		})
	}

	t.Run("旧版停用", func(t *testing.T) {
		o := setupDeviceTestDB(t)
		seedDevice(t, o, 100, "ios", "tk")
		execForTest(t, o, `UPDATE devices SET voip_token = 'aabb', call_push = 1`)
		if err := DeactivateDevice(100, "ios"); err != nil {
			t.Fatal(err)
		}
		if n := queryIntForTest(t, o, `SELECT COUNT(*) FROM devices WHERE voip_token = '' AND call_push = 0`); n != 1 {
			t.Error("没有清干净")
		}
	})
}

// 换账号且新账号没给通知权限：新账号只有 voip_token，旧账号那行必须一起失去全部推送凭据
func TestUpdateInstallCallPush_TakesOverVoIPToken(t *testing.T) {
	o := setupDeviceTestDB(t)
	str := func(s string) *string { return &s }
	one := 1
	old := mustUpsert(t, 100, installA, "iPhone", "ios")
	sameAccount := mustUpsert(t, 200, installB, "iPhone", "ios")
	seedCallPush(t, o, old.ID)
	seedCallPush(t, o, sameAccount.ID)
	other := mustUpsert(t, 300, installA, "iPhone", "ios") // 不相干的手机
	execForTest(t, o, `UPDATE devices SET push_token = 'tk', voip_token = 'ccdd', call_push = 1 WHERE id = ?`, other.ID)
	noToken := mustUpsert(t, 300, installB, "Pixel", "android") // 没有 voip_token 的手机
	execForTest(t, o, `UPDATE devices SET push_token = 'fcm', call_push = 1 WHERE id = ?`, noToken.ID)

	mustUpsert(t, 200, installA, "iPhone", "ios")
	session := InstallSession{InstallID: installA}
	if _, err := RegisterInstallDevice(200, session, "", "ios", "", ""); err != nil {
		t.Fatal(err)
	}
	// 清空和不传都不能碰别的行
	for _, u := range []CallPushUpdate{{VoIPToken: str("")}, {CallPush: &one}} {
		if err := UpdateInstallCallPush(200, session, u); err != nil {
			t.Fatal(err)
		}
	}
	if n := queryIntForTest(t, o, `SELECT COUNT(*) FROM devices WHERE push_token <> '' AND call_push = 1`); n != 4 {
		t.Fatalf("空 token 动了别的设备，剩 %d 台", n)
	}

	if err := UpdateInstallCallPush(200, session, CallPushUpdate{VoIPToken: str("aabb"), CallPush: &one}); err != nil {
		t.Fatal(err)
	}
	for _, d := range []*Device{readInstall(t, o, 100, installA), readInstall(t, o, 200, installB)} {
		if d.PushToken != "" || d.VoIPToken != "" || d.CallPush != 0 || !d.IsActive {
			t.Errorf("用户 %d 的旧行: push=%q voip=%q call_push=%d active=%v", d.UserID, d.PushToken, d.VoIPToken, d.CallPush, d.IsActive)
		}
	}
	if d := readInstall(t, o, 200, installA); d.VoIPToken != "aabb" || d.CallPush != 1 {
		t.Errorf("新账号应持有 token: %q %d", d.VoIPToken, d.CallPush)
	}
	if n := queryIntForTest(t, o, `SELECT COUNT(*) FROM devices WHERE user_id = 300 AND push_token <> '' AND call_push = 1`); n != 2 {
		t.Errorf("不相干的设备受影响，剩 %d 台", n)
	}
}

// 两个账号同时上报同一个 voip_token，最后只能剩一行
func TestUpdateInstallCallPush_ConcurrentTakeover(t *testing.T) {
	o := setupDeviceTestDB(t)
	mustUpsert(t, 100, installA, "", "ios")
	mustUpsert(t, 200, installA, "", "ios")
	token := "aabb"
	for round := 0; round < 20; round++ {
		execForTest(t, o, `UPDATE devices SET voip_token = ''`)
		var wg sync.WaitGroup
		for _, uid := range []int64{100, 200} {
			wg.Add(1)
			go func() {
				defer wg.Done()
				if err := UpdateInstallCallPush(uid, InstallSession{InstallID: installA}, CallPushUpdate{VoIPToken: &token}); err != nil {
					t.Error(err)
				}
			}()
		}
		wg.Wait()
		if n := queryIntForTest(t, o, `SELECT COUNT(*) FROM devices WHERE voip_token = 'aabb'`); n != 1 {
			t.Fatalf("第 %d 轮剩 %d 行", round, n)
		}
	}
}

func TestClearOtherDevicesPush(t *testing.T) {
	for _, tc := range []struct {
		name, keep string
		want       []string // 还留着推送凭据的设备
	}{
		{"新版设备发起", installA, []string{"100/A", "200/A"}},
		{"旧版设备发起", "default-device", []string{"100/旧android", "100/旧ios", "200/A"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			o := setupDeviceTestDB(t)
			for _, d := range []*Device{mustUpsert(t, 100, installA, "A", "ios"), mustUpsert(t, 100, installB, "B", "ios"), mustUpsert(t, 200, installA, "A", "ios")} {
				seedCallPush(t, o, d.ID)
			}
			seedDevice(t, o, 100, "ios", "old1")
			seedDevice(t, o, 100, "android", "old2")
			execForTest(t, o, `UPDATE devices SET device_name = CONCAT('旧', device_type) WHERE install_id IS NULL`)
			if err := withUserRowLock(100, func(tx orm.TxOrmer, _ int) error { return ClearOtherDevicesPush(tx, 100, tc.keep) }); err != nil {
				t.Fatal(err)
			}
			var got []string
			if _, err := o.Raw(`SELECT CONCAT(user_id, '/', device_name) FROM devices WHERE push_token <> '' OR voip_token <> '' OR call_push <> 0 ORDER BY 1`).QueryRows(&got); err != nil {
				t.Fatal(err)
			}
			if strings.Join(got, ",") != strings.Join(tc.want, ",") {
				t.Errorf("got %v, want %v", got, tc.want)
			}
			if n := queryIntForTest(t, o, `SELECT COUNT(*) FROM devices WHERE is_active = 0`); n != 0 {
				t.Error("只清推送，不应停用")
			}
		})
	}
}

func TestClearVoIPToken(t *testing.T) {
	o := setupDeviceTestDB(t)
	d := mustUpsert(t, 100, installA, "", "ios")
	seedCallPush(t, o, d.ID)
	if err := ClearVoIPToken(d.ID, "old"); err != nil || readInstall(t, o, 100, installA).VoIPToken != "aabb" {
		t.Fatalf("刚换上的新 token 不能清, err=%v", err)
	}
	if err := ClearVoIPToken(d.ID, "aabb"); err != nil {
		t.Fatal(err)
	}
	if got := readInstall(t, o, 100, installA); got.VoIPToken != "" || got.PushToken == "" || got.CallPush != 1 {
		t.Errorf("只应清 voip_token: %+v", got)
	}
}
