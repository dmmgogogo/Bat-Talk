// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package admin

import (
	"embed"
)

//go:embed static
var static embed.FS

// PageController 后台页面。页面本身没有数据，未登录也能打开，数据都走要登录的接口
type PageController struct {
	BaseController
}

func (c *PageController) serve(name, contentType string) {
	b, err := static.ReadFile("static/" + name)
	if err != nil {
		c.serverError("读取页面失败", err)
	}
	c.Ctx.Output.Header("Content-Type", contentType)
	_ = c.Ctx.Output.Body(b)
	c.StopRun()
}

// Index 页面
func (c *PageController) Index() { c.serve("index.html", "text/html; charset=utf-8") }

// CSS 样式
func (c *PageController) CSS() { c.serve("app.css", "text/css; charset=utf-8") }

// JS 脚本
func (c *PageController) JS() { c.serve("app.js", "text/javascript; charset=utf-8") }
