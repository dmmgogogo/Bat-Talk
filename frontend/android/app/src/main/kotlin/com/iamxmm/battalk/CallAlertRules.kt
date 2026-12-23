package com.iamxmm.battalk

/** 来电提醒里不依赖安卓系统的判断。推送由服务器填写，不可信，全部在这里校验。 */
internal object CallAlertRules {
    /** 本机响铃比到期早这么多毫秒结束，留给点接听之后的冷启动和建连接 */
    const val ANSWER_RESERVE_MS = 8_000L
    const val MAX_TTL_SECONDS = 120L
    const val UNKNOWN_CALLER = "Bat Talk 来电"
    private const val MAX_NAME_LENGTH = 40

    private val CALL_ID = Regex("[0-9a-fA-F]{32}")
    private val POSITIVE_INT = Regex("[1-9][0-9]{0,14}")

    enum class State {
        RINGING,
        ANSWERED,
        DECLINED,

        /** Dart 撤掉的（例如切回前台改由应用内响铃），之后可以再转回系统通知 */
        CLOSED,
        DONE
    }

    /** 最近一通来电。[delivered] 表示用户点的操作已经交给 Dart。 */
    data class Call(
        val callId: String,
        val fromUserId: Long,
        val expMs: Long,
        val state: State = State.RINGING,
        val delivered: Boolean = false
    ) {
        val ringUntilMs get() = expMs - ANSWER_RESERVE_MS

        /** 剩余时间超过上限说明手机时钟被往回调过，按过期处理 */
        fun alive(now: Long) = expMs - now in 1..MAX_TTL_SECONDS * 1000

        fun ringing(now: Long) = state == State.RINGING && alive(now) && now < ringUntilMs

        fun occupied(now: Long) = ringing(now) || (state == State.ANSWERED && alive(now))

        /** 点了接听后可能在输锁屏密码，响铃时段过了也算数，直到到期 */
        fun answerable(now: Long) = state == State.RINGING && alive(now)
    }

    data class End(val callId: String, val reason: String?)

    /** 统一成小写，和 Dart 一致 */
    fun validCallId(value: String?): String? = value?.takeIf { CALL_ID.matches(it) }?.lowercase()

    fun validUserId(value: String?): Long? = value?.takeIf { POSITIVE_INT.matches(it) }?.toLong()

    fun parseIncoming(data: Map<String, String>, now: Long): Call? {
        if (data["type"] != "call" || data["v"] != "1") return null
        val callId = validCallId(data["call_id"]) ?: return null
        val from = validUserId(data["from_user_id"]) ?: return null
        val ttl = data["ttl"]?.takeIf { POSITIVE_INT.matches(it) }?.toLong() ?: return null
        if (ttl > MAX_TTL_SECONDS) return null
        return Call(callId, from, now + ttl * 1000)
    }

    fun parseEnd(data: Map<String, String>): End? {
        if (data["type"] != "call_end") return null
        return End(validCallId(data["call_id"]) ?: return null, data["reason"])
    }

    /** 要不要为 [next] 响铃。同一时间只响一通。 */
    fun shouldRing(current: Call?, next: Call, now: Long, fromPush: Boolean): Boolean {
        if (!next.ringing(now)) return false
        if (current == null) return true
        if (current.callId != next.callId) return !current.occupied(now)
        // 同一通：推送重复送达一律不再响；Dart 只能把自己撤掉的重新响起来
        return !fromPush && current.state == State.CLOSED
    }

    /** 收到「结束」推送后的状态，以及要不要留一条未接来电 */
    fun afterEnd(current: Call?, end: End, foreground: Boolean, now: Long): Pair<Call?, Boolean> {
        if (current?.callId != end.callId) {
            // 「结束」可能比「来电」先到：记下来，来电再到时不响
            if (current?.occupied(now) == true) return current to false
            return Call(end.callId, 0, now + MAX_TTL_SECONDS * 1000, State.DONE) to false
        }
        // 点过接听的留给 Dart 收尾，由应用内提示「通话已结束」
        if (current.state != State.RINGING && current.state != State.CLOSED) return current to false
        val missed = !foreground && (end.reason == "cancelled" || end.reason == "timeout")
        return current.copy(state = State.DONE) to missed
    }

    /** 切回前台时 Dart 也用 answered_elsewhere 撤通知，再切到后台还要能响，所以只有 declined 是定局 */
    fun afterDartEnd(current: Call, reason: String?): Call = when {
        current.state == State.ANSWERED || reason == "declined" ->
            current.copy(state = State.DONE, delivered = true)
        current.state == State.RINGING -> current.copy(state = State.CLOSED)
        else -> current
    }

    /** 去掉控制字符和改变文字方向的字符，避免名字在通知里伪装成别的内容 */
    fun cleanName(name: String?): String? = name
        ?.replace(Regex("[\\p{Cntrl}\\u200e\\u200f\\u2028-\\u202e\\u2066-\\u2069]+"), " ")
        ?.trim()
        ?.let { if (it.codePointCount(0, it.length) > MAX_NAME_LENGTH) it.substring(0, it.offsetByCodePoints(0, MAX_NAME_LENGTH)) else it }
        ?.ifEmpty { null }
}
