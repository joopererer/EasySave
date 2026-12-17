package com.james.easysave

import android.app.Activity
import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import android.widget.HorizontalScrollView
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
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "zh-rCN-w390dp-h844dp-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class NativeOverflowTest {
    @Test fun recentTagsShowOnlyOverflowingEdges() {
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
            val w = 780
            val h = 1688
            panel.measure(View.MeasureSpec.makeMeasureSpec(w, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(h, View.MeasureSpec.EXACTLY))
            panel.layout(0, 0, w, h)
            assertFalse(strip.canScrollHorizontally(-1))
            assertTrue(strip.canScrollHorizontally(1))
            strip.scrollTo((row.width - strip.width) / 2, 0)
            assertTrue(strip.canScrollHorizontally(-1))
            assertTrue(strip.canScrollHorizontally(1))
            System.getenv("EASYSAVE_TAG_SCREENSHOTS")?.let { output ->
                val image = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                panel.draw(Canvas(image))
                File(output, "174-native-overflow.png").outputStream().use {
                    assertTrue(image.compress(Bitmap.CompressFormat.PNG, 100, it))
                }
                image.recycle()
            }
            strip.scrollTo(row.width, 0)
            assertFalse(strip.canScrollHorizontally(1))
        } finally {
            panel.release()
            controller.pause().stop().destroy()
        }
    }
}
