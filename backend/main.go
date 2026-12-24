// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package main

import (
	stdctx "context" // 标准库 context，别名以避开下方 beego 的 web/context 包
	"encoding/base64"
	"fmt"
	"log"
	"os"
	"os/signal"
	"syscall"
	"time"

	_ "secure-chat/models" // 导入注册所有 ORM 模型
	"secure-chat/models/admin"
	_ "secure-chat/routers"
	"secure-chat/services"
	"secure-chat/services/adminauth"
	"secure-chat/services/push"
	"secure-chat/services/websocket"
	"secure-chat/utils"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
	"github.com/beego/beego/v2/server/web/context"
	_ "github.com/beego/beego/v2/server/web/session/redis" // Redis session provider
	"github.com/beego/i18n"
)

// 启动时打在控制台上的蝙蝠声波，和应用图标是同一条线。署名用 Base64 存着，打印时才解开
const banner = `
                       |                           |
                     |||           | | |          |||
             ||||||||||||||||||    ||| |     ||||||||||||||| |
          |||||||||||||||||||||||||||||||||||||||||||||||||||||||
        |||||||||||||||||||||||||||||||||||||||||||||||||||||||||||
--------|||||||||||||||||||||||||||||||||||||||||||||||||||||||||||--------
              | | ||||||||||||||||||||||||||||||||||||||||  |
                      ||||  ||||||||||||||||||   |||||
                                |||||||||||
                                 |||| ||||
                                   || ||
                                    | |
                                    | |

                    Echo to connect, vanish in silence
                    %s

`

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
	services.InitRedis()
	adminauth.Load()
	if err := admin.LoadUpgradeSettings(); err != nil {
		// 读不到就用配置文件的值，不影响启动
		logs.Error("[Upgrade] 读取升级设置失败，本次运行使用配置文件的值: %v", err)
	}

	// 初始化推送服务
	services.InitPushService()

	// 初始化 WebSocket Hub
	pushManager := push.GetManager()
	websocket.InitWebSocketHub(pushManager)

	mark, _ := base64.StdEncoding.DecodeString("QmF0IFRhbGsgYnkgaWFteG1tIMK3IFggQGlhbXhtbTIw")
	fmt.Printf(banner, mark)
	log.Println("Secure Chat Server starting...v1.0.1")

	// 在独立 goroutine 启动 Beego Web 服务器。
	// web.Run() 内部阻塞不返回（normal 模式最终阻塞在 ListenAndServe）；
	// 若返回则意味着监听失败等致命错误。
	serverExited := make(chan struct{})
	go func() {
		web.Run()
		close(serverExited)
	}()

	// 主 goroutine 等待终止信号或服务器异常退出，统一走优雅停机。
	// 说明：Beego 普通（非 Graceful）模式不接管 SIGINT/SIGTERM —— 仅当
	// Listen.Graceful=true 时 HttpServer.Run 才用 grace 包处理信号；本项目未开启
	// Graceful，故此处自行 signal.Notify 不会与框架冲突。
	quit := make(chan os.Signal, 1)
	signal.Notify(quit, syscall.SIGINT, syscall.SIGTERM)

	select {
	case <-serverExited:
		// 监听失败等致命错误：尽力清理后以非 0 退出
		logs.Critical("[Shutdown] Web 服务器意外退出")
		websocket.ShutdownHub()
		services.CloseRedis()
		services.CloseMySQL()
		os.Exit(1)
	case sig := <-quit:
		logs.Info("[Shutdown] 收到信号 %v，开始优雅停机", sig)
	}

	gracefulShutdown()
}

// gracefulShutdown 按序释放资源：先断开 WebSocket，再排空在途 HTTP 请求，最后关闭缓存/数据库。
func gracefulShutdown() {
	// 1) 关闭 WebSocket Hub：取消 Hub ctx，Hub.Run 收到 Done 后 Close 所有 client 连接。
	//    client 的 WritePump 在 send 通道关闭时会尽力向客户端发送 WebSocket CloseMessage 帧，
	//    让客户端识别为正常关闭（配合前端已有的重连韧性）。
	websocket.ShutdownHub()
	logs.Info("[Shutdown] WebSocket Hub 已关闭")

	// 2) 排空在途 HTTP 请求：对底层 *http.Server 做优雅 Shutdown（带 10s 超时）。
	//    web.BeeApp.Server 即 web.Run() 内 ListenAndServe 所用的同一实例。
	//    Shutdown 后 ListenAndServe 会返回 http.ErrServerClosed，Beego 随后打印一条
	//    "Critical: ListenAndServe: http: Server closed" —— 属正常停机，非故障。
	ctx, cancel := stdctx.WithTimeout(stdctx.Background(), 10*time.Second)
	defer cancel()
	cleanExit := true
	if web.BeeApp != nil && web.BeeApp.Server != nil {
		if err := web.BeeApp.Server.Shutdown(ctx); err != nil {
			logs.Error("[Shutdown] HTTP server 优雅关闭异常（可能未排空在途请求）: %v", err)
			cleanExit = false
		} else {
			logs.Info("[Shutdown] HTTP server 已排空在途请求并关闭")
		}
	}

	// 3) 缓存/数据库连接池由框架与 OS 在进程退出时回收，此处仅记录日志
	//    （见 services.CloseRedis/CloseMySQL，故意不真关，以免误伤仍在跑的后台 goroutine）
	services.CloseRedis()
	services.CloseMySQL()

	if cleanExit {
		logs.Info("[Shutdown] 优雅停机完成")
		os.Exit(0)
	}
	logs.Warn("[Shutdown] 停机完成，但 HTTP 未在超时内排空（退出码 1）")
	os.Exit(1)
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
	langs := []string{"zh", "en", "ja"}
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
