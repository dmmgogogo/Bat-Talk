// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package push

import "testing"

// TestCallNotificationText 来电推送正文不写通话类型，没有名字时用「新联系人」
func TestCallNotificationText(t *testing.T) {
	for _, c := range []struct{ name, body string }{
		{"爱丽丝", "爱丽丝 邀请你通话"},
		{"", "新联系人 邀请你通话"},
		{"  ", "新联系人 邀请你通话"},
	} {
		title, body := callNotificationText(c.name)
		if title != "来电" || body != c.body {
			t.Errorf("%q: 得到 %q / %q", c.name, title, body)
		}
	}
}
