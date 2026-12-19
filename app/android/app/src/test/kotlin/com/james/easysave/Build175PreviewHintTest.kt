package com.james.easysave

import android.app.Activity
import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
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
class Build175PreviewHintTest {
    @Test fun previewHintSitsBelowNumberEvenWhenThumbnailsEnabled() {
        val controller = Robolectric.buildActivity(Activity::class.java).setup()
        val activity = controller.get()
        val panel = SelectPanelView(activity) {}
        try {
            activity.setContentView(panel)
            panel.setPostMetadata("城市漫步", null)
            panel.setItems(listOf(
                mapOf("video" to false),
                mapOf("thumbRequest" to mapOf("requiresAppPreview" to true)),
                mapOf("thumbRequest" to mapOf("cacheKey" to "sample"))
            ))
            ShadowLooper.shadowMainLooper().idle()
            fun checkLayout() {
                measurePanel(panel)
                val hints = arrayListOf<View>()
                panel.findViewsWithText(hints, "请在 App 内预览", View.FIND_VIEWS_WITH_TEXT)
                assertEquals(2, hints.size)
                hints.forEachIndexed { index, hint ->
                    val stack = hint.parent as LinearLayout
                    val number = stack.getChildAt(0) as TextView
                    assertEquals((index + 1).toString(), number.text.toString())
                    assertTrue(number.bottom <= hint.top)
                    assertTrue(hint.bottom <= stack.height && hint.height > 0)
                }
            }
            checkLayout()
            capturePanel(panel, "175-native-hint")
            val toggles = arrayListOf<View>()
            panel.findViewsWithText(toggles, "显示预览图", View.FIND_VIEWS_WITH_TEXT)
            toggles.single().performClick()
            checkLayout()
        } finally {
            panel.release()
            controller.pause().stop().destroy()
        }
    }
}

internal fun measurePanel(panel: SelectPanelView) {
    panel.measure(View.MeasureSpec.makeMeasureSpec(780, View.MeasureSpec.EXACTLY),
        View.MeasureSpec.makeMeasureSpec(1688, View.MeasureSpec.EXACTLY))
    panel.layout(0, 0, 780, 1688)
}

internal fun capturePanel(panel: SelectPanelView, name: String) {
    val output = System.getenv("EASYSAVE_TAG_SCREENSHOTS") ?: return
    val image = Bitmap.createBitmap(panel.width, panel.height, Bitmap.Config.ARGB_8888)
    try {
        panel.draw(Canvas(image))
        File(output, "$name.png").outputStream().use {
            assertTrue(image.compress(Bitmap.CompressFormat.PNG, 100, it))
        }
    } finally {
        image.recycle()
    }
}
