// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// Package dbase 按配置把 MySQL 注册到 Beego ORM。
package dbase

import (
	"fmt"
	"net"
	"time"

	"github.com/beego/beego/v2/client/orm"
	"github.com/go-sql-driver/mysql"
)

const defaultAlias = "default"

// Opt 对应 app.conf 里的 MYSQL_CONFIG。
type Opt struct {
	AliasName         string // 默认 default
	DriverName        string // 只支持 mysql，留空也是它
	Host              string
	Port              string // 默认 3306
	User              string
	Password          string
	DBName            string
	SslMode           string // disable（默认）不加密，其余按 go-sql-driver 的 tls 参数：true、skip-verify、preferred
	MaxIdleConnes     int    // 默认 10
	MaxOpenConnes     int    // 默认 30
	MaxLifeTimeConnes int    // 秒，默认 3600
	SyncDB            bool   // 启动时按模型建缺少的表，不会删表
	OrmDebug          bool
}

func (o *Opt) dsn() string {
	c := mysql.NewConfig()
	c.User, c.Passwd, c.DBName = o.User, o.Password, o.DBName
	c.Net = "tcp"
	c.Addr = net.JoinHostPort(o.Host, or(o.Port, "3306"))
	c.Loc = time.Local
	c.ParseTime = true
	c.Params = map[string]string{"charset": "utf8mb4"}
	if o.SslMode != "" && o.SslMode != "disable" {
		c.TLSConfig = o.SslMode
	}
	return c.FormatDSN()
}

// Init 注册数据库，连不上就 panic，不让服务带着坏配置启动。
func Init(opt *Opt) {
	if opt.DriverName != "" && opt.DriverName != "mysql" {
		panic(fmt.Sprintf("dbase: 不支持的数据库 %q", opt.DriverName))
	}
	alias := or(opt.AliasName, defaultAlias)
	err := orm.RegisterDataBase(alias, "mysql", opt.dsn(),
		orm.MaxIdleConnections(orInt(opt.MaxIdleConnes, 10)),
		orm.MaxOpenConnections(orInt(opt.MaxOpenConnes, 30)),
		orm.ConnMaxLifetime(time.Duration(orInt(opt.MaxLifeTimeConnes, 3600))*time.Second))
	if err != nil {
		panic(fmt.Sprintf("dbase: 连接 MySQL 失败: %v", err))
	}
	if opt.OrmDebug {
		orm.Debug = true
	}
	if opt.SyncDB {
		if err := orm.RunSyncdb(alias, false, false); err != nil {
			panic(fmt.Sprintf("dbase: 建表失败: %v", err))
		}
	}
}

// Orm 返回默认库的 Ormer。
func Orm() orm.Ormer { return orm.NewOrm() }

func or(v, def string) string {
	if v == "" {
		return def
	}
	return v
}

func orInt(v, def int) int {
	if v <= 0 {
		return def
	}
	return v
}
