package com.james.easysave

import android.content.Context
import android.content.Intent
import android.graphics.*
import android.graphics.drawable.BitmapDrawable
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.ImageView
import android.widget.TextView
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.robolectric.Robolectric
import org.robolectric.shadow.api.Shadow
import org.robolectric.shadows.ShadowLooper
import org.robolectric.shadows.ShadowWindowManagerImpl
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.TimeUnit

abstract class SelectPanelStillPreviewAssertions(private val share: Boolean) {
    private val looper get() = ShadowLooper.shadowMainLooper()
    private val controller by lazy { Robolectric.buildService(HostService::class.java).create() }
    private var activity: ShareToChooseActivity? = null
    private lateinit var panel: SelectPanelView
    private val bridge = Bridge()
    private val entry get() = if (share) "share" else "bubble"
    private val image get() = field("previewImage") as ImageView
    private val spinner get() = field("previewProgress") as View
    private val failure get() = field("previewFailure") as TextView
    private val overlay get() = field("previewOverlay") as View
    private val bitmap get() = (image.drawable as? BitmapDrawable)?.bitmap
    private val temp = mutableListOf<File>()

    private class Bridge : BinaryMessenger {
        val replies = mutableListOf<BinaryMessenger.BinaryReply>()
        val invalidated = mutableListOf<Int>()
        override fun send(channel: String, message: ByteBuffer?) = send(channel, message, null)
        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {
            message!!.flip()
            val call = StandardMethodCodec.INSTANCE.decodeMethodCall(message)
            when (call.method) {
                "loadPreviewHd" -> replies.add(callback!!)
                "previewHdDecodeFailed" -> invalidated.add(call.argument<Int>("index")!!)
            }
        }
        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {}
        fun reply(index: Int, path: String?) {
            val encoded = StandardMethodCodec.INSTANCE.encodeSuccessEnvelope(path)
            encoded.flip()
            replies[index].reply(encoded)
        }
    }

    @Before fun setup() {
        HostService.setSelectActivity(null)
        NativeThumbBitmaps.remove("d".repeat(64))
        NativeThumbBitmaps.remove("e".repeat(64))
        if (share) {
            val intent = Intent(Intent.ACTION_SEND).apply {
                type = "text/plain"
                putExtra(Intent.EXTRA_TEXT, "https://www.xiaohongshu.com/explore/abc123")
            }
            activity = Robolectric.buildActivity(ShareToChooseActivity::class.java, intent)
                .create().start().resume().get()
        }
        val service = controller.get()
        HostService::class.java.getDeclaredField("channel").apply {
            isAccessible = true
            set(service, MethodChannel(bridge, "test"))
        }
    }

    @After fun cleanup() {
        controller.destroy()
        activity?.finish()
        HostService.setSelectActivity(null)
        temp.forEach { it.delete() }
    }

    private fun field(name: String) = SelectPanelView::class.java.getDeclaredField(name)
        .apply { isAccessible = true }.get(panel)

    private fun mount(sticky: Boolean = true, width: Int = 300, height: Int = 400) {
        val service = controller.get()
        val rows = List(2) { i -> mapOf(
            "imageWidth" to width, "imageHeight" to height,
            "thumbRequest" to mapOf("cacheKey" to (if (i == 0) "d" else "e").repeat(64)),
            "imageRequest" to mapOf("cacheKey" to "f".repeat(64)),
            "video" to false,
        ) }
        HostService::class.java.getDeclaredMethod(
            "showSelectPanel", List::class.java, Boolean::class.javaPrimitiveType,
            String::class.java, String::class.java, Map::class.java,
        ).apply { isAccessible = true }.invoke(service, rows, sticky, null, null, null)
        looper.idle()
        val manager = activity?.windowManager ?: service.getSystemService(Context.WINDOW_SERVICE) as WindowManager
        panel = Shadow.extract<ShadowWindowManagerImpl>(manager).views.filterIsInstance<SelectPanelView>().single()
        val type = (panel.layoutParams as WindowManager.LayoutParams).type
        assertEquals(if (share) WindowManager.LayoutParams.TYPE_APPLICATION else
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY, type)
    }

