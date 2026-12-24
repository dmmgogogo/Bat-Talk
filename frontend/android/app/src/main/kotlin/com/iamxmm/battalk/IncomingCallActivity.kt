// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package com.iamxmm.battalk

import android.app.Activity
import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.View
import android.view.WindowManager
import android.widget.TextView
import com.iamxmm.battalk.CallAlertRules.Call

/**
 * 锁屏上的来电界面，也是接听的唯一入口：通知上的「接听」同样先到这里，解锁后才打开主界面。
 * 主界面不能盖在锁屏上，否则不用解锁就能看到聊天。
 */
class IncomingCallActivity : Activity() {
    companion object {
        const val EXTRA_CALL_ID = "call_id"
        const val EXTRA_ANSWER = "answer"
    }

    private val handler = Handler(Looper.getMainLooper())
    private var call: Call? = null
    private var unlocking = false
    private var unlockReceiver: BroadcastReceiver? = null
    private val closeListener: (String) -> Unit = { if (it == call?.callId) finishAndRemoveTask() }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        } else {
            @Suppress("DEPRECATION")
            window.addFlags(
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            )
        }
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        setContentView(R.layout.activity_incoming_call)
        findViewById<View>(R.id.incoming_call_answer).setOnClickListener { answer() }
        findViewById<View>(R.id.incoming_call_decline).setOnClickListener {
            CallAlertManager.decline(this, call?.callId)
            finishAndRemoveTask()
        }
        CallAlertManager.onCallClosed = closeListener
        // 重建时不重放「接听」，以免没人点就又弹解锁
        bind(intent, allowAnswer = savedInstanceState == null)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        bind(intent, allowAnswer = true)
    }

    override fun onDestroy() {
        handler.removeCallbacksAndMessages(null)
        stopWaitingForUnlock()
        if (CallAlertManager.onCallClosed === closeListener) CallAlertManager.onCallClosed = null
        super.onDestroy()
    }

    private fun bind(intent: Intent, allowAnswer: Boolean) {
        // 来电可能在界面打开前就结束了；主叫是谁以本机记录为准，不看意图
        val current = CallAlertManager.answerableCall(this, intent.getStringExtra(EXTRA_CALL_ID))
        call = current
        if (current == null) {
            CallAlertManager.dropEnded(
                this,
                intent.getStringExtra(EXTRA_CALL_ID),
                tell = allowAnswer && intent.getIntExtra(EXTRA_ANSWER, 0) == 1
            )
            finishAndRemoveTask()
            return
        }
        val name = CallAlertManager.callerName(this, current.fromUserId)
        findViewById<TextView>(R.id.incoming_call_name).text = name
        findViewById<TextView>(R.id.incoming_call_avatar).text =
            name.substring(0, name.offsetByCodePoints(0, 1))
        handler.removeCallbacksAndMessages(null)
        closeAt(current.ringUntil)
        if (allowAnswer && intent.getIntExtra(EXTRA_ANSWER, 0) == 1) answer()
    }

    /** 通知由系统到点撤掉，不会通知应用，界面要自己关。正在解锁时宽限到来电到期。 */
    private fun closeAt(at: Long) {
        handler.postDelayed({
            val expAt = call?.expAt ?: 0
            if (unlocking && SystemClock.elapsedRealtime() < expAt) closeAt(expAt) else finishAndRemoveTask()
        }, maxOf(0, at - SystemClock.elapsedRealtime()))
    }

    private fun answer() {
        if (unlocking) return
        val keyguard = getSystemService(KeyguardManager::class.java)
        if (!keyguard.isKeyguardLocked) {
            openMain()
            return
        }
        unlocking = true
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            keyguard.requestDismissKeyguard(this, object : KeyguardManager.KeyguardDismissCallback() {
                override fun onDismissSucceeded() = openMain()

                override fun onDismissCancelled() {
                    unlocking = false
                }

                override fun onDismissError() {
                    unlocking = false
                    if (!keyguard.isKeyguardLocked) openMain()
                }
            })
        } else {
            waitForUnlock()
        }
    }

    /** 安卓 8 以前没有解锁回调：让出锁屏，等系统的解锁广播 */
    @Suppress("DEPRECATION")
    private fun waitForUnlock() {
        unlockReceiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                stopWaitingForUnlock()
                openMain()
            }
        }.also { registerReceiver(it, IntentFilter(Intent.ACTION_USER_PRESENT)) }
        window.clearFlags(WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED)
        window.addFlags(WindowManager.LayoutParams.FLAG_DISMISS_KEYGUARD)
    }

    private fun stopWaitingForUnlock() {
        unlockReceiver?.let { unregisterReceiver(it) }
        unlockReceiver = null
    }

    private fun openMain() {
        unlocking = false
        val callId = call?.callId
        // 主界面对外导出，意图可以伪造，所以不在意图里带「已接听」，由它去问 CallAlertManager
        val answered = callId != null && CallAlertManager.answer(this, callId)
        Log.i("CallAlert", "解锁后打开主界面 ${callId?.take(8)} $answered")
        if (!answered) {
            CallAlertManager.dropEnded(this, callId, tell = true)
        } else {
            startActivity(
                Intent(this, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            )
        }
        finishAndRemoveTask()
    }
}
