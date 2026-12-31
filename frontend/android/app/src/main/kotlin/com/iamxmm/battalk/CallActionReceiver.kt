// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package com.iamxmm.battalk

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** 来电、正在通话的通知上的「挂断」，以及安卓 8 以前的响铃超时。不对外导出。 */
class CallActionReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION_DECLINE = "com.iamxmm.battalk.CALL_DECLINE"
        const val ACTION_TIMEOUT = "com.iamxmm.battalk.CALL_TIMEOUT"
        const val ACTION_HANGUP = "com.iamxmm.battalk.CALL_HANGUP"
        const val EXTRA_CALL_ID = "call_id"
    }

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            ACTION_DECLINE -> CallAlertManager.decline(context, intent.getStringExtra(EXTRA_CALL_ID))
            ACTION_HANGUP -> CallAlertManager.hangup(context, intent.getStringExtra(EXTRA_CALL_ID))
            ACTION_TIMEOUT -> CallAlertManager.handleTimeout(context)
        }
    }
}
