package services

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/beego/beego/v2/client/orm"
	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
	"github.com/go-redis/redis/v8"
	_ "github.com/lib/pq"

	"secure-chat/services/push"
)

// 全局数据库连接
var (
	DB          *sql.DB
	RedisClient *redis.Client
	redisCtx    = context.Background()
)

// PostgresConfig PostgreSQL 配置结构
type PostgresConfig struct {
	AliasName         string `json:"AliasName"`
	DriverName        string `json:"DriverName"`
	Host              string `json:"Host"`
	Port              string `json:"Port"`
	User              string `json:"User"`
	Password          string `json:"Password"`
	DBName            string `json:"DBName"`
	SslMode           string `json:"SslMode"`
	MaxIdleConnes     int    `json:"MaxIdleConnes"`
	MaxOpenConnes     int    `json:"MaxOpenConnes"`
	MaxLifeTimeConnes int    `json:"MaxLifeTimeConnes"`
	OrmDebug          bool   `json:"OrmDebug"`
}

// RedisConfig Redis 配置结构
type RedisConfig struct {
	AliasName    string   `json:"AliasName"`
	IsCluster    bool     `json:"IsCluster"`
	Addrs        []string `json:"Addrs"`
	Network      string   `json:"Network"`
	Username     string   `json:"Username"`
	Password     string   `json:"Password"`
	DB           int      `json:"DB"`
	PoolSize     int      `json:"PoolSize"`
	MinIdleConns int      `json:"MinIdleConns"`
}

// InitPostgreSQL 初始化 PostgreSQL
func InitPostgreSQL() {
	configStr := web.AppConfig.DefaultString("POSTGRES_CONFIG", "")
	if configStr == "" {
		logs.Error("[InitPostgreSQL] POSTGRES_CONFIG not found in app.conf")
		panic("POSTGRES_CONFIG not configured")
	}

	var config PostgresConfig
	err := json.Unmarshal([]byte(configStr), &config)
	if err != nil {
		logs.Error("[InitPostgreSQL] Failed to parse POSTGRES_CONFIG: %v", err)
		panic(err)
	}

	if err := initPostgres(&config); err != nil {
		logs.Error("[InitPostgreSQL] Failed to initialize: %v", err)
		panic(err)
	}

	// 初始化 Beego ORM
	if err := initBeegoORM(&config); err != nil {
		logs.Error("[InitPostgreSQL] Failed to initialize ORM: %v", err)
		panic(err)
	}
}

// initPostgres 初始化 PostgreSQL 连接
func initPostgres(c *PostgresConfig) error {
	// 设置默认值
	if c.SslMode == "" {
		c.SslMode = "disable"
	}
	if c.MaxIdleConnes == 0 {
		c.MaxIdleConnes = 5
	}
	if c.MaxOpenConnes == 0 {
		c.MaxOpenConnes = 25
	}

	// 构建连接字符串
	connStr := fmt.Sprintf("host=%s port=%s user=%s password=%s dbname=%s sslmode=%s",
		c.Host, c.Port, c.User, c.Password, c.DBName, c.SslMode)

	var err error
	DB, err = sql.Open("postgres", connStr)
	if err != nil {
		return fmt.Errorf("failed to open database: %w", err)
	}

	// 测试连接
	if err = DB.Ping(); err != nil {
		return fmt.Errorf("failed to ping database: %w", err)
	}

	// 设置连接池参数
	DB.SetMaxOpenConns(c.MaxOpenConnes)
	DB.SetMaxIdleConns(c.MaxIdleConnes)
	if c.MaxLifeTimeConnes > 0 {
		DB.SetConnMaxLifetime(time.Duration(c.MaxLifeTimeConnes) * time.Second)
	}

	logs.Info("[PostgreSQL] Connected successfully to %s:%s/%s", c.Host, c.Port, c.DBName)
	return nil
}

// initBeegoORM 初始化 Beego ORM
func initBeegoORM(c *PostgresConfig) error {
	// 注册数据库驱动
	dataSource := fmt.Sprintf("host=%s port=%s user=%s password=%s dbname=%s sslmode=%s",
		c.Host, c.Port, c.User, c.Password, c.DBName, c.SslMode)

	err := orm.RegisterDataBase(c.AliasName, "postgres", dataSource)
	if err != nil {
		return fmt.Errorf("failed to register database: %w", err)
	}

	// 设置调试模式
	if c.OrmDebug {
		orm.Debug = true
	}

	// 设置最大连接数
	orm.SetMaxIdleConns(c.AliasName, c.MaxIdleConnes)
	orm.SetMaxOpenConns(c.AliasName, c.MaxOpenConnes)

	logs.Info("[Beego ORM] Initialized successfully")
	return nil
}

