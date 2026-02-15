package api

type DefaultController struct {
	BaseController
}

func (c *DefaultController) Get() {
	c.Success(map[string]string{"message": "v1.1.1+3"})
}
