// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// Package redis 是 go-redis 的一层薄封装：按配置建连接，调用时不用传 context。
package redis

import (
	"context"
	"net"
	"sync"
	"time"

	goredis "github.com/redis/go-redis/v9"
)

// Nil 键不存在时 Get 返回的错误。
const Nil = goredis.Nil

// Opt 对应 app.conf 里的 REDIS_CONFIG。
type Opt struct {
	AliasName    string   // 默认 default，同名再 Init 会替换
	IsCluster    bool     // false 时只用 Addrs[0]
	Addrs        []string // 必填
	Network      string   // 默认 tcp，集群不支持
	Username     string
	Password     string
	DB           int // 集群固定用 0
	PoolSize     int
	MinIdleConns int
	// Dialer 换掉默认的拨号方式，测试用
	Dialer func(ctx context.Context, network, addr string) (net.Conn, error) `json:"-"`
}

// Cli 包着一个 go-redis 客户端，可以并发使用。
type Cli struct{ c goredis.UniversalClient }

const defaultAlias = "default"

var (
	mu      sync.RWMutex
	clients = map[string]*Cli{}
)

// Init 建立连接，在启动时调用一次。这里不探测连通性，连不上时由各个命令返回错误。
func Init(opt *Opt) {
	addrs := opt.Addrs
	if len(addrs) == 0 || addrs[0] == "" {
		panic("redis: 没有配置 Addrs") // 不猜默认地址，免得连错实例
	}
	var c goredis.UniversalClient
	if opt.IsCluster {
		c = goredis.NewClusterClient(&goredis.ClusterOptions{
			Addrs: addrs, Username: opt.Username, Password: opt.Password,
			PoolSize: opt.PoolSize, MinIdleConns: opt.MinIdleConns, Dialer: opt.Dialer,
		})
	} else {
		c = goredis.NewClient(&goredis.Options{
			Network: opt.Network, Addr: addrs[0], Username: opt.Username, Password: opt.Password,
			DB: opt.DB, PoolSize: opt.PoolSize, MinIdleConns: opt.MinIdleConns, Dialer: opt.Dialer,
		})
	}
	alias := opt.AliasName
	if alias == "" {
		alias = defaultAlias
	}
	mu.Lock()
	defer mu.Unlock()
	clients[alias] = &Cli{c}
}

// RDB 返回 Init 建好的客户端，不写名字就是 default；没有 Init 过会 panic。
func RDB(alias ...string) *Cli {
	name := defaultAlias
	if len(alias) > 0 {
		name = alias[0]
	}
	mu.RLock()
	defer mu.RUnlock()
	c := clients[name]
	if c == nil {
		panic("redis: 还没有初始化 " + name)
	}
	return c
}

var ctx = context.Background()

// Cli 返回底层的 go-redis 客户端，用于这里没有封装的命令。
func (r *Cli) Cli() goredis.UniversalClient { return r.c }

func (r *Cli) Get(key string) (string, error) { return r.c.Get(ctx, key).Result() }

// Set 不传过期时间就永久有效。
func (r *Cli) Set(key string, val any, expiration ...time.Duration) error {
	var ttl time.Duration
	if len(expiration) > 0 {
		ttl = expiration[0]
	}
	return r.c.Set(ctx, key, val, ttl).Err()
}

func (r *Cli) Del(keys ...string) (int64, error) { return r.c.Del(ctx, keys...).Result() }

// Exists 给出的键里至少有一个存在就是 true。
func (r *Cli) Exists(keys ...string) (bool, error) {
	n, err := r.c.Exists(ctx, keys...).Result()
	return n > 0, err
}

// Expire 按秒设置过期时间，要毫秒精度用 PExpire。
func (r *Cli) Expire(key string, ttl time.Duration) (bool, error) {
	return r.c.Expire(ctx, key, ttl).Result()
}

func (r *Cli) PExpire(key string, ttl time.Duration) (bool, error) {
	return r.c.PExpire(ctx, key, ttl).Result()
}

// TTL 键不存在返回 -2，没有过期时间返回 -1（与 go-redis 一致，不是秒数）。
func (r *Cli) TTL(key string) (time.Duration, error) { return r.c.TTL(ctx, key).Result() }

func (r *Cli) Keys(pattern string) ([]string, error) { return r.c.Keys(ctx, pattern).Result() }

func (r *Cli) Eval(script string, keys []string, args ...any) (any, error) {
	return r.c.Eval(ctx, script, keys, args...).Result()
}

func (r *Cli) LPush(key string, values ...any) (int64, error) {
	return r.c.LPush(ctx, key, values...).Result()
}

func (r *Cli) LRange(key string, start, stop int64) ([]string, error) {
	return r.c.LRange(ctx, key, start, stop).Result()
}

func (r *Cli) LLen(key string) (int64, error) { return r.c.LLen(ctx, key).Result() }

func (r *Cli) HExists(key, field string) (bool, error) { return r.c.HExists(ctx, key, field).Result() }

func (r *Cli) HMGet(key string, fields ...string) ([]any, error) {
	return r.c.HMGet(ctx, key, fields...).Result()
}
