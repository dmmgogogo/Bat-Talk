// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package utils

import (
	"errors"
	"regexp"
	"strings"
)

var phoneDigitsRegex = regexp.MustCompile(`^\d+$`)

// NormalizeInternationalPhone 规范化国际手机号为 +{digits} 形式。
// 规则：
// - 允许输入包含空格、短横线、括号
// - 支持以 00 开头的国际前缀，会转换为 +
// - 仅允许数字，长度必须在 8-15 位（不含 +）
func NormalizeInternationalPhone(input string) (string, error) {
	phone := strings.TrimSpace(input)
	if phone == "" {
		return "", errors.New("phone number is required")
	}

	replacer := strings.NewReplacer(" ", "", "-", "", "(", "", ")", "")
	phone = replacer.Replace(phone)

	if strings.HasPrefix(phone, "00") {
		phone = "+" + phone[2:]
	}

	digits := phone
	if strings.HasPrefix(digits, "+") {
		digits = digits[1:]
	}

	if !phoneDigitsRegex.MatchString(digits) {
		return "", errors.New("phone number format is invalid")
	}

	if len(digits) < 8 || len(digits) > 15 {
		return "", errors.New("phone number length must be 8-15")
	}

	return "+" + digits, nil
}
