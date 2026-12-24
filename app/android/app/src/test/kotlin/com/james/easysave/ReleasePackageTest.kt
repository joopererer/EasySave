package com.james.easysave

import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.os.Looper
import com.james.easysave.drive.DriveUploadChannels
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.nio.ByteBuffer

/** What the developer entries call is refused in a package named `1.19.0`. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ReleasePackageTest {
    private val context: Context get() = RuntimeEnvironment.getApplication()
    private val handlers = mutableMapOf<String, BinaryMessenger.BinaryMessageHandler>()
    private val messenger = object : BinaryMessenger {
        override fun send(channel: String, message: ByteBuffer?) = Unit
        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) = Unit
        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
            if (handler == null) handlers.remove(channel) else handlers[channel] = handler
        }
    }
    private var flags = 0

    @Before
    fun setUp() {
        flags = context.applicationInfo.flags
        context.applicationInfo.flags = flags and ApplicationInfo.FLAG_DEBUGGABLE.inv()
        install("1.19.0")
    }

    @After
    fun tearDown() {
        context.applicationInfo.flags = flags
    }

    private fun install(version: String) =
        shadowOf(context.packageManager).installPackage(PackageInfo().apply {
            packageName = context.packageName
            versionName = version
            applicationInfo = context.applicationInfo
        })

    /** The raw reply: null means the method does not exist. */
    private fun call(channel: String, method: String, arguments: Any? = null): ByteBuffer? {
        val message = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, arguments))
        message.flip()
        var replied = false
        var reply: ByteBuffer? = null
        handlers.getValue(channel).onMessage(message) {
            replied = true
            reply = it
        }
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue("$method did not answer", replied)
        return reply
    }

    private fun value(reply: ByteBuffer?): Any? {
        reply!!.flip()
        return StandardMethodCodec.INSTANCE.decodeEnvelope(reply)
    }

    @Test
    fun theBackgroundCheckCannotBeStartedByHand() {
        AutoFree.register(context, messenger)
        assertEquals(false, value(call("easysave/auto_free", "isDevelopment")))
        for (low in listOf(false, true)) {
            assertNull(value(call("easysave/auto_free", "runNow", mapOf("simulateLow" to low))))
            assertFalse(AutoFree.runNow(context, simulateLow = low))
        }
        assertNull(AutoFree.developerResult)
    }

    @Test
    fun fileHistoryCannotBeScanned() {
        DriveUploadChannels.registerReadOnly(context, messenger)
        assertNull(call("easysave/drive", "scanRevisions"))
    }

    @Test
    fun onlyTheDevSuffixMakesADevelopmentPackage() {
        assertFalse(AutoFree.isDevelopment(context))
        install("1.19.0-dev")
        assertTrue(AutoFree.isDevelopment(context))
    }
}
