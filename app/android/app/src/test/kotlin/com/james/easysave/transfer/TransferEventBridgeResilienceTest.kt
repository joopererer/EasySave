package com.james.easysave.transfer

import android.os.Looper
import com.james.easysave.drive.DriveUploadChannels
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import java.nio.ByteBuffer
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode

/**
 * build 113: the transfer event bridge must survive both service restarts and
 * dead sinks.
 *
 * build 111 field logs recorded 66 native state transitions and 0 deliveries to
 * Dart. Root cause on the native side: the sink registry and the scheduler used
 * to belong to `TransferService`, so an idle `stopSelf()` followed by a restart
 * left the new scheduler with no way to reach an engine that was still
 * connected. The registry is now a process-level singleton; these tests drive a
 * real [EventChannel] handshake through a real [StandardMethodCodec] so the
 * assertion is "a payload encoded by production reached the messenger", not
 * "a helper was called".
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
// The scheduler persists job rows from Dispatchers.IO, exactly like the
// production thread-safe SQLite. Robolectric's LEGACY SQLite shadow pins a
// connection to its creating thread, so use NATIVE mode here (same reason as
// TransferChannelContractTest).
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class TransferEventBridgeResilienceTest {

    /**
     * Records every payload the production [EventChannel.EventSink] encodes and
     * can be told to throw on the next send, which is exactly what a dead
     * Flutter engine does when its messenger is torn down.
     */
    private class RecordingEventMessenger : BinaryMessenger {
        val handlers = mutableMapOf<String, BinaryMessenger.BinaryMessageHandler>()
        val events = CopyOnWriteArrayList<Map<*, *>>()
        val failNextEventSend = AtomicBoolean(false)

        override fun send(channel: String, message: ByteBuffer?) {
            if (channel != TransferChannels.EVENT_CHANNEL_NAME || message == null) return
            if (failNextEventSend.getAndSet(false)) {
                throw RuntimeException("simulated_dead_sink")
            }
            message.flip()
            @Suppress("UNCHECKED_CAST")
            val payload = StandardMethodCodec.INSTANCE.decodeEnvelope(message) as? Map<*, *> ?: return
            events.add(payload)
        }

        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {}

        override fun makeBackgroundTaskQueue(options: BinaryMessenger.TaskQueueOptions): BinaryMessenger.TaskQueue =
            object : BinaryMessenger.TaskQueue {}

        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
            if (handler != null) handlers[channel] = handler else handlers.remove(channel)
        }

        override fun setMessageHandler(
            channel: String,
            handler: BinaryMessenger.BinaryMessageHandler?,
            queue: BinaryMessenger.TaskQueue?,
        ) {
            setMessageHandler(channel, handler)
        }

        /** Drives the real EventChannel handshake: Dart sends MethodCall("listen"). */
        fun listenEventChannel() {
            val message = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall("listen", null))
            message.flip()
            handlers.getValue(TransferChannels.EVENT_CHANNEL_NAME).onMessage(message) { }
        }
    }

    private lateinit var messenger: RecordingEventMessenger

    @Before
    fun setUp() {
        messenger = RecordingEventMessenger()
        // These are process-level singletons: Robolectric keeps them alive across
        // methods of this class, so every test starts from a clean slate.
        clearEventSinks()
        resetSharedSchedulers()
        FakeWorkerRegistry.reset()
        TransferLog.logListener = null
        DriveUploadChannels.autoEnqueueHooksForTesting = null
        TransferService.instance = null
        TransferChannels.register(RuntimeEnvironment.getApplication(), messenger)
        messenger.listenEventChannel()
    }

    @After
    fun tearDown() {
        clearEventSinks()
        TransferLog.logListener = null
        DriveUploadChannels.autoEnqueueHooksForTesting = null
        TransferService.instance = null
        resetSharedSchedulers()
        messenger.handlers.clear()
    }

    @Test
    fun newJobAfterServiceStopSelfAndRestart_stillReachesTheConnectedSink() {
        val context = RuntimeEnvironment.getApplication()
        val jobId = "b113_bridge_job"

        // The engine connected in setUp. Now the idle service stops itself and a
        // later enqueue brings it back up: same process, same connected sink.
        Robolectric.buildService(TransferService::class.java).create().destroy()
        val restarted = Robolectric.buildService(TransferService::class.java).create()
        try {
            TransferService.getOrCreateScheduler(context).send(
                SchedulerEvent.Enqueue(
                    TransferJob(
                        jobId = jobId,
                        direction = Direction.DOWNLOAD,
                        category = JobCategory.IMAGE,
                        fakePlan = "success",
                        totalBytes = 1024 * 1024,
                    )
                )
            )

            waitUntil(8_000L) {
                messenger.events.any { it["jobId"] == jobId && it["type"] == "completed" }
            }

            val mine = messenger.events.filter { it["jobId"] == jobId }
            val transitions = mine.filter { it["type"] == "state_change" }

            assertEquals(
                "queued -> running -> finishing -> done must all cross the bridge after restart",
                listOf("queued", "running", "finishing", "done"),
                transitions.map { it["to"] },
            )
            assertEquals(
                listOf("enqueue", "dispatch", "transfer_complete", "finalized"),
                transitions.map { it["reason"] },
            )
            assertTrue(
                "FakeWorker progress must reach Dart too",
                mine.any { it["type"] == "progress" && (it["bytesRead"] as Number).toLong() == 512L * 1024L },
            )
            val completed = mine.first { it["type"] == "completed" }
            assertEquals("mock_$jobId", completed["mediaId"])
        } finally {
            restarted.destroy()
        }
    }

    @Test
    fun deadSinkIsDroppedAndTheSurvivingSinkKeepsReceivingEvents() {
        val context = RuntimeEnvironment.getApplication()
        val logLines = CopyOnWriteArrayList<String>()
        TransferLog.logListener = { line -> logLines.add(line) }
        // setUp already connected one engine; drop it so `remaining` counts only
        // the two engines registered by this test.
        clearEventSinks()

        // Engine A dies (its messenger throws); engine B stays connected. Both
        // are already subscribed before the first broadcast.
        val dead = RecordingEventMessenger()
        TransferChannels.register(context, dead)
        dead.listenEventChannel()
        val alive = RecordingEventMessenger()
        TransferChannels.register(context, alive)
        alive.listenEventChannel()

        dead.failNextEventSend.set(true)
        TransferChannels.broadcastEvent(TransferEvent.Progress("job-dead", 512L, 1024L))
        waitUntil(3_000L) { alive.events.any { it["jobId"] == "job-dead" } }
        waitUntil(3_000L) { logLines.any { it.contains("event_bridge sink_dropped") } }

        // The dead sink must be gone from the registry: the next broadcast only
        // reaches the surviving engine, and the dead messenger is never asked
        // again (its fail flag was already consumed, so a second call would
        // have recorded a payload).
        TransferChannels.broadcastEvent(TransferEvent.Progress("job-alive", 1024L, 1024L))
        waitUntil(3_000L) { alive.events.any { it["jobId"] == "job-alive" } }

        assertTrue(dead.events.isEmpty())
        assertTrue(alive.events.any { it["jobId"] == "job-dead" })
        assertTrue(
            "sink_dropped must name the event type and the remaining sink count",
            logLines.any { it.contains("event_bridge sink_dropped") && it.contains("remaining=1") },
        )
    }

    private fun waitUntil(timeoutMs: Long, condition: () -> Boolean) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            if (condition()) return
            Thread.sleep(10L)
        }
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue("condition not met within ${timeoutMs}ms", condition())
    }

    private fun clearEventSinks() {
        val field = TransferChannels::class.java.getDeclaredField("eventSinks")
        field.isAccessible = true
        @Suppress("UNCHECKED_CAST")
        val sinks = field.get(TransferChannels) as MutableList<EventChannel.EventSink>
        sinks.clear()
    }

    private fun resetSharedSchedulers() {
        TransferService::class.java.getDeclaredField("sharedScheduler").apply { isAccessible = true }
            .set(TransferService, null)
        DriveUploadChannels::class.java.getDeclaredField("sharedScheduler").apply { isAccessible = true }
            .set(DriveUploadChannels, null)
        DriveUploadChannels::class.java.getDeclaredField("startupReconcileStarted").apply { isAccessible = true }
            .setBoolean(DriveUploadChannels, false)
    }
}
