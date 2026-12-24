// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package com.iamxmm.battalk

import android.app.NotificationManager
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioManager
import android.os.Build
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.provider.Settings

/** 来电响铃时按系统的铃声模式震动，并判断要不要出声。铃声由 ringtone_service.dart 播放。 */
class IncomingCallAlert(private val context: Context) {
    data class Mode(val sound: Boolean, val vibrate: Boolean)

    companion object {
        /**
         * 震 1 秒停 1 秒，震满响铃时限（app_config.dart 的 callRingTimeout，45 秒）。
         * 不用无限循环：响铃时切到后台，应用可能被系统冻结，那时没有人能来停。
         */
        val PATTERN = longArrayOf(0) + LongArray(45) { 1000 }

        fun modeFor(ringerMode: Int, interruptionFilter: Int, vibrateWhenRinging: Boolean): Mode {
            val doNotDisturb = interruptionFilter != NotificationManager.INTERRUPTION_FILTER_ALL &&
                interruptionFilter != NotificationManager.INTERRUPTION_FILTER_UNKNOWN
            return when {
                doNotDisturb || ringerMode == AudioManager.RINGER_MODE_SILENT -> Mode(false, false)
                ringerMode == AudioManager.RINGER_MODE_VIBRATE -> Mode(false, true)
                else -> Mode(true, vibrateWhenRinging)
            }
        }
    }

    private val vibrator: Vibrator =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            context.getSystemService(VibratorManager::class.java).defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            context.getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
        }

    /** 需要时开始震动，直到 [stop] 或响铃时限。返回要不要播放铃声。 */
    fun start(): Boolean {
        stop()
        val mode = modeFor(
            context.getSystemService(AudioManager::class.java).ringerMode,
            context.getSystemService(NotificationManager::class.java).currentInterruptionFilter,
            vibrateWhenRinging()
        )
        if (mode.vibrate) vibrate()
        return mode.sound
    }

    fun stop() = vibrator.cancel()

    /** 安卓 13 起系统按 USAGE_RINGTONE 自动套用用户的设置，文档要求应用不要自己判断。 */
    @Suppress("DEPRECATION")
    private fun vibrateWhenRinging(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU ||
            Settings.System.getInt(context.contentResolver, Settings.System.VIBRATE_WHEN_RINGING, 0) != 0

    @Suppress("DEPRECATION")
    private fun vibrate() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            vibrator.vibrate(
                VibrationEffect.createWaveform(PATTERN, -1),
                VibrationAttributes.createForUsage(VibrationAttributes.USAGE_RINGTONE)
            )
            return
        }
        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            vibrator.vibrate(VibrationEffect.createWaveform(PATTERN, -1), attributes)
        } else {
            vibrator.vibrate(PATTERN, -1, attributes)
        }
    }
}
