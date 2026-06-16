package main

import (
	"log"

	_ "secure-chat/models" // 导入注册所有 ORM 模型
	_ "secure-chat/routers"
	"secure-chat/services"
	"secure-chat/services/push"
	"secure-chat/services/websocket"
	"secure-chat/utils"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
	"github.com/beego/beego/v2/server/web/context"
	_ "github.com/beego/beego/v2/server/web/session/redis" // Redis session provider
	"github.com/beego/i18n"
)

func main() {
	// 初始化
	initLogger()

	// 加载 JWT 签名密钥（未配置则拒绝启动）
	utils.InitJWTSecret()

	initLocales()
	initStaticFiles()

	// 添加 CORS 中间件
	initCORS()

	// 初始化数据库连接（统一使用 services 包）
	services.InitMySQL()
	defer services.CloseMySQL()

	services.InitRedis()
	defer services.CloseRedis()

	// 初始化推送服务
	services.InitPushService()

	// 初始化 WebSocket Hub
	pushManager := push.GetManager()
	websocket.InitWebSocketHub(pushManager)
	defer websocket.ShutdownHub()

	log.Println("Secure Chat Server starting...v1.0.1")

	// 启动 Beego Web 服务器
	web.Run()
}

// 初始化静态文件目录
func initStaticFiles() {
	// 提供头像等上传文件访问能力: /uploads/** -> ./uploads/**
	web.SetStaticPath("/uploads", "uploads")
}

// 初始化多语言
func initLocales() {
	langs := []string{"zh", "en"}
	for _, lang := range langs {
		logs.Trace("Loading language: " + lang)
		if err := i18n.SetMessage(lang, "conf/"+"locale_"+lang+".ini"); err != nil {
			logs.Error("Fail to set message file: " + err.Error())
			return
		}
	}
}

// 初始化log
func initLogger() {
	logs.SetLogger(logs.AdapterFile, `{ "filename": "logs/app.log", "daily": true, "maxdays": 7}`)

	// logs.SetLogger(logs.AdapterConsole)
	logs.SetLevel(logs.LevelDebug) // 设置日志级别为 Debug
	logs.SetLogFuncCall(true)      // 显示文件名和行号
	logs.SetLogFuncCallDepth(3)
}

// 初始化 CORS
func initCORS() {
	// 添加 CORS 过滤器
	var corsFilter = func(ctx *context.Context) {
		// 允许所有来源（开发环境）
		ctx.Output.Header("Access-Control-Allow-Origin", "*")

		// 允许的请求方法
		ctx.Output.Header("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS, PATCH")

		// 允许的请求头
		ctx.Output.Header("Access-Control-Allow-Headers", "Origin, Content-Type, Authorization, Accept, X-Requested-With")

		// 允许携带凭证
		ctx.Output.Header("Access-Control-Allow-Credentials", "true")

		// 预检请求缓存时间
		ctx.Output.Header("Access-Control-Max-Age", "3600")

		// 处理 OPTIONS 预检请求
		if ctx.Input.Method() == "OPTIONS" {
			ctx.ResponseWriter.WriteHeader(204)
			return
		}
	}

	// 插入到静态文件处理之前，确保静态文件（如 /uploads/）也带 CORS 头
	web.InsertFilter("*", web.BeforeStatic, corsFilter)
}