// ClosePostgreSQL 关闭 PostgreSQL 连接
func ClosePostgreSQL() {
	if DB != nil {
		DB.Close()
		logs.Info("[PostgreSQL] Connection closed")
	}
}

// InitRedis 初始化 Redis
func InitRedis() {
	configStr := web.AppConfig.DefaultString("REDIS_CONFIG", "")
	if configStr == "" {
		logs.Error("[InitRedis] REDIS_CONFIG not found in app.conf")
		panic("REDIS_CONFIG not configured")
	}

	var config RedisConfig
	err := json.Unmarshal([]byte(configStr), &config)
	if err != nil {
		logs.Error("[InitRedis] Failed to parse REDIS_CONFIG: %v", err)
		panic(err)
	}

	if err := initRedis(&config); err != nil {
		logs.Error("[InitRedis] Failed to initialize: %v", err)
		panic(err)
	}
}

// initRedis 初始化 Redis 连接
func initRedis(c *RedisConfig) error {
	// 设置默认值
	if c.PoolSize == 0 {
		c.PoolSize = 10
	}
	if c.MinIdleConns == 0 {
		c.MinIdleConns = 5
	}
	if len(c.Addrs) == 0 {
		return fmt.Errorf("redis address is required")
	}

	// 判断是否为集群模式
	if c.IsCluster {
		// 集群模式
		clusterClient := redis.NewClusterClient(&redis.ClusterOptions{
			Addrs:        c.Addrs,
			Username:     c.Username,
			Password:     c.Password,
			PoolSize:     c.PoolSize,
			MinIdleConns: c.MinIdleConns,
		})

		// 测试连接
		_, err := clusterClient.Ping(redisCtx).Result()
		if err != nil {
			return fmt.Errorf("failed to connect to Redis cluster: %w", err)
		}

		logs.Warn("[Redis] Cluster mode not fully supported yet")
		return fmt.Errorf("cluster mode not supported")
	}

	// 单机模式
	RedisClient = redis.NewClient(&redis.Options{
		Addr:         c.Addrs[0],
		Username:     c.Username,
		Password:     c.Password,
		DB:           c.DB,
		PoolSize:     c.PoolSize,
		MinIdleConns: c.MinIdleConns,
	})

	// 测试连接
	_, err := RedisClient.Ping(redisCtx).Result()
	if err != nil {
		return fmt.Errorf("failed to connect to Redis: %w", err)
	}

	logs.Info("[Redis] Connected successfully to %s (DB: %d)", strings.Join(c.Addrs, ","), c.DB)
	return nil
}

// CloseRedis 关闭 Redis 连接
func CloseRedis() {
	if RedisClient != nil {
		RedisClient.Close()
		logs.Info("[Redis] Connection closed")
	}
}

// GetRedisContext 获取 Redis context
func GetRedisContext() context.Context {
	return redisCtx
}

// InitPushService 初始化推送服务
func InitPushService() {
	// 读取推送服务配置
	enabled := web.AppConfig.DefaultBool("push::enabled", false)

	if !enabled {
		logs.Info("[Push] 推送服务未启用")
		// 即使未启用，也要初始化一个空的 manager
		push.InitPushManager(&push.PushConfig{Enabled: false})
		return
	}

	config := &push.PushConfig{
		Enabled: enabled,

		// iOS APNs 配置
		APNsEnabled:    web.AppConfig.DefaultBool("push::apns_enabled", false),
		APNsKeyID:      web.AppConfig.DefaultString("push::apns_key_id", ""),
		APNsTeamID:     web.AppConfig.DefaultString("push::apns_team_id", ""),
		APNsKeyPath:    web.AppConfig.DefaultString("push::apns_key_path", ""),
		APNsBundleID:   web.AppConfig.DefaultString("push::apns_bundle_id", ""),
		APNsProduction: web.AppConfig.DefaultBool("push::apns_production", false),

		// 极光推送配置
		JPushEnabled:      web.AppConfig.DefaultBool("push::jpush_enabled", false),
		JPushAppKey:       web.AppConfig.DefaultString("push::jpush_app_key", ""),
		JPushMasterSecret: web.AppConfig.DefaultString("push::jpush_master_secret", ""),
	}

	if err := push.InitPushManager(config); err != nil {
		logs.Error("[Push] 推送服务初始化失败: %v", err)
		// 不 panic，继续运行但禁用推送
		push.InitPushManager(&push.PushConfig{Enabled: false})
	}
}
