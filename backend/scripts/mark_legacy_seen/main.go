// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// mark_legacy_seen 多端登录后端上线前执行一次：给还在用旧版客户端的用户预写 legacy_seen 标记。
//
// 新二进制只给有这个标记的用户入离线队列，而标记要等旧版客户端重连时才写。不预写的话，
// 从换二进制到用户重连之前，发给他的好友请求、删除通知等都不会入队，等于丢失。
//
// 用法（在 backend 目录下，读 conf/app.conf 里的数据库和 Redis 配置）：
//
//	go run ./scripts/mark_legacy_seen          只统计，不写
//	go run ./scripts/mark_legacy_seen -write   写入，30 天过期，已有标记的不动
//
// 要在迁移 021 第一步之后（需要 install_id 列）、换二进制之前执行，可以重复执行。
// 服务器上没有 Go 环境时，用编译后端的同一组参数编译本目录，把产物放到 conf 的上级目录运行。
package main

import (
	"flag"
	"fmt"
	"os"

	"secure-chat/services"
	"secure-chat/services/websocket"

	"github.com/beego/beego/v2/client/orm"
)

func main() {
	write := flag.Bool("write", false, "写入标记；不加只统计")
	flag.Parse()

	services.InitMySQL()
	services.InitRedis()
	if err := run(*write); err != nil {
		fmt.Fprintln(os.Stderr, "失败:", err)
		os.Exit(1)
	}
}

func run(write bool) error {
	var database string
	if err := orm.NewOrm().Raw(`SELECT DATABASE()`).QueryRow(&database); err != nil {
		return err
	}
	// 旧版行就是 install_id 为空的行
	var userIDs []int64
	if _, err := orm.NewOrm().Raw(
		`SELECT DISTINCT user_id FROM devices WHERE install_id IS NULL AND is_active = 1 ORDER BY user_id`,
	).QueryRows(&userIDs); err != nil {
		return err
	}

	queue := websocket.NewOfflineQueue(websocket.DefaultConfig().OfflineExpiration)
	marked, err := queue.CountLegacySeen(userIDs)
	if err != nil {
		return err
	}
	fmt.Printf("数据库 %s：有旧版在用设备的用户 %d 个，已有标记 %d 个，待写 %d 个\n", database, len(userIDs), marked, len(userIDs)-marked)
	if !write {
		fmt.Println("只统计，没有写入。确认后加 -write 执行")
		return nil
	}

	written := 0
	for _, id := range userIDs {
		ok, err := queue.SeedLegacySeen(id)
		if err != nil {
			return fmt.Errorf("已写入 %d 个后出错，可以重新执行: %w", written, err)
		}
		if ok {
			written++
		}
	}
	fmt.Printf("已写入 %d 个\n", written)
	return nil
}
