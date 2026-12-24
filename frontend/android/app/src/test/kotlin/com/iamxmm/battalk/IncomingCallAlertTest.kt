// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package com.iamxmm.battalk

import android.app.NotificationManager.INTERRUPTION_FILTER_ALARMS
import android.app.NotificationManager.INTERRUPTION_FILTER_ALL
import android.app.NotificationManager.INTERRUPTION_FILTER_NONE
import android.app.NotificationManager.INTERRUPTION_FILTER_PRIORITY
import android.app.NotificationManager.INTERRUPTION_FILTER_UNKNOWN
import android.media.AudioManager.RINGER_MODE_NORMAL
import android.media.AudioManager.RINGER_MODE_SILENT
import android.media.AudioManager.RINGER_MODE_VIBRATE
import com.iamxmm.battalk.IncomingCallAlert.Mode
import org.junit.Assert.assertEquals
import org.junit.Test

class IncomingCallAlertTest {
    private fun mode(ringer: Int, filter: Int = INTERRUPTION_FILTER_ALL, vibrate: Boolean = true) =
        IncomingCallAlert.modeFor(ringer, filter, vibrate)

    @Test
    fun followsRingerMode() {
        assertEquals(Mode(sound = true, vibrate = true), mode(RINGER_MODE_NORMAL))
        assertEquals(Mode(sound = true, vibrate = false), mode(RINGER_MODE_NORMAL, vibrate = false))
        // 震动模式不看「响铃时震动」
        assertEquals(Mode(sound = false, vibrate = true), mode(RINGER_MODE_VIBRATE, vibrate = false))
        assertEquals(Mode(sound = false, vibrate = false), mode(RINGER_MODE_SILENT))
    }

    @Test
    fun vibratesForWholeRingTimeout() {
        assertEquals(45_000L, IncomingCallAlert.PATTERN.sum())
    }

    @Test
    fun doNotDisturbSilencesEverything() {
        for (filter in listOf(INTERRUPTION_FILTER_PRIORITY, INTERRUPTION_FILTER_ALARMS, INTERRUPTION_FILTER_NONE)) {
            for (ringer in listOf(RINGER_MODE_NORMAL, RINGER_MODE_VIBRATE)) {
                assertEquals(Mode(sound = false, vibrate = false), mode(ringer, filter))
            }
        }
        // 系统查不到时按没开勿扰处理，不能漏掉来电
        assertEquals(Mode(sound = true, vibrate = true), mode(RINGER_MODE_NORMAL, INTERRUPTION_FILTER_UNKNOWN))
    }
}
