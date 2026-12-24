// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package com.iamxmm.battalk

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * 不经推送触发来电通知，只编进调试包；要求 DUMP 权限，只有 adb 能发：
 *
 *     adb shell am broadcast -n com.iamxmm.battalk/.DebugCallReceiver --ez ready true \
 *       --es type call --es v 1 --es call_id 0123456789abcdef0123456789abcdef \
 *       --es from_user_id 42 --es ttl 45
 *
 * 结束用 `--es type call_end --es call_id … --es reason cancelled`。
 * `--ez ready true --es user 7` 设置当前用户号，再用 `--es to 8` 模拟发给别的账号的推送。
 * `--ez preview false` 等于关闭通知预览。
 * `--es name 小明` 把 42 号记成好友（会覆盖本机的好友名镜像）。
 */
class DebugCallReceiver : BroadcastReceiver() {
    @Suppress("DEPRECATION")
    override fun onReceive(context: Context, intent: Intent) {
        val extras = intent.extras ?: return
        if (extras.containsKey("ready")) {
            val user = CallAlertRules.validUserId(extras.getString("user"))
            CallAlertManager.setReady(context, extras.getBoolean("ready"), user)
        }
        if (extras.containsKey("preview")) {
            CallAlertManager.setNamePreview(context, extras.getBoolean("preview"))
        }
        extras.getString("name")?.let { CallAlertManager.setFriendNames(context, mapOf(42L to it)) }
        val data = extras.keySet().mapNotNull { key -> (extras.get(key) as? String)?.let { key to it } }.toMap()
        if (data.containsKey("type")) CallAlertManager.handlePush(context, data)
    }
}
