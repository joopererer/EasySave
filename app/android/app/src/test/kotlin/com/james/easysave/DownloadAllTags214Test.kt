package com.james.easysave

import android.app.Activity
import android.content.Context
import android.graphics.Rect
import android.view.HapticFeedbackConstants
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup
import android.widget.TextView
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowLooper

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "zh-rCN-w390dp-h844dp-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class DownloadAllTags214Test {
    private fun texts(view: View): List<TextView> = when (view) {
        is TextView -> listOf(view)
        is ViewGroup -> (0 until view.childCount).flatMap { texts(view.getChildAt(it)) }
        else -> emptyList()
    }

    private fun shown(view: View) = texts(view).filter { it.isShown }

    private fun panel(
        tags: List<Map<String, Any>>,
        check: SelectPanelView.(MutableList<List<Int>?>) -> Unit,
    ) {
        val controller = Robolectric.buildActivity(Activity::class.java).setup()
        val results = mutableListOf<List<Int>?>()
        val panel = SelectPanelView(controller.get()) { results.add(it) }
        try {
            controller.get().setContentView(panel)
            panel.setPostMetadata("城市漫步", null)
            panel.setRecentTags(orderedRecentTags(tags))
            panel.showTagsOnly()
            ShadowLooper.shadowMainLooper().idle()
            measurePanel(panel)
            panel.check(results)
        } finally {
            panel.release()
            controller.pause().stop().destroy()
        }
    }

    private val tags = listOf(
        mapOf("id" to 3, "name" to "旅行", "linked" to true),
        mapOf("id" to 4, "name" to "美食", "linked" to false),
        mapOf("id" to -1, "name" to "收藏", "linked" to false, "favorite" to true),
    )

    @Test fun onlyTagsAreShownAndTheFavouriteIsFirst() = panel(tags) {
        assertEquals(
            listOf("城市漫步", "选择要加上的标签，确认后下载全部内容", "⭐ 收藏", "旅行", "美食", "取消", "开始下载"),
            shown(this).map { it.text.toString() },
        )
        val sheet = getChildAt(0)
        assertTrue("wraps its content", sheet.height < height / 2)
        assertEquals(height, sheet.bottom)
        capturePanel(this, "214-tags-only")
    }

    @Test fun confirmingReturnsThePickedTags() = panel(tags) { results ->
        shown(this).first { it.text == "⭐ 收藏" }.performClick()
        shown(this).first { it.text == "美食" }.performClick()
        shown(this).first { it.text == "开始下载" }.performClick()
        ShadowLooper.shadowMainLooper().idle()
        assertEquals(listOf(emptyList<Int>()), results.toList())
        assertEquals(listOf(-1L, 4L), selectedTagIds)
        // A second tap does nothing until Dart asks for another try.
        shown(this).first { it.text == "开始下载" }.performClick()
        ShadowLooper.shadowMainLooper().idle()
        assertEquals(1, results.size)
        allowSelectionRetry()
        shown(this).first { it.text == "开始下载" }.performClick()
        ShadowLooper.shadowMainLooper().idle()
        assertEquals(2, results.size)
    }

    @Test fun cancelOutsideAndBackAllReturnNothing() {
        val ways = listOf<SelectPanelView.() -> Unit>(
            { shown(this).first { it.text == "取消" }.performClick() },
            { performClick() },
            { dispatchKeyEvent(KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_BACK)) },
        )
        for (way in ways) panel(tags) { results ->
            shown(this).first { it.text == "美食" }.performClick()
            assertTrue("a tap inside the sheet stays there", getChildAt(0).isClickable)
            way()
            ShadowLooper.shadowMainLooper().idle()
            assertEquals(listOf<List<Int>?>(null), results.toList())
        }
    }

    @Test fun manyTagsScrollAboveTheButtons() = panel(
        (1..80).map { mapOf("id" to it, "name" to "标签名称$it", "linked" to false) },
    ) {
        val download = shown(this).first { it.text == "开始下载" }
        val list = generateSequence(shown(this).first { it.text == "标签名称1" } as View) {
            it.parent as? View
        }.first { it is TagListView }
        assertTrue(list.canScrollVertically(1))
        val place = Rect(0, 0, download.width, download.height)
        offsetDescendantRectToMyCoords(download, place)
        assertTrue("$place in $height", place.bottom <= height)
        assertTrue(getChildAt(0).height < height)
    }

    /** Opens the menu the way a link from the clipboard does. */
    private fun menu(service: OverlayService): ViewGroup {
        OverlayService::class.java.getDeclaredField("pendingText")
            .apply { isAccessible = true }.set(service, "https://xhslink.cn/o/pSk2BZw53J")
        OverlayService::class.java.getDeclaredMethod("showMenu")
            .apply { isAccessible = true }.invoke(service)
        return OverlayService::class.java.getDeclaredField("menu")
            .apply { isAccessible = true }.get(service) as ViewGroup
    }

    private fun item(menu: ViewGroup, label: String) =
        texts(menu).first { it.text == label }.parent as View

    private fun nextMode(): String? =
        shadowOf(RuntimeEnvironment.getApplication()).nextStartedService?.getStringExtra("mode")

    @Test fun longPressAsksForTagsAndATapDoesNot() {
        val service = Robolectric.buildService(OverlayService::class.java).get()
        val all = item(menu(service), "全部下载")
        assertTrue(all.performLongClick())
        assertEquals(HapticFeedbackConstants.LONG_PRESS, shadowOf(all).lastHapticFeedbackPerformed())
        assertEquals("all_tags", nextMode())
        assertNull(nextMode())

        item(menu(service), "全部下载").performClick()
        assertEquals("all", nextMode())
        assertFalse(item(menu(service), "选择下载").isLongClickable)
    }

    @Test fun theHintIsShownOnceEver() {
        val hint = "长按“全部下载”可先选标签"
        val first = Robolectric.buildService(OverlayService::class.java).get()
        assertEquals(1, texts(menu(first)).count { it.text == hint })
        assertEquals(0, texts(menu(first)).count { it.text == hint })
        val later = Robolectric.buildService(OverlayService::class.java).get()
        assertEquals(0, texts(menu(later)).count { it.text == hint })
        assertTrue(
            RuntimeEnvironment.getApplication()
                .getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                .getBoolean(OverlayService.TAG_HINT_SHOWN, false),
        )
    }
}
