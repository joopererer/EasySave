package com.james.easysave

import android.app.Activity
import android.widget.LinearLayout
import android.widget.TextView
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowLooper

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "zh-rCN-w390dp-h844dp-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class Build175ArrowTest {
    @Test @Config(qualifiers = "+notnight")
    fun lightSystem() = checkArrows("light")

    @Test @Config(qualifiers = "+night")
    fun darkSystem() = checkArrows("dark")

    private fun checkArrows(mode: String) {
        val controller = Robolectric.buildActivity(Activity::class.java).setup()
        val activity = controller.get()
        val panel = SelectPanelView(activity) {}
        try {
            activity.setContentView(panel)
            val sheet = panel.getChildAt(0) as LinearLayout
            val count = sheet.childCount
            val names = listOf("旅行", "摄影", "建筑", "灵感", "日常", "周末", "风景", "美食")
            panel.setRecentTags(orderedRecentTags(names.mapIndexed { i, name ->
                mapOf("name" to name, "id" to i + 1, "linked" to (i == 7))
            }))
            panel.setPostMetadata("城市漫步", null)
            panel.setItems(listOf(mapOf("video" to false)))
            ShadowLooper.shadowMainLooper().idle()
            val bar = sheet.getChildAt(count - 1) as LinearLayout
            val strip = bar.getChildAt(1) as TagScrollView
            val row = strip.getChildAt(0) as LinearLayout
            row.getChildAt(2).performClick()
            assertEquals(listOf(2L), panel.selectedTagIds)
            assertEquals("美食", (row.getChildAt(0) as TextView).text.toString())
            assertEquals("旅行", (row.getChildAt(1) as TextView).text.toString())
            measurePanel(panel)
            strip.scrollTo((row.width - strip.width) / 2, 0)
            assertTrue(strip.canScrollHorizontally(-1))
            assertTrue(strip.canScrollHorizontally(1))
            capturePanel(panel, "177-native-$mode")
            // A transparent row isolates the fade and arrow from the chip colors.
            row.visibility = android.view.View.INVISIBLE
            val bitmap = android.graphics.Bitmap.createBitmap(strip.width, strip.height,
                android.graphics.Bitmap.Config.ARGB_8888)
            try {
                strip.draw(android.graphics.Canvas(bitmap).apply { translate(-strip.scrollX.toFloat(), 0f) })
                val density = strip.resources.displayMetrics.density
                val y = strip.height / 2
                for (right in listOf(false, true)) {
                    fun pixel(dp: Float, dy: Float = 0f): Int {
                        val x = (dp * density).toInt()
                        return bitmap.getPixel(if (right) strip.width - 1 - x else x,
                            y + (dy * density).toInt())
                    }
                    assertTrue(android.graphics.Color.alpha(pixel(12f, -8f)) in 1..254)
                    assertEquals(android.graphics.Color.WHITE, pixel(12f, 2f))
                    assertEquals(android.graphics.Color.BLACK, pixel(12f, 4f))
                }
            } finally {
                bitmap.recycle()
            }
        } finally {
            panel.release()
            controller.pause().stop().destroy()
        }
    }
}
