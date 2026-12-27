package com.james.easysave

import android.app.Activity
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
import org.robolectric.shadows.ShadowToast

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "zh-rCN-w390dp-h844dp-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class SelectPanelAllTags213Test {
    private class Opened(val panel: SelectPanelView, val sheet: LinearLayout, val bar: LinearLayout) {
        val strip = bar.getChildAt(1) as TagScrollView
        val row = strip.getChildAt(0) as LinearLayout
        val toggle = bar.getChildAt(2) as TextView
        val list get() = sheet.getChildAt(sheet.indexOfChild(bar) + 1) as TagListView
        val flow get() = list.getChildAt(0) as TagFlowLayout
        fun names(group: android.view.ViewGroup) =
            List(group.childCount) { (group.getChildAt(it) as TextView).text.toString() }
    }

    private fun open(tags: List<Map<String, Any>>, check: Opened.() -> Unit) {
        val controller = Robolectric.buildActivity(Activity::class.java).setup()
        val panel = SelectPanelView(controller.get()) {}
        try {
            controller.get().setContentView(panel)
            val sheet = panel.getChildAt(0) as LinearLayout
            val count = sheet.childCount
            panel.setPostMetadata("城市漫步", null)
            panel.setRecentTags(orderedRecentTags(tags))
            panel.setItems(List(3) { mapOf("video" to false) })
            ShadowLooper.shadowMainLooper().idle()
            measurePanel(panel)
            Opened(panel, sheet, sheet.getChildAt(count - 1) as LinearLayout).check()
        } finally {
            panel.release()
            controller.pause().stop().destroy()
        }
    }

    private fun tags(count: Int, linked: Set<Int> = emptySet()) =
        (1..count).map { mapOf("id" to it, "name" to "标签名称$it", "linked" to (it in linked)) }

    @Test fun allTagsOpenInRowsThatScroll() = open(tags(40, linked = setOf(30))) {
        assertEquals(40, row.childCount)
        assertEquals("标签名称30", names(row).first())
        assertEquals("全部", toggle.text.toString())
        row.getChildAt(1).performClick()

        toggle.performClick()
        measurePanel(panel)
        assertEquals("收起", toggle.text.toString())
        assertEquals(View.INVISIBLE, strip.visibility)
        assertEquals(40, flow.childCount)
        assertTrue(flow.getChildAt(0).isSelected)
        assertTrue(flow.getChildAt(1).isSelected)
        val tops = (0 until flow.childCount).map { flow.getChildAt(it).top }
        assertTrue(tops.toSet().size > 5)
        assertEquals(tops.sorted(), tops)
        for (i in 0 until flow.childCount) assertTrue(flow.getChildAt(i).right <= flow.width)
        assertTrue(list.canScrollVertically(1))
        val download = sheet.getChildAt(sheet.childCount - 1)
        assertTrue(list.bottom <= download.top)
        assertTrue(download.bottom <= sheet.height)
        capturePanel(panel, "213-native-expanded")

        // The last tag is reachable and stays in sight after closing the list.
        list.scrollTo(0, flow.height)
        assertFalse(list.canScrollVertically(1))
        flow.getChildAt(39).performClick()
        assertEquals(listOf(1L, 40L), panel.selectedTagIds)
        toggle.performClick()
        measurePanel(panel)
        assertEquals(View.VISIBLE, strip.visibility)
        assertEquals(View.GONE, list.visibility)
        assertEquals(40, row.childCount)
        assertEquals(listOf("标签名称30", "标签名称1", "标签名称40", "标签名称2"), names(row).take(4))
        capturePanel(panel, "213-native-collapsed")

        toggle.performClick()
        toggle.performClick()
        assertEquals(listOf(1L, 40L), panel.selectedTagIds)
        assertEquals(40, row.childCount)
    }

    @Test fun moreThanAPostCanHoldIsRefusedWithAMessage() = open(tags(25, linked = setOf(1, 2))) {
        for (i in 2 until 20) row.getChildAt(i).performClick()
        assertEquals(18, panel.selectedTagIds.size)
        assertNull(ShadowToast.getLatestToast())
        row.getChildAt(20).performClick()
        assertEquals(18, panel.selectedTagIds.size)
        assertFalse(row.getChildAt(20).isSelected)
        assertEquals("每个帖子最多 20 个标签", ShadowToast.getTextOfLatestToast())

        // Taking one away makes room.
        row.getChildAt(2).performClick()
        row.getChildAt(20).performClick()
        assertEquals(18, panel.selectedTagIds.size)
        assertTrue(21L in panel.selectedTagIds)
    }
}
