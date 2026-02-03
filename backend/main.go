package main

import (
	"log"

	_ "secure-chat/models" // 导入注册所有 ORM 模型
	_ "secure-chat/routers"
	"secure-chat/services"
	"secure-chat/services/push"
	"secure-chat/services/websocket"

	"github.com/beego/beego/v2/core/logs"
	"github.com/beego/beego/v2/server/web"
	_ "github.com/beego/beego/v2/server/web/session/redis" // Redis session provider
	"github.com/beego/i18n"
)

func main() {
	// 初始化
	initLogger()
	initLocales()

	// 初始化数据库连接（统一使用 services 包）
	services.InitPostgreSQL()
	defer services.ClosePostgreSQL()

	services.InitRedis()
	defer services.CloseRedis()

	// 初始化推送服务
	services.InitPushService()

	// 初始化 WebSocket Hub
	pushManager := push.GetManager()
	websocket.InitWebSocketHub(pushManager)
	defer websocket.ShutdownHub()

	log.Println("Secure Chat Server starting...")

	// 启动 Beego Web 服务器
	web.Run()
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
