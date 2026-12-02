package com.james.easysave.transfer

/**
 * Debounces the "传输完成" summary notification so a finished round is not
 * flashed right before a new round starts.
 *
 * - When any task is active (new round / auto-enqueue / resume), [onActivity]
 *   cancels any not-yet-shown summary.
 *   - When both directions are idle and there is finished work, [onIdle]
 *     schedules the summary to appear after [delayMs].
 *   - The scheduled summary only fires when the clock reaches its fire time
 *     [fireAt]; the caller re-confirms both directions are still idle before
 *     actually showing it.
 *
 * Pure JVM-logic (no Android types): unit-tested on the host.
 */
class SummaryDebouncer(
    private val delayMs: Long,
    private val nowMs: () -> Long,
) {
    /** Fire time (epoch ms) of the pending summary, or null when none is scheduled. */
    var fireTimeMs: Long? = null
        private set

    /** Call when any transfer/upload task becomes active (a new round). Cancels the pending summary. */
    fun onActivity() {
        fireTimeMs = null
    }

    /** Call when both directions are idle. Schedules the summary if there is finished work to report. */
    fun onIdle(hasWork: Boolean) {
        if (!hasWork) {
            fireTimeMs = null
            return
        }
        // Keep the first scheduled fire time: repeated idle notifications from
        // progress ticks must not push the summary out indefinitely.
        if (fireTimeMs == null) {
            fireTimeMs = nowMs() + delayMs
        }
    }

    /**
     * Advance the clock to [now]. Returns true when the scheduled summary is due
     * (caller must re-confirm both directions are idle before showing it).
     */
    fun fireAt(now: Long): Boolean {
        val fire = fireTimeMs ?: return false
        if (now < fire) return false
        fireTimeMs = null
        return true
    }

    val hasPending: Boolean get() = fireTimeMs != null
}
