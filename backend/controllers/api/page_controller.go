package api

import (
	"github.com/beego/beego/v2/server/web"
)

// PageController 页面控制器
type PageController struct {
	web.Controller
}

// Privacy 隐私政策页面
func (c *PageController) Privacy() {
	c.TplName = "privacy.tpl"
}

// Terms 服务条款页面
func (c *PageController) Terms() {
	c.TplName = "terms.tpl"
}
