// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package com.iamxmm.battalk

import com.iamxmm.battalk.CallAlertRules.Call
import com.iamxmm.battalk.CallAlertRules.End
import com.iamxmm.battalk.CallAlertRules.NamePreview
import com.iamxmm.battalk.CallAlertRules.PushAction
import com.iamxmm.battalk.CallAlertRules.State
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CallAlertRulesTest {
    private val id = "0123456789abcdef0123456789abcdef"
    private val other = "f".repeat(32)
    private val now = 1_000_000L
    private val push = mapOf("type" to "call", "v" to "1", "call_id" to id, "from_user_id" to "42", "ttl" to "45")

    private fun parse(vararg change: Pair<String, String>) = CallAlertRules.parseIncoming(push + change, now)
    private fun call(callId: String = id, state: State = State.RINGING) = Call(callId, 42, now + 45_000, state)
    private fun ring(current: Call?, next: Call = call(), fromPush: Boolean = true, at: Long = now) =
        CallAlertRules.shouldRing(current, next, at, fromPush)
    private fun end(current: Call?, reason: String? = "cancelled", callId: String = id, foreground: Boolean = false) =
        CallAlertRules.afterEnd(current, End(callId, reason), foreground, now)

    @Test
    fun parsesValidPush() {
        assertEquals(call(), parse())
        assertEquals(now + 37_000, parse()!!.ringUntil)
        assertEquals(call(), parse("call_id" to id.uppercase()))
        assertNotNull(parse("ttl" to "1"))
        assertNotNull(parse("ttl" to "120"))
    }

    @Test
    fun rejectsMalformedPush() {
        for (bad in listOf("", "abc", id + "0", id.dropLast(1) + "g", id.dropLast(1) + "\n", "$id\n")) {
            assertNull(bad, parse("call_id" to bad))
        }
        for (bad in listOf("", "0", "-1", "042", "1.5", "９", "9".repeat(30))) assertNull(bad, parse("from_user_id" to bad))
        for (bad in listOf("", "0", "-5", "121", "1e2", "9".repeat(30))) assertNull(bad, parse("ttl" to bad))
        assertNull(parse("v" to "2"))
        for (key in push.keys) assertNull(key, CallAlertRules.parseIncoming(push - key, now))
    }

    @Test
    fun parsesEnd() {
        assertEquals(End(id, "timeout"), CallAlertRules.parseEnd(mapOf("type" to "call_end", "call_id" to id, "reason" to "timeout")))
        assertNull(CallAlertRules.parseEnd(mapOf("type" to "call_end", "call_id" to "x")))
    }

    @Test
    fun ringsOnlyWithTimeLeftToAnswer() {
        assertTrue(ring(null, parse("ttl" to "9")!!))
        assertFalse(ring(null, parse("ttl" to "8")!!))
        assertFalse(ring(null, Call(id, 42, now + 600_000)))
    }

    @Test
    fun ringsForOneCallAtATime() {
        assertTrue(ring(null))
        assertFalse(ring(call(other)))
        assertFalse(ring(call(other, State.ANSWERED)))
        for (state in listOf(State.DECLINED, State.CLOSED, State.DONE)) assertTrue(ring(call(other, state)))
        // 上一通响完了或者期限不合理，都不能一直挡住新来电
        assertTrue(ring(call(other).copy(expAt = now + 8_000)))
        assertTrue(ring(call(other).copy(expAt = now + 900_000)))
    }

    @Test
    fun repeatedPushNeverRingsAgain() {
        for (state in State.entries) assertFalse(state.name, ring(call(state = state)))
    }

    @Test
    fun dartMayOnlyReopenWhatItClosed() {
        for (state in State.entries) {
            assertEquals(state.name, state == State.CLOSED, ring(call(state = state), fromPush = false))
        }
    }

    @Test
    fun endLeavesMissedCallOnlyWhenCallerGaveUp() {
        for ((reason, missed) in mapOf("cancelled" to true, "timeout" to true, "answered" to false, "rejected" to false, "x" to false, null to false)) {
            assertEquals(call(state = State.DONE) to missed, end(call(), reason))
        }
        assertFalse(end(call(), foreground = true).second)
        assertTrue(end(call(state = State.CLOSED)).second)
        for (state in listOf(State.ANSWERED, State.DECLINED, State.DONE)) {
            assertEquals(call(state = state) to false, end(call(state = state)))
        }
    }

    @Test
    fun endForAnotherCallDoesNotStopThisOne() {
        assertEquals(call(other) to false, end(call(other)))
    }

    @Test
    fun endBeforeIncomingPreventsRinging() {
        val (record, missed) = end(null)
        assertFalse(missed)
        assertFalse(ring(record))
        assertTrue(ring(record, call(other)))
    }

    @Test
    fun answerAllowedUntilExpiry() {
        assertTrue(call().answerable(now + 44_000))
        assertFalse(call().answerable(now + 45_000))
        assertFalse(call(state = State.DECLINED).answerable(now))
    }

    @Test
    fun dartEnd() {
        assertEquals(State.CLOSED, CallAlertRules.afterDartEnd(call(), "unanswered").state)
        // 切回前台撤掉通知后再切到后台，还要能响
        assertTrue(ring(CallAlertRules.afterDartEnd(call(), "answered_elsewhere"), fromPush = false))
        assertEquals(State.DONE, CallAlertRules.afterDartEnd(call(), "declined").state)
        assertEquals(State.DONE, CallAlertRules.afterDartEnd(call(state = State.ANSWERED), "failed").state)
        assertEquals(State.DECLINED, CallAlertRules.afterDartEnd(call(state = State.DECLINED), "failed").state)
    }

    @Test
    fun cleansNames() {
        assertEquals("小明 官方", CallAlertRules.cleanName(" 小明\n\u202e官方 "))
        assertNull(CallAlertRules.cleanName(" \n "))
        assertNull(CallAlertRules.cleanName(null))
        assertEquals(40, CallAlertRules.cleanName("😀".repeat(50))!!.let { it.codePointCount(0, it.length) })
    }

    @Test
    fun pushRingsOnlyWhenReadyInBackgroundAndIdle() {
        for (foreground in listOf(true, false)) for (inCall in listOf(true, false)) {
            assertEquals(PushAction.IGNORE, CallAlertRules.onPush(false, true, foreground, inCall))
            assertEquals(PushAction.IGNORE, CallAlertRules.onPush(true, false, foreground, inCall))
        }
        assertEquals(PushAction.RING, CallAlertRules.onPush(ready = true, forUser = true, foreground = false, inCall = false))
        assertEquals(PushAction.NOTIFY_DART, CallAlertRules.onPush(ready = true, forUser = true, foreground = true, inCall = false))
        assertEquals(PushAction.NOTIFY_DART, CallAlertRules.onPush(ready = true, forUser = true, foreground = false, inCall = true))
    }

    @Test
    fun actionStaysPendingUntilAcked() {
        for (state in listOf(State.ANSWERED, State.DECLINED)) {
            val acted = call(state = state)
            assertEquals(acted, CallAlertRules.pending(acted, now))
            assertEquals(acted, CallAlertRules.pending(acted, now + 44_000))
            assertNull(CallAlertRules.pending(acted, now + 45_000))
            assertNull(CallAlertRules.afterAck(acted, other))
            assertNull(CallAlertRules.pending(CallAlertRules.afterAck(acted, id), now))
        }
    }

    @Test
    fun ringingStaysPendingAndCannotBeAcked() {
        assertEquals(call(), CallAlertRules.pending(call(), now))
        assertNull(CallAlertRules.pending(call(), now + 37_000))
        // 正在响时的回执不能把之后的接听吞掉
        assertNull(CallAlertRules.afterAck(call(), id))
        for (state in listOf(State.CLOSED, State.DONE)) assertNull(CallAlertRules.pending(call(state = state), now))
    }

    @Test
    fun tellsEndedOnceUserCannotAct() {
        assertTrue(CallAlertRules.shouldTellEnded(null, id))
        assertTrue(CallAlertRules.shouldTellEnded(call(other, State.ANSWERED), id))
        assertTrue(CallAlertRules.shouldTellEnded(call(), id))
        for (state in listOf(State.ANSWERED, State.DECLINED)) {
            assertFalse(CallAlertRules.shouldTellEnded(call(state = state), id))
        }
    }

    @Test
    fun pushForAnotherAccountIsNotForThisUser() {
        assertTrue(CallAlertRules.isForUser(push + ("to" to "7"), 7))
        assertFalse(CallAlertRules.isForUser(push + ("to" to "8"), 7))
        // 旧服务器没有 to，或者本机还不知道用户号
        assertTrue(CallAlertRules.isForUser(push, 7))
        assertTrue(CallAlertRules.isForUser(push + ("to" to "8"), null))
        for (bad in listOf("", "0", "07", "x", " 7")) for (user in listOf(7L, null)) {
            assertFalse(bad, CallAlertRules.isForUser(push + ("to" to bad), user))
        }
    }

    @Test
    fun hidesNameWhenPreviewIsOff() {
        assertEquals("小明", CallAlertRules.displayName("小明", NamePreview()))
        assertEquals(CallAlertRules.UNKNOWN_CALLER, CallAlertRules.displayName("小明", NamePreview(show = false)))
        assertEquals(CallAlertRules.UNKNOWN_CALLER, CallAlertRules.displayName(null, NamePreview()))
    }

    @Test
    fun previewSettingFollowsTheAccount() {
        val hidden = NamePreview(show = false, userId = 7)
        assertEquals(hidden, CallAlertRules.previewFor(hidden, 7))
        // 暂时不能接来电，恢复后仍然不显示
        assertEquals(hidden, CallAlertRules.previewFor(hidden, null))
        assertEquals(NamePreview(show = true, userId = 8), CallAlertRules.previewFor(hidden, 8))
        // 设置比登录先到，归后来登录的账号
        assertEquals(hidden, CallAlertRules.previewFor(NamePreview(show = false), 7))
    }
}