    private fun show(index: Int = 0, thumb: Bitmap? = null) {
        if (thumb != null) {
            val dm = panel.resources.displayMetrics
            val pixels = (dm.widthPixels - (28 * dm.density).toInt() - 2 * (8 * dm.density).toInt()) / 3
            NativeThumbBitmaps.put("${"d".repeat(64)}:$pixels", thumb, Long.MAX_VALUE)
        }
        SelectPanelView::class.java.getDeclaredMethod("showPreview", Int::class.javaPrimitiveType)
            .apply { isAccessible = true }.invoke(panel, index)
        looper.idle()
        layout()
        layout()
    }

    private fun layout() {
        fun exact(n: Int) = View.MeasureSpec.makeMeasureSpec(n, View.MeasureSpec.EXACTLY)
        overlay.measure(exact(1170), exact(2532))
        overlay.layout(0, 0, 1170, 2532)
    }

    private fun decoded(thumb: Bitmap, generation: Int = field("previewGeneration") as Int) {
        SelectPanelView::class.java.getDeclaredMethod("acceptStillThumbnail",
            Bitmap::class.java, Int::class.javaPrimitiveType)
            .apply { isAccessible = true }.invoke(panel, thumb, generation)
        layout()
    }

    private fun finishDecode() {
        val pool = field("pool") as ExecutorService
        // Both workers must reach the barrier after the queued decode.
        val ready = CountDownLatch(2)
        repeat(2) { pool.execute { ready.countDown(); ready.await() } }
        assertTrue(ready.await(10, TimeUnit.SECONDS))
        looper.idle()
        layout()
    }

    private fun fixture(bmp: Bitmap?): String {
        val file = File.createTempFile("still-hd-", ".png")
        temp.add(file)
        if (bmp != null) file.outputStream().use { assertTrue(bmp.compress(Bitmap.CompressFormat.PNG, 100, it)) }
        return file.path
    }

    private fun scene(w: Int = 90, h: Int = 120): Bitmap {
        val b = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        val c = Canvas(b)
        c.scale(w / 300f, h / 400f)
        val p = Paint(Paint.ANTI_ALIAS_FLAG)
        p.shader = LinearGradient(0f,0f,0f,400f,0xff293a75.toInt(),0xffffaf82.toInt(),Shader.TileMode.CLAMP)
        c.drawPaint(p)
        p.shader = null
        p.color = 0xffffe2ab.toInt()
        c.drawCircle(207f,125f,39f,p)
        for (i in 0..2) {
            p.color = intArrayOf(0xff766391.toInt(),0xff374368.toInt(),0xff172440.toInt())[i]
            val y = 207f + 52*i
            c.drawPath(Path().apply {
                moveTo(0f,y)
                lineTo(80f,y-57f+i*16)
                lineTo(200f,y+14f)
                lineTo(300f,y-34f)
                lineTo(300f,400f)
                lineTo(0f,400f)
                close()
            },p)
        }
        return b
    }

    private fun capture(state: String) {
        val dir = System.getenv("EASYSAVE_SCREENSHOT_DIR")?.takeIf { it.isNotBlank() } ?: return
        val b = Bitmap.createBitmap(1170,2532,Bitmap.Config.ARGB_8888)
        layout()
        overlay.draw(Canvas(b))
        File(dir,"preview-$entry-$state.png").outputStream().use {
            assertTrue(b.compress(Bitmap.CompressFormat.PNG,100,it))
        }
    }

    @Test fun stickyRetryPreservesTheFrameAndRejectsLateCallbacks() {
        mount()
        val thumb = scene()
        show(thumb = thumb)
        assertSame(thumb, bitmap)
        assertEquals(1170, image.width)
        assertEquals(1560, image.height)
        assertEquals(ImageView.ScaleType.FIT_CENTER, image.scaleType)
        assertEquals(View.VISIBLE, spinner.visibility)
        capture("placeholder")
        bridge.reply(0,null)
        assertEquals(View.VISIBLE,failure.visibility)
        assertEquals("加载失败，点击重试",failure.text.toString())
        assertEquals(View.GONE,spinner.visibility)
        assertSame(thumb, bitmap)
        capture("failed")
        repeat(3) { failure.performClick() }
        looper.idle()
        assertEquals(2,bridge.replies.size)
        bridge.reply(0,null)
        assertEquals(View.GONE,failure.visibility)
        assertEquals(View.VISIBLE,spinner.visibility)
        bridge.reply(1,fixture(scene(900,1200)))
        finishDecode()
        assertEquals(View.GONE,spinner.visibility)
        assertEquals(View.GONE,failure.visibility)
        assertEquals(1170,image.width)
        assertEquals(1560,image.height)
        assertEquals(900,bitmap!!.width)
        capture("hd")
        val hd = bitmap
        decoded(thumb)
        assertSame(hd, bitmap)
    }

