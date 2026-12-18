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
            capturePanel(panel, "175-native-$mode")
            val bitmap = android.graphics.Bitmap.createBitmap(strip.width, strip.height,
                android.graphics.Bitmap.Config.ARGB_8888)
            try {
                strip.draw(android.graphics.Canvas(bitmap).apply { translate(-strip.scrollX.toFloat(), 0f) })
                val density = strip.resources.displayMetrics.density
                val x = (12 * density).toInt()
                val y = strip.height / 2 - (8 * density).toInt()
                assertEquals(0xFF1C1B1A.toInt(), bitmap.getPixel(x, y))
                assertEquals(0xFF1C1B1A.toInt(), bitmap.getPixel(strip.width - x, y))
            } finally {
                bitmap.recycle()
            }
        } finally {
            panel.release()
            controller.pause().stop().destroy()
        }
    }
}
