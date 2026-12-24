// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// Package testenv 集成测试的公共配置，只给 _test.go 用。
package testenv

import (
	"os"
	"strconv"
)

// RedisDB 集成测试用的 Redis 库号，默认 15，用 TEST_REDIS_DB 指定。
// 几份测试同时跑时各用一个库号，另外还要各用一个 MySQL 库（TEST_MYSQL_DSN）。
func RedisDB() int {
	v := os.Getenv("TEST_REDIS_DB")
	if v == "" {
		return 15
	}
	n, err := strconv.Atoi(v)
	if err != nil || n < 0 {
		panic("TEST_REDIS_DB 不是合法的库号: " + v)
	}
	return n
}
