package com.james.easysave

import android.app.Activity
import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import android.widget.TextView
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper
import org.robolectric.shadows.ShadowNetworkCapabilities

/** The overlay plays videos online: mobile data needs a yes. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w360dp-h640dp-xxhdpi")
class MeteredPreviewTest {
    private val context: Context get() = RuntimeEnvironment.getApplication()

    private fun network(free: Boolean) {
        val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val capabilities = ShadowNetworkCapabilities.newInstance()
        shadowOf(capabilities).apply {
            addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            if (free) addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
            else removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        }
        shadowOf(manager).setNetworkCapabilities(manager.activeNetwork, capabilities)
    }

    private fun field(panel: SelectPanelView, name: String): Any? =
        SelectPanelView::class.java.getDeclaredField(name)
            .apply { isAccessible = true }.get(panel)

    private fun waitFor(condition: () -> Boolean) {
        val deadline = System.currentTimeMillis() + 5000L
        while (!condition() && System.currentTimeMillis() < deadline) {
            Thread.sleep(10)
            ShadowLooper.shadowMainLooper().idle()
        }
        assertTrue(condition())
    }

    private fun preview(check: (SelectPanelView, TextView) -> Unit) {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        PreviewPool.init(context)
        val panel = SelectPanelView(activity) {}
        activity.setContentView(panel)
        // No declared host: every request is refused before it reaches a network.
        val request = mapOf("url" to "https://video.example/a.mp4", "mediaHosts" to emptyList<Any>())
        panel.setItems(listOf(mapOf(
            "thumbRequest" to request, "imageRequest" to request,
            "videoRequest" to request, "video" to true,
        )))
        ShadowLooper.shadowMainLooper().idle()
        SelectPanelView::class.java.getDeclaredMethod("showPreview", Int::class.javaPrimitiveType)
            .apply { isAccessible = true }.invoke(panel, 0)
        check(panel, field(panel, "previewFailure") as TextView)
    }

    @Test fun onlyAMeteredNetworkHasAnId() {
        network(free = true)
        assertNull(NetworkStatusChannel.meteredId(context))
        network(free = false)
        assertNotNull(NetworkStatusChannel.meteredId(context))
    }

    @Test fun aPeekStaysOpenForTheQuestionAndOneTapAccepts() {
        network(free = false)
        preview { panel, prompt ->
            waitFor { prompt.visibility == View.VISIBLE }
            assertTrue(prompt.text.startsWith("使用移动数据播放？"))
            assertTrue(prompt.text.contains("仅本次播放"))
            // Not pinned by the question itself: only the slide onto it is a yes.
            assertEquals(false, field(panel, "pinnedPreview"))
            ShadowLooper.shadowMainLooper().idle()
            val now = SystemClock.uptimeMillis()
            val x = prompt.x + prompt.width / 2
            val y = prompt.y + prompt.height / 2
            panel.dispatchTouchEvent(MotionEvent.obtain(now, now, MotionEvent.ACTION_MOVE, x, y, 0))
            assertEquals(View.VISIBLE, (field(panel, "previewOverlay") as View).visibility)
            panel.dispatchTouchEvent(MotionEvent.obtain(now, now, MotionEvent.ACTION_UP, x, y, 0))
            assertNull(field(panel, "meteredPrompt"))
            assertEquals(true, field(panel, "pinnedPreview"))
            assertEquals(View.VISIBLE, (field(panel, "previewOverlay") as View).visibility)
            // The refused address now fails like any other; it does not ask again.
            waitFor { (field(panel, "previewTitle") as TextView).text == "该资源地址不在允许范围内" }
            assertEquals(View.GONE, prompt.visibility)
        }
    }

    @Test fun aFreeNetworkNeverAsks() {
        network(free = true)
        preview { panel, prompt ->
            waitFor { (field(panel, "previewTitle") as TextView).text == "该资源地址不在允许范围内" }
            assertEquals(View.GONE, prompt.visibility)
        }
    }

    @Test fun theQuestionNamesTheSize() {
        assertTrue(meteredPreviewText(291L * 1024 * 1024).contains("视频大小 291 MB"))
        assertTrue(meteredPreviewText(null).contains("视频大小未知"))
    }
}
