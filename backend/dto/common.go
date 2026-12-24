// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package dto

// PageQuery 分页查询参数
type PageQuery struct {
	Page     int    `json:"page" form:"page"`
	PageSize int    `json:"page_size" form:"page_size"`
	Keyword  string `json:"keyword" form:"keyword"`
}

// IDReq 通用ID请求
type IDReq struct {
	ID int64 `json:"id" valid:"Required;Min(1)"`
}

// IDsReq 批量ID请求
type IDsReq struct {
	IDs []int64 `json:"ids" valid:"Required"`
}

// DateRangeQuery 时间范围查询
type DateRangeQuery struct {
	StartDate string `json:"start_date" form:"start_date"`
	EndDate   string `json:"end_date" form:"end_date"`
}
