package com.james.easysave

import android.content.Context
import android.content.Intent
import android.provider.Settings
import android.view.WindowManager
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadow.api.Shadow
import org.robolectric.shadows.ShadowLooper
import org.robolectric.shadows.ShadowWindowManagerImpl

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ShareToChooseActivityTest {

    private class FakeResult : MethodChannel.Result {
        override fun success(result: Any?) {}
        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {}
        override fun notImplemented() {}
    }

    private fun shareIntent(text: String): Intent {
        return Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_TEXT, text)
        }
    }

    private fun startHostServiceWithFakeEngine(): Pair<HostService, MethodChannel.MethodCallHandler> {
        val controller = Robolectric.buildService(HostService::class.java)
        val service = controller.create().get()
        var dartHandler: MethodChannel.MethodCallHandler? = null
        service.testEngineFactory = { handler ->
            dartHandler = handler
            object : HostService.TestEngineHandle {
                override fun sendSubmit(task: Map<String, Any?>) {}
                override fun destroy() {}
            }
        }
        val submit = Intent(service, HostService::class.java).apply {
            action = HostService.ACTION_SUBMIT
            putExtra(HostService.EXTRA_TEXT, "https://www.xiaohongshu.com/explore/abc123")
            putExtra(HostService.EXTRA_MODE, "select")
            putExtra(HostService.EXTRA_SOURCE, "share_choose")
        }
        service.onStartCommand(submit, 0, 1)
        dartHandler!!.onMethodCall(MethodCall("ready", null), FakeResult())
        return service to dartHandler!!
    }

    @After
    fun tearDown() {
        HostService.setSelectActivity(null)
    }

    @Test
    fun registeredBeforeHostServiceStarts_remainsReachableForColdStart() {
        val activity = Robolectric.buildActivity(
            ShareToChooseActivity::class.java,
            shareIntent("https://www.xiaohongshu.com/explore/abc123"),
        ).create().start().resume().get()

        assertSame(activity, HostService.currentSelectActivity())

        val (_, dartHandler) = startHostServiceWithFakeEngine()
        assertSame(activity, HostService.currentSelectActivity())

        dartHandler.onMethodCall(MethodCall("unmountSelectPanel", null), FakeResult())
        assertTrue(activity.isFinishing)
        assertNull(HostService.currentSelectActivity())
    }

    @Test
    fun finishesAfterStartingDownload_viaUnmountSelectPanel() {
        val activity = Robolectric.buildActivity(
            ShareToChooseActivity::class.java,
            shareIntent("https://www.xiaohongshu.com/explore/abc123"),
        ).create().start().resume().get()
        val (_, dartHandler) = startHostServiceWithFakeEngine()

        dartHandler.onMethodCall(MethodCall("unmountSelectPanel", null), FakeResult())

        assertTrue(activity.isFinishing)
    }

    @Test
    fun finishesAfterCancellingOrClosingPanel_viaIdle() {
        val activity = Robolectric.buildActivity(
            ShareToChooseActivity::class.java,
            shareIntent("https://www.xiaohongshu.com/explore/abc123"),
        ).create().start().resume().get()
        val (_, dartHandler) = startHostServiceWithFakeEngine()

        dartHandler.onMethodCall(MethodCall("idle", null), FakeResult())

        assertTrue(activity.isFinishing)
    }

    @Test
    fun finishesOnBackPressed() {
        val activity = Robolectric.buildActivity(
            ShareToChooseActivity::class.java,
            shareIntent("https://www.xiaohongshu.com/explore/abc123"),
        ).create().start().resume().get()

        @Suppress("DEPRECATION")
        activity.onBackPressed()

        assertTrue(activity.isFinishing)
        assertNull(HostService.currentSelectActivity())
    }

    @Test
    fun finishesOnParseError() {
        val activity = Robolectric.buildActivity(
            ShareToChooseActivity::class.java,
            shareIntent("https://www.xiaohongshu.com/explore/abc123"),
        ).create().start().resume().get()
        val (_, dartHandler) = startHostServiceWithFakeEngine()

        dartHandler.onMethodCall(
            MethodCall(
                "error",
                mapOf(
                    "url" to "https://www.xiaohongshu.com/explore/abc123",
                    "code" to "INVALID_PAGE",
                    "message" to "解析失败",
                ),
            ),
            FakeResult(),
        )

        assertTrue(activity.isFinishing)
        assertEquals(null, HostService.currentSelectActivity())
    }

    @Test
    fun finishesOnLoginRequiredError() {
        val activity = Robolectric.buildActivity(
            ShareToChooseActivity::class.java,
            shareIntent("https://www.xiaohongshu.com/explore/abc123"),
        ).create().start().resume().get()
        val (_, dartHandler) = startHostServiceWithFakeEngine()

        dartHandler.onMethodCall(
            MethodCall(
                "error",
                mapOf(
                    "url" to "https://www.xiaohongshu.com/explore/abc123",
                    "code" to "LOGIN_REQUIRED",
                    "message" to "需要登录后重试",
                ),
            ),
            FakeResult(),
        )

        assertTrue(activity.isFinishing)
        assertNull(HostService.currentSelectActivity())
    }

    @Test
    fun showSelectPanel_shareChoosePath_mountsToActivityWindowWithApplicationType() {
        val activity = Robolectric.buildActivity(
            ShareToChooseActivity::class.java,
            shareIntent("https://www.xiaohongshu.com/explore/abc123"),
        ).create().start().resume().get()
        val (_, dartHandler) = startHostServiceWithFakeEngine()

        dartHandler.onMethodCall(
            MethodCall(
                "showSelectPanel",
                mapOf(
                    "items" to listOf(mapOf("video" to false, "saved" to false)),
                    "stickyPreview" to false,
                    "postUrl" to "https://www.xiaohongshu.com/explore/abc123",
                ),
            ),
            FakeResult(),
        )
        ShadowLooper.shadowMainLooper().idle()

        val actWm = Shadow.extract<ShadowWindowManagerImpl>(activity.windowManager)
        val mounted = actWm.views.filterIsInstance<SelectPanelView>()
        assertEquals("SelectPanelView must be added to ShareToChooseActivity's WindowManager", 1, mounted.size)
        val lp = mounted.single().layoutParams as WindowManager.LayoutParams
        assertEquals(WindowManager.LayoutParams.TYPE_APPLICATION, lp.type)
        assertFalse(activity.isFinishing)
    }

    @Test
    fun showSelectPanel_shareChoosePath_worksWithoutOverlayPermission() {
        val activity = Robolectric.buildActivity(
            ShareToChooseActivity::class.java,
            shareIntent("https://www.xiaohongshu.com/explore/abc123"),
        ).create().start().resume().get()
        assertFalse(Settings.canDrawOverlays(activity))

        val (_, dartHandler) = startHostServiceWithFakeEngine()
        dartHandler.onMethodCall(
            MethodCall(
                "showSelectPanel",
                mapOf(
                    "items" to listOf(mapOf("video" to false, "saved" to false)),
                    "stickyPreview" to false,
                ),
            ),
            FakeResult(),
        )
        ShadowLooper.shadowMainLooper().idle()

        val actWm = Shadow.extract<ShadowWindowManagerImpl>(activity.windowManager)
        assertEquals(1, actWm.views.filterIsInstance<SelectPanelView>().size)
        assertFalse(activity.isFinishing)

        // Closing the panel via unmountSelectPanel finishes the Activity cleanly.
        dartHandler.onMethodCall(MethodCall("unmountSelectPanel", null), FakeResult())
        assertTrue(activity.isFinishing)
        assertEquals(0, actWm.views.filterIsInstance<SelectPanelView>().size)
    }

    @Test
    fun showSelectPanel_bubblePath_stillMountsWithApplicationOverlay() {
        HostService.setSelectActivity(null)
        val (service, dartHandler) = startHostServiceWithFakeEngine()

        dartHandler.onMethodCall(
            MethodCall(
                "showSelectPanel",
                mapOf(
                    "items" to listOf(mapOf("video" to false, "saved" to false)),
                    "stickyPreview" to false,
                ),
            ),
            FakeResult(),
        )
        ShadowLooper.shadowMainLooper().idle()

        val svcWm = Shadow.extract<ShadowWindowManagerImpl>(
            service.getSystemService(Context.WINDOW_SERVICE) as WindowManager,
        )
        val mounted = svcWm.views.filterIsInstance<SelectPanelView>()
        assertEquals(1, mounted.size)
        val lp = mounted.single().layoutParams as WindowManager.LayoutParams
        assertEquals(WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY, lp.type)
    }
}
