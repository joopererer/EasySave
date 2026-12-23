package com.james.easysave

import android.app.NotificationManager
import android.content.Context
import com.james.easysave.drive.ProvenanceMarker
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AutoFree198Test {
    private val context: Context get() = RuntimeEnvironment.getApplication()

    @Test
    fun resultReplacesTheReminder_andOnlyOpensTheList() {
        val shown = shadowOf(context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
        AutoFree.notify(context, "标题", "正文")
        assertTrue(AutoFree.notifyResult(context, "释放成功 1 个文件"))
        assertEquals(1, shown.size())
        val result = shown.getNotification(AutoFree.RESULT_NOTIFICATION_ID)
        assertEquals(AutoFree.RESULT_CHANNEL_ID, result.channelId)
        assertNull(result.actions)
        val intent = shadowOf(result.contentIntent)
        assertTrue(intent.isImmutable)
        assertEquals(AutoFree.RESULT_ROUTE, intent.savedIntent.getStringExtra("open_route"))
        shown.setNotificationsEnabled(false)
        assertFalse(AutoFree.notifyResult(context, "释放成功 1 个文件"))
    }

    @Test
    fun aCheckInTheAppHoldsTheBackgroundOne_butALostEndExpires() {
        assertFalse(AutoFree.foregroundBusy(0))
        AutoFree.foregroundCheck(true, 0)
        AutoFree.foregroundCheck(true, 0)
        AutoFree.foregroundCheck(false, 0)
        assertTrue(AutoFree.foregroundBusy(1000))
        AutoFree.foregroundCheck(false, 1000)
        assertFalse(AutoFree.foregroundBusy(1000))
        AutoFree.foregroundCheck(true, 1000)
        assertFalse(AutoFree.foregroundBusy(1000 + 11 * 60 * 1000))
    }

    @Test
    fun ownSourceInformationIsFoundAtBothEnds() {
        fun found(bytes: ByteArray) = ProvenanceMarker().run {
            bytes.toList().chunked(64 * 1024).forEach { read(it.toByteArray(), it.size) }
            found()
        }
        val filler = ByteArray(400 * 1024)
        val mark = "capturedBy=EasySave/1.19.0".toByteArray()
        assertTrue(found(mark + filler))
        assertTrue(found(filler + mark))
        assertFalse(found(filler + "Pictures/EasySave/a.jpg".toByteArray()))
    }
}