    @Test fun squareMemoryAndAsyncThumbnailsFillWidthUntilHdArrives() {
        mount()
        val memory = scene(150,150)
        show(thumb = memory)
        val available = (image.parent as View).width
        assertEquals(1170, available)
        assertSame(memory, bitmap)
        assertEquals(available, image.width)
        assertEquals(available, image.height)
        val async = scene(180,180)
        decoded(async)
        assertSame(async, bitmap)
        assertEquals(available, image.width)
        assertEquals(available, image.height)
        assertEquals(ImageView.ScaleType.FIT_CENTER, image.scaleType)
        assertEquals(View.VISIBLE,spinner.visibility)
        bridge.reply(0,null)
        looper.idle()
        assertSame(async, bitmap)
        assertEquals("加载失败，点击重试",failure.text.toString())
        assertEquals(1,bridge.replies.size)
        failure.performClick()
        looper.idle()
        bridge.reply(1,fixture(scene(300,400)))
        finishDecode()
        assertEquals(300,bitmap!!.width)
        assertEquals(available, image.width)
        assertEquals(1560,image.height)
    }

    @Test fun holdFailureReleasesNormallyAndNextHoldRetriesOnce() {
        mount(sticky=false)
        show()
        bridge.reply(0,null)
        assertEquals("加载失败",failure.text.toString())
        assertFalse(failure.isClickable)
        val now = SystemClock.uptimeMillis()
        val up = MotionEvent.obtain(now,now,MotionEvent.ACTION_UP,10f,10f,0)
        panel.dispatchTouchEvent(up)
        up.recycle()
        looper.idle()
        assertEquals(View.GONE,overlay.visibility)
        show()
        assertEquals(2,bridge.replies.size)
        assertEquals(View.VISIBLE,spinner.visibility)
        assertEquals(View.GONE,failure.visibility)
        bridge.reply(1,fixture(scene()))
        finishDecode()
        assertNotNull(bitmap)
    }

    @Test fun unknownRatioUsesFirstThumbThenSwitchesDirectlyToHd() {
        mount(width=0,height=0)
        show(thumb=scene(150,150))
        assertEquals(1170,image.height)
        decoded(scene())
        assertEquals(1170,image.height)
        bridge.reply(0,fixture(scene(300,400)))
        finishDecode()
        assertEquals(1560,image.height)
        assertEquals(ImageView.ScaleType.FIT_CENTER,image.scaleType)
        decoded(scene(150,150))
        assertEquals(300,bitmap!!.width)
    }

    @Test fun landscapeAndUnknownSameAspectStayContained() {
        mount(width=0,height=0)
        show()
        decoded(scene(120,90))
        val before = image.height
        assertEquals(877,before)
        bridge.reply(0,fixture(scene(400,300)))
        finishDecode()
        assertEquals(before,image.height)
        assertEquals(1170,image.width)
        assertEquals(ImageView.ScaleType.FIT_CENTER,image.scaleType)
    }

    @Test fun oldPageIsIgnoredAndDecodeFailureReportsOnlyCurrentFile() {
        mount()
        show()
        val generation = field("previewGeneration") as Int
        show(1)
        decoded(scene(),generation)
        bridge.reply(0,null)
        assertNull(bitmap)
        assertEquals(View.GONE,failure.visibility)
        bridge.reply(1,fixture(null))
        finishDecode()
        assertEquals(listOf(1),bridge.invalidated)
        assertEquals(View.VISIBLE,failure.visibility)
        assertEquals(2,bridge.replies.size)
    }

    @Test fun onePercentBoundaryIsInclusive() {
        val frame = PreviewBounds(100,100)
        assertTrue(previewAspectMatches(101,100,frame))
        assertTrue(previewAspectMatches(99,100,frame))
        assertFalse(previewAspectMatches(102,100,frame))
        assertFalse(previewAspectMatches(98,100,frame))
    }
}
