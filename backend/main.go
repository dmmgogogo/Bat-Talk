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

	// /uploads 静态资源安全响应头
	initUploadSecurityHeaders()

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

// initUploadSecurityHeaders 为 /uploads 静态资源添加安全响应头。
// 这些头只影响浏览器行为（强制下载 + 禁止 MIME 嗅探，防止上传的 HTML/SVG 被内联为 XSS），
// 不改变响应体；原生 App 用 Dio 直接读取字节流不受影响。
func initUploadSecurityHeaders() {
	web.InsertFilter("/uploads/*", web.BeforeStatic, func(ctx *context.Context) {
		ctx.Output.Header("Content-Disposition", "attachment")
		ctx.Output.Header("X-Content-Type-Options", "nosniff")
	})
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

		// 注意：使用通配 Allow-Origin(*) 时不能同时下发 Allow-Credentials(true)，
		// 二者组合不安全且被浏览器拒绝。本项目用 Authorization 头认证、不依赖 cookie，故不下发。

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
