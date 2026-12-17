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
class NativeTagPlusTest {
    @Test fun plusShowsHelpAndPreservesOpenSelection() {
        val controller = Robolectric.buildActivity(Activity::class.java).setup()
        val activity = controller.get()
        var finished = false
        val panel = SelectPanelView(activity) { finished = true }
        try {
            activity.setContentView(panel)
            val sheet = panel.getChildAt(0) as LinearLayout
            val count = sheet.childCount
            panel.setRecentTags(emptyList<Any>())
            assertEquals(count, sheet.childCount)
            panel.setRecentTags(listOf("旅行", "摄影", "周末", "美食", "城市漫步").mapIndexed { i, name ->
                mapOf("name" to name, "id" to i + 1)
            })
            panel.setPostMetadata("城市漫步 · 周末的光影", null)
            panel.setItems(List(3) { mapOf("video" to false) })
            ShadowLooper.shadowMainLooper().idle()
            val bar = sheet.getChildAt(count - 1) as LinearLayout
            val strip = bar.getChildAt(1) as HorizontalScrollView
            val row = strip.getChildAt(0) as LinearLayout
            row.getChildAt(0).performClick()
            val plus = bar.getChildAt(2) as TextView
            assertEquals("＋", plus.text.toString())
            plus.performClick()
            ShadowLooper.shadowMainLooper().idle()
            assertEquals("新标签请在 EasySave 内创建",
                org.robolectric.shadows.ShadowToast.getTextOfLatestToast())
            assertFalse(finished)
            assertEquals(listOf(1L), panel.selectedTagIds)
            row.getChildAt(1).performClick()
            assertEquals(listOf(1L, 2L), panel.selectedTagIds)
            val w = 780
            val h = 1688
            panel.measure(View.MeasureSpec.makeMeasureSpec(w, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(h, View.MeasureSpec.EXACTLY))
            panel.layout(0, 0, w, h)
            System.getenv("EASYSAVE_TAG_SCREENSHOTS")?.let { output ->
                val image = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                panel.draw(Canvas(image))
                File(output, "174-native-plus.png").outputStream().use {
                    assertTrue(image.compress(Bitmap.CompressFormat.PNG, 100, it))
                }
                image.recycle()
            }
        } finally {
            panel.release()
            controller.pause().stop().destroy()
        }
    }
}
