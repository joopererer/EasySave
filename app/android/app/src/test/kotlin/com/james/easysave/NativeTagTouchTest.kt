package com.james.easysave

import android.app.Activity
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w390dp-h844dp-xhdpi")
class NativeTagTouchTest {
    @Test fun labelAndEmptySpaceKeepBothSelectionsAndPanelOpen() {
        val controller = Robolectric.buildActivity(Activity::class.java).setup()
        val activity = controller.get()
        val results = mutableListOf<List<Int>?>()
        val panel = SelectPanelView(activity) { results.add(it) }
        try {
            activity.setContentView(panel)
            panel.setRecentTags(listOf(mapOf("id" to 7, "name" to "旅行")))
            panel.setItems(listOf(mapOf("video" to false)))
            val main = ShadowLooper.shadowMainLooper()
            main.idle()
            panel.measure(View.MeasureSpec.makeMeasureSpec(780, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(1688, View.MeasureSpec.EXACTLY))
            panel.layout(0, 0, 780, 1688)
            val sheet = panel.getChildAt(0) as LinearLayout
            val bar = sheet.getChildAt(sheet.childCount - 2) as LinearLayout
            val strip = bar.getChildAt(1) as HorizontalScrollView
            val chip = (strip.getChildAt(0) as LinearLayout).getChildAt(0)
            fun tap(view: View, dx: Int = view.width / 2) {
                val pos = IntArray(2)
                val origin = IntArray(2)
                view.getLocationInWindow(pos)
                panel.getLocationInWindow(origin)
                val now = SystemClock.uptimeMillis()
                for (action in listOf(MotionEvent.ACTION_DOWN, MotionEvent.ACTION_UP)) {
                    val event = MotionEvent.obtain(now, now, action,
                        (pos[0] - origin[0] + dx).toFloat(),
                        (pos[1] - origin[1] + view.height / 2).toFloat(), 0)
                    panel.dispatchTouchEvent(event)
                    event.recycle()
                }
                main.idle()
            }
            tap(chip)
            assertEquals(listOf(7L), panel.selectedTagIds)
            tap(bar.getChildAt(0))
            tap(bar, bar.width - 4)
            assertTrue(results.isEmpty())
            assertEquals(listOf(7L), panel.selectedTagIds)
            tap(sheet.getChildAt(sheet.childCount - 1))
            assertEquals(listOf(listOf(0)), results)
            assertEquals(listOf(7L), panel.selectedTagIds)
        } finally {
            panel.release()
            controller.pause().stop().destroy()
        }
    }
}
