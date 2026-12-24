// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package utils

import "testing"

func TestShortDeviceID(t *testing.T) {
	for id, want := range map[string]string{
		"0123456789abcdef0123456789abcdef": "01234567", DefaultDeviceID: DefaultDeviceID, "short": "short", "": "",
	} {
		if got := ShortDeviceID(id); got != want {
			t.Errorf("%q got %q, want %q", id, got, want)
		}
	}
}
