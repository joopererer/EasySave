package com.james.easysave

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadow.api.Shadow
import org.robolectric.shadows.ShadowLooper
import org.robolectric.shadows.ShadowWindowManagerImpl
import java.io.File
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w390dp-h844dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class SelectPanelSpinnerTest {
    @After fun resetActivity() = HostService.setSelectActivity(null)

    @Test fun shareWindow() {
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_TEXT, "https://www.xiaohongshu.com/explore/abc123")
        }
        val activity = Robolectric.buildActivity(ShareToChooseActivity::class.java, intent)
            .create().start().resume().get()
        try {
            checkSpinner(activity.windowManager, WindowManager.LayoutParams.TYPE_APPLICATION, "share")
        } finally {
            activity.finish()
        }
    }

    @Test fun bubbleWindow() {
        HostService.setSelectActivity(null)
        checkSpinner(null, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY, "bubble")
    }

    private fun checkSpinner(window: WindowManager?, expectedType: Int, name: String) {
        val controller = Robolectric.buildService(HostService::class.java).create()
        val service = controller.get()
        try {
            HostService::class.java.getDeclaredMethod(
                "showSelectPanel", List::class.java, Boolean::class.javaPrimitiveType,
                String::class.java, String::class.java, Map::class.java,
            ).apply { isAccessible = true }.invoke(
                service, listOf(mapOf(
                    "video" to false,
                    "thumbRequest" to mapOf("cacheKey" to "a".repeat(64)),
                    "imageRequest" to mapOf("cacheKey" to "b".repeat(64)),
                )), false, null, null, null,
            )
            ShadowLooper.shadowMainLooper().idle()
            val manager = window ?: service.getSystemService(Context.WINDOW_SERVICE) as WindowManager
            val panel = Shadow.extract<ShadowWindowManagerImpl>(manager)
                .views.filterIsInstance<SelectPanelView>().single()
            assertEquals(expectedType, (panel.layoutParams as WindowManager.LayoutParams).type)
            fun field(key: String) = SelectPanelView::class.java.getDeclaredField(key)
                .apply { isAccessible = true }.get(panel) as View
            val spinner = field("previewProgress")
            val params = spinner.layoutParams as FrameLayout.LayoutParams
            assertEquals(Gravity.CENTER, params.gravity)
            assertEquals(144, params.width)
            assertEquals(144, params.height)
            assertEquals(View.GONE, spinner.visibility)
            SelectPanelView::class.java.getDeclaredMethod("showPreview", Int::class.javaPrimitiveType)
                .apply { isAccessible = true }.invoke(panel, 0)
            assertEquals(View.VISIBLE, spinner.visibility)
            spinner.layout(0, 0, 144, 144)
            fun frame(): Bitmap {
                val bitmap = Bitmap.createBitmap(144, 144, Bitmap.Config.ARGB_8888)
                spinner.draw(Canvas(bitmap))
                return bitmap
            }
            val image = frame()
            assertEquals(Color.TRANSPARENT, image.getPixel(0, 0))
            assertEquals(0x99000000.toInt(), image.getPixel(72, 72))
            val white = (0 until 144).sumOf { x ->
                (0 until 144).count { y -> image.getPixel(x, y) == Color.WHITE }
            }
            assertTrue("A thin open arc must cover about 1450 white pixels: $white", white in 1150..1700)
            org.robolectric.shadows.ShadowSystemClock.advanceBy(250, TimeUnit.MILLISECONDS)
            assertFalse(image.sameAs(frame()))
            System.getenv("EASYSAVE_SCREENSHOT_DIR")?.takeIf { it.isNotBlank() }?.let {
                val output = File(it, "preview-spinner-$name.png")
                output.parentFile!!.mkdirs()
                output.outputStream().use { stream ->
                    assertTrue(image.compress(Bitmap.CompressFormat.PNG, 100, stream))
                }
            }
        } finally {
            controller.destroy()
        }
    }
}
