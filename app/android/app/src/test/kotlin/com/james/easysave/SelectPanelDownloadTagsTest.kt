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
class SelectPanelDownloadTagsTest {
    @Test fun recentOnlySingleRowKeepsTapOrderAndRetries() {
        val controller = Robolectric.buildActivity(Activity::class.java).setup()
        val activity = controller.get()
        var picked: List<Int>? = null
        val panel = SelectPanelView(activity) { picked = it }
        try {
            activity.setContentView(panel)
            val sheet = panel.getChildAt(0) as LinearLayout
            val count = sheet.childCount
            panel.setRecentTags(emptyList<Any>())
            assertEquals(count, sheet.childCount)
            val labels = listOf("旅行", "摄影", "建筑", "灵感", "日常", "周末", "风景", "美食", "第九个")
            panel.setRecentTags(labels.mapIndexed { i, name ->
                mapOf("name" to name, "id" to i + 1, "linked" to (i == 7))
            })
            panel.setPostMetadata("城市漫步 · 周末的光影", null)
            panel.setItems(List(3) { index ->
                mapOf("video" to false, "thumbRequest" to mapOf("cacheKey" to "sample-$index"))
            })
            ShadowLooper.shadowMainLooper().idle()
            val bar = sheet.getChildAt(count - 1) as LinearLayout
            assertEquals("添加标签", (bar.getChildAt(0) as TextView).text.toString())
            val strip = bar.getChildAt(1) as HorizontalScrollView
            val row = strip.getChildAt(0) as LinearLayout
            assertEquals(8, row.childCount)
            row.getChildAt(7).performClick()
            row.getChildAt(2).performClick()
            row.getChildAt(0).performClick()
            assertEquals(listOf(3L, 1L), panel.selectedTagIds)
            val output = System.getenv("EASYSAVE_TAG_SCREENSHOTS")
            if (output != null) {
                val w = 780
                val h = 1688
                panel.measure(View.MeasureSpec.makeMeasureSpec(w, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(h, View.MeasureSpec.EXACTLY))
                panel.layout(0, 0, w, h)
                val image = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                panel.draw(Canvas(image))
                File(output, "173-native.png").outputStream().use {
                    assertTrue(image.compress(Bitmap.CompressFormat.PNG, 100, it))
                }
                image.recycle()
            }
            val download = sheet.getChildAt(count) as TextView
            download.performClick()
            ShadowLooper.shadowMainLooper().idle()
            assertEquals(listOf(0, 1, 2), picked)
            panel.allowSelectionRetry()
            assertTrue(download.isEnabled)
            row.getChildAt(2).performClick()
            assertEquals(listOf(1L), panel.selectedTagIds)
        } finally {
            panel.release()
            controller.pause().stop().destroy()
        }
    }
}
