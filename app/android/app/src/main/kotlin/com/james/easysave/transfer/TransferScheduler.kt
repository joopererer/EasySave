package com.james.easysave.transfer

import android.os.Looper
import com.james.easysave.drive.DriveLog
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/**
 * 可注入的时钟与定时调度器抽象，允许在单元测试中进行虚拟推进而无需固定 sleep。
 */
interface TransferClock {
    fun currentTimeMillis(): Long
    fun schedule(delayMs: Long, action: () -> Unit): CancellableTimer
}

interface CancellableTimer {
    fun cancel()
}

data class TransferNotificationSnapshot(
    val totalCount: Int,
    val doneCount: Int,
    val activeCount: Int,
    val totalBytes: Long,
    val readBytes: Long,
    val isIdle: Boolean,
    val postCount: Int = 0,
    /** Jobs of this round parked in waiting_network (device offline). */
    val waitingNetworkCount: Int = 0,
    /** Jobs of this round that ended in a real failure (HTTP 404, sniff, import…). */
    val failedCount: Int = 0,
    /** Jobs of this round currently RUNNING (bytes are being read). */
    val runningCount: Int = 0,
    /** Jobs of this round currently FINISHING (finalizer writing to disk). */
    val finishingCount: Int = 0,
    val restoringCount: Int = 0,
    val restoreWaitingWifi: Boolean = false,
)

class CoroutineTransferClock(
    private val scope: CoroutineScope,
    private val dispatcher: CoroutineDispatcher = Dispatchers.Default,
) : TransferClock {
    override fun currentTimeMillis(): Long = System.currentTimeMillis()

    override fun schedule(delayMs: Long, action: () -> Unit): CancellableTimer {
        val job = scope.launch(dispatcher) {
            delay(delayMs)
            if (isActive) {
                action()
            }
        }
        return object : CancellableTimer {
            override fun cancel() {
                job.cancel()
            }
        }
    }
}

/**
 * 调度器事件定义。
 */
sealed class SchedulerEvent {
    data class Enqueue(val job: TransferJob) : SchedulerEvent()
    data class EnqueueRestore(val jobs: List<TransferJob>) : SchedulerEvent()
    data class Pause(val jobId: String) : SchedulerEvent()
    data class Resume(val jobId: String) : SchedulerEvent()
    data class Cancel(val jobId: String) : SchedulerEvent()
    class Discard(val id: String, val created: Long, val updated: Long,
                  val callback: (Boolean) -> Unit) : SchedulerEvent()
    data class Retry(val jobId: String) : SchedulerEvent()
    data class MarkFailed(val jobId: String, val reason: String = "reresolve_failed") : SchedulerEvent()
    data class NetworkChanged(val isAvailable: Boolean, val wasOffline: Boolean = true) : SchedulerEvent()
    object NetworkStabilized : SchedulerEvent()
    object RestoreNetworkChanged : SchedulerEvent()
    data class WorkerResultEvent(val jobId: String, val result: WorkerResult) : SchedulerEvent()
    data class WorkerProgressEvent(val jobId: String, val bytesRead: Long, val totalBytes: Long) : SchedulerEvent()
    data class RetryTimerFired(val jobId: String, val attempt: Int) : SchedulerEvent()
    data class NetworkErrorResolved(val jobId: String, val error: String) : SchedulerEvent()
    object RestoreFromStore : SchedulerEvent()
    data class ServiceTimeout(val reason: String = "fgs_timeout") : SchedulerEvent()
    data class GetSnapshot(val callback: (List<TransferJob>) -> Unit) : SchedulerEvent()
    data class ClearJobsByBatch(val batchId: String, val callback: () -> Unit) : SchedulerEvent()
    data class CustomEvent(val id: Int, val onHandled: (Int) -> Unit) : SchedulerEvent()
    data class FinalizeResultEvent(val jobId: String, val outcome: FinalizeOutcome) : SchedulerEvent()
    data class PairFinalizeResultEvent(
        val pairId: String,
        val jobIds: List<String>,
        val outcome: PairFinalizeOutcome,
    ) : SchedulerEvent()
}

/**
 * 传输调度器（单线程 actor）。
 *
 * 架构选型理由（协程 Channel）：
 * 1. 原生 Kotlin actor 范式，无缝利用结构化并发与非阻塞挂起；
 * 2. Channel(Channel.UNLIMITED) 保证全局严格 FIFO 投递顺序与单一协程单线程顺序消费；
 * 3. 避免依赖 Android 系统的 HandlerThread/Looper，使得所有业务逻辑与重试时序可在 JVM 单元测试中秒级快速运行；
 * 4. 易于与协程取消、超时、虚拟时钟协同。
 *
 * 线程要求：
 * - actor 运行在专用单线程（例如 Executors.newSingleThreadExecutor().asCoroutineDispatcher()）；
 * - Worker 运行在 Dispatchers.IO，均不得占用主线程。
 *
 * 并发上限：
 * - 图片类（IMAGE）：3
 * - 大文件类（LARGE_FILE）：1
 *
 * 重试策略（2026-11-24 修订）：
 * - Worker 报网络错误时，先等待 2 秒再查当前默认网络是否有 NET_CAPABILITY_VALIDATED：
 *   * 无可用网络：进入 waiting_network，不计次；
 *   * 网络可用，但距离最近一次网络变化（断开、恢复或默认网络切换）在 15 秒内：不计次，按 5 秒后重新排队处理；
 *   * 网络可用，且距离最近一次网络变化已超过 15 秒：按「其他错误」处理，计次，按 5/15/30/60/120 秒退避，用完转 interrupted；
 * - waiting_network 的任务只在网络从「无可用」变为「可用并稳定 3 秒」时重新排队；初次注册时系统立即回调的 onAvailable 若之前并没有断网，不算恢复；
 * - 其他错误：按 5/15/30/60/120 秒重试 5 次，用完进 interrupted；
 * - 空间不足：storage_full。
 */
class TransferScheduler(
    val store: TransferStore,
    val workerFactory: (TransferJob) -> TransferWorker = { FakeWorker() },
    val scope: CoroutineScope,
    clock: TransferClock? = null,
    actorDispatcher: CoroutineDispatcher? = null,
    val networkChecker: NetworkCapabilityChecker = object : NetworkCapabilityChecker {
        override fun isDefaultNetworkValidated(): Boolean = true
    },
    val eventListener: ((TransferEvent) -> Unit)? = null,
    val onIdleChanged: ((isIdle: Boolean) -> Unit)? = null,
    val transfersDir: java.io.File? = null,
    val publisher: MediaPublisher? = null,
    finalizer: TransferFinalizer? = null,
    private val restoreWifiOnly: () -> Boolean = { false },
    onSourceAdded: (com.james.easysave.drive.ContentLink) -> Unit = {},
) {
    val finalizer: TransferFinalizer = finalizer ?: TransferFinalizer(
        transfersDir = transfersDir ?: java.io.File("."),
        store = store,
        publisher = publisher ?: NoOpMediaPublisher(),
        onSourceAdded = onSourceAdded,
    )
    companion object {
        const val MAX_CONCURRENT_IMAGES = 3
        const val MAX_CONCURRENT_LARGE_FILES = 1
        const val NETWORK_STABILIZATION_MS = 3_000L
        const val NETWORK_ERROR_EVAL_DELAY_MS = 2_000L
        const val NETWORK_CHANGE_GRACE_MS = 15_000L
        const val NETWORK_GRACE_RETRY_DELAY_MS = 5_000L
        val RETRY_DELAYS_MS = longArrayOf(5_000L, 15_000L, 30_000L, 60_000L, 120_000L)
        const val MAX_RETRIES = 5
        const val MAX_RERESOLVE_ATTEMPTS = 2
    }

    // Own only this scheduler's work. The caller may share its scope with other services.
    private val lifetime = SupervisorJob(scope.coroutineContext[Job])
    private val workScope = CoroutineScope(scope.coroutineContext + lifetime)
    val clock: TransferClock = clock ?: CoroutineTransferClock(workScope)

    private val defaultActorExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "Xfer-Actor-Thread").apply { isDaemon = true }
    }
    val actorDispatcher: CoroutineDispatcher = actorDispatcher ?: defaultActorExecutor.asCoroutineDispatcher()

    private val channel = Channel<SchedulerEvent>(Channel.UNLIMITED)

    // 内存中的任务镜像（仅限 Actor 线程读写；外部读取请使用下方的不可变快照）
    val jobs = LinkedHashMap<String, TransferJob>()

    // 本轮活跃统计（仅限 Actor 线程读写）：从转为活跃开始，到全部空闲为止，不跨轮次累计
    private val roundJobIds = LinkedHashSet<String>()
    private var roundActive = false

    @Volatile
    var notificationSnapshot: TransferNotificationSnapshot =
        TransferNotificationSnapshot(0, 0, 0, 0L, 0L, true, 0)
        private set

    @Volatile
    var jobsSnapshot: List<TransferJob> = emptyList()
        private set

    // 运行中的 Worker 协程 Handle
    private val runningWorkers = ConcurrentHashMap<String, Job>()

    // 挂起中的定时器
    private val pendingTimers = ConcurrentHashMap<String, CancellableTimer>()

    // 网络错误延迟判定定时器（等待 2 秒以充分接收断网回调）
    private val networkErrorTimers = ConcurrentHashMap<String, CancellableTimer>()

    // 网络稳定定时器
    private var networkStabilizeTimer: CancellableTimer? = null

    // 最近一次网络变化（断开、恢复、默认网络切换）的时间戳
    private var lastNetworkChangeAtMs: Long? = null

    // 串行性与并发检查（用于测试验证）
    val activeProcessors = AtomicInteger(0)
    var maxObservedConcurrency = 0

    init {
        startActor()
    }

    private fun startActor() {
        workScope.launch(actorDispatcher) {
            for (event in channel) {
                val current = activeProcessors.incrementAndGet()
                if (current > maxObservedConcurrency) {
                    maxObservedConcurrency = current
                }
                try {
                    val wasIdle = notificationSnapshot.isIdle
                    handleEvent(event)
                    publishSnapshots()
                    if (wasIdle != notificationSnapshot.isIdle) {
                        onIdleChanged?.invoke(notificationSnapshot.isIdle)
                    }
                } catch (t: Throwable) {
                    TransferLog.e("Error processing event $event: ${t.message}", t)
                } finally {
                    activeProcessors.decrementAndGet()
                }
            }
        }
    }

    fun send(event: SchedulerEvent) {
        channel.trySend(event)
    }

    suspend fun post(event: SchedulerEvent) {
        channel.send(event)
    }

    private suspend fun handleEvent(event: SchedulerEvent) {
        when (event) {
            is SchedulerEvent.Enqueue -> handleEnqueue(event.job)
            is SchedulerEvent.EnqueueRestore -> {
                store.insertRestoreJobs(event.jobs)
                for (job in event.jobs) {
                    jobs[job.jobId] = job
                    emitStateChange(job.jobId, JobState.QUEUED, JobState.QUEUED, "enqueue", job.retryCount)
                }
                dispatchNext()
            }
            SchedulerEvent.RestoreNetworkChanged -> {
                updateRestoreNetwork()
                dispatchNext()
            }
            is SchedulerEvent.Pause -> handlePause(event.jobId)
            is SchedulerEvent.Resume -> handleResume(event.jobId)
            is SchedulerEvent.Cancel -> handleCancel(event.jobId)
            is SchedulerEvent.Discard -> event.callback(runCatching { discard(event) }.getOrDefault(false))
            is SchedulerEvent.Retry -> handleRetry(event.jobId)
            is SchedulerEvent.MarkFailed -> handleMarkFailed(event.jobId, event.reason)
            is SchedulerEvent.NetworkChanged -> handleNetworkChanged(event.isAvailable, event.wasOffline)
            is SchedulerEvent.NetworkStabilized -> handleNetworkStabilized()
            is SchedulerEvent.WorkerResultEvent -> handleWorkerResult(event.jobId, event.result)
            is SchedulerEvent.WorkerProgressEvent -> handleWorkerProgress(event.jobId, event.bytesRead, event.totalBytes)
            is SchedulerEvent.RetryTimerFired -> handleRetryTimerFired(event.jobId, event.attempt)
            is SchedulerEvent.NetworkErrorResolved -> handleNetworkErrorResolved(event.jobId, event.error)
            is SchedulerEvent.RestoreFromStore -> handleRestoreFromStore()
            is SchedulerEvent.ServiceTimeout -> handleServiceTimeout(event.reason)
            is SchedulerEvent.GetSnapshot -> event.callback(jobs.values.map { it.copy() })
            is SchedulerEvent.ClearJobsByBatch -> handleClearJobsByBatch(event.batchId, event.callback)
            is SchedulerEvent.CustomEvent -> event.onHandled(event.id)
            is SchedulerEvent.FinalizeResultEvent -> handleFinalizeResult(event.jobId, event.outcome)
            is SchedulerEvent.PairFinalizeResultEvent -> handlePairFinalizeResult(event.pairId, event.jobIds, event.outcome)
        }
    }

    private fun handleEnqueue(newJob: TransferJob) {
        val existing = jobs[newJob.jobId]
        if (existing != null) {
            if (!existing.state.isTerminal) {
                TransferLog.w("job=${TransferLog.shortId(newJob.jobId)} duplicate_enqueue state=${existing.state.value} rejected")
                return
            }
            // 已终态的任务，忽略重复入队
            return
        }

        // 入库
        store.insertOrReplace(newJob)
        jobs[newJob.jobId] = newJob
        // A new candidate URL supersedes just the preceding failed attempt
        // for this exact file. Never discard a parked job or its live partner.
        if (newJob.jobId.startsWith("xfer_") && newJob.batchId != null) {
            val index = newJob.jobId.substringAfterLast("_c", "").toIntOrNull() ?: 0
            if (index > 0) {
                val base = newJob.jobId.substringBeforeLast("_c")
                val prior = jobs[if (index == 1) base else "${base}_c${index - 1}"]
                if (prior != null && prior.state == JobState.FAILED && prior.batchId == newJob.batchId &&
                    prior.itemIndex == newJob.itemIndex && prior.postId == newJob.postId &&
                    removeParts(prior.jobId)) {
                    store.deleteJob(prior.jobId)
                    jobs.remove(prior.jobId)
                    TransferParamsRegistry.remove(prior.jobId)
                }
            }
        }

        TransferLog.i("job=${TransferLog.shortId(newJob.jobId)} enqueued category=${newJob.category.value}")
        emitStateChange(newJob.jobId, JobState.QUEUED, JobState.QUEUED, "enqueue", newJob.retryCount)

        dispatchNext()
    }

    private fun handlePause(jobId: String) {
        val job = jobs[jobId] ?: return
        if (job.state == JobState.RUNNING) {
            cancelWorker(jobId)
            pendingTimers.remove(jobId)?.cancel()
            networkErrorTimers.remove(jobId)?.cancel()
            if (JobState.validateAndLog(jobId, JobState.RUNNING, JobState.PAUSED, "user_paused", job.retryCount)) {
                job.state = JobState.PAUSED
                job.updatedAt = clock.currentTimeMillis()
                store.updateJobState(jobId, JobState.PAUSED, job.retryCount, job.updatedAt)
                emitStateChange(jobId, JobState.RUNNING, JobState.PAUSED, "user_paused", job.retryCount)
            }
            dispatchNext()
        }
    }

    private fun handleResume(jobId: String) {
        val job = jobs[jobId] ?: return
        val fromState = job.state
        if (fromState == JobState.PAUSED ||
            fromState == JobState.WAITING_NETWORK ||
            fromState == JobState.INTERRUPTED ||
            fromState == JobState.STORAGE_FULL
        ) {
            if (JobState.validateAndLog(jobId, fromState, JobState.QUEUED, "user_resume", job.retryCount)) {
                job.state = JobState.QUEUED
                job.updatedAt = clock.currentTimeMillis()
                store.updateJobState(jobId, JobState.QUEUED, job.retryCount, job.updatedAt)
                emitStateChange(jobId, fromState, JobState.QUEUED, "user_resume", job.retryCount)
                dispatchNext()
            }
        }
    }

    // Actor-only: never discard a replacement or a job which resumed while
    // the confirmation dialog was open. Failed jobs have no cancel transition.
    private fun discard(request: SchedulerEvent.Discard): Boolean {
        val job = jobs[request.id] ?: return false
        if (!job.jobId.startsWith("xfer_") || job.createdAt != request.created ||
            job.updatedAt != request.updated || job.state in setOf(JobState.FINISHING, JobState.DONE)) return false
        val group = listOf(job) + findPairPartners(job)
        if (group.any { it.state == JobState.FINISHING || it.batchId != job.batchId }) return false
        if (!job.state.isTerminal) handleCancel(job.jobId) else cancelPairPartners(job, "pair_partner_canceled")
        for (member in group) {
            if (member.state == JobState.DONE) continue
            if (member.state != JobState.CANCELED && member.state != JobState.FAILED) return false
            if (!removeParts(member.jobId)) return false
            if (member.state == JobState.FAILED) {
                store.deleteJob(member.jobId)
                jobs.remove(member.jobId)
                TransferParamsRegistry.remove(member.jobId)
            }
        }
        return true
    }

    private fun removeParts(id: String): Boolean {
        val dir = transfersDir ?: return false
        if (id.isBlank() || id.contains('/') || id.contains('\\')) return false
        var ok = true
        for (ext in listOf("part", "meta", "final")) {
            val file = java.io.File(dir, "$id.$ext")
            if (file.exists() && !file.delete()) ok = false
        }
        return ok
    }

    private fun handleCancel(jobId: String) {
        val job = jobs[jobId] ?: return
        val fromState = job.state
        if (fromState.isTerminal) return
        if (fromState == JobState.FINISHING) {
            TransferLog.w("job=${TransferLog.shortId(jobId)} cancel rejected: job is in finishing state")
            return
        }
        if (!fromState.isTerminal) {
            cancelWorker(jobId)
            pendingTimers.remove(jobId)?.cancel()
            networkErrorTimers.remove(jobId)?.cancel()
            if (JobState.validateAndLog(jobId, fromState, JobState.CANCELED, "user_cancel", job.retryCount)) {
                job.state = JobState.CANCELED
                job.updatedAt = clock.currentTimeMillis()
                store.updateJobState(jobId, JobState.CANCELED, job.retryCount, job.updatedAt)
                emitStateChange(jobId, fromState, JobState.CANCELED, "user_cancel", job.retryCount)
                TransferParamsRegistry.remove(jobId)
                if (!job.pairId.isNullOrBlank()) {
                    cancelPairPartners(job, "pair_partner_canceled")
                }
                dispatchNext()
            }
        }
    }

    private fun handleRetry(jobId: String) {
        val job = jobs[jobId] ?: return
        val group = if (isRestore(job) && job.pairId != null) {
            listOf(job) + findPairPartners(job)
        } else listOf(job)
        if (isRestore(job) && group.any { partner ->
                partner.state == JobState.FAILED &&
                    (store.missingAsset(partner.jobId) != null ||
                     transfersDir?.let { TransferMeta.read(java.io.File(it, "${partner.jobId}.meta")) }
                        ?.restoreFailure == "cloud_missing")
            }
        ) return
        group.forEach(::requeueFailedJob)
        dispatchNext()
    }

    private fun requeueFailedJob(job: TransferJob) {
        val jobId = job.jobId
        val fromState = job.state
        if (fromState == JobState.INTERRUPTED || fromState == JobState.STORAGE_FULL || fromState == JobState.FAILED) {
            job.retryCount = 0
            job.reresolveCount = 0
            val targetState = JobState.QUEUED
            if (JobState.validateAndLog(jobId, fromState, targetState, "user_retry", 0)) {
                job.state = targetState
                job.updatedAt = clock.currentTimeMillis()
                store.updateJobState(jobId, targetState, 0, job.updatedAt)
                emitStateChange(jobId, fromState, targetState, "user_retry", 0)
            }
        }
    }

    private fun handleMarkFailed(jobId: String, reason: String) {
        val job = jobs[jobId] ?: return
        val fromState = job.state
        if (fromState == JobState.INTERRUPTED || fromState == JobState.QUEUED || fromState == JobState.RUNNING) {
            if (fromState == JobState.RUNNING) {
                cancelWorker(jobId)
            }
            if (JobState.validateAndLog(jobId, fromState, JobState.FAILED, reason, job.retryCount)) {
                job.state = JobState.FAILED
                job.updatedAt = clock.currentTimeMillis()
                store.updateJobState(jobId, JobState.FAILED, job.retryCount, job.updatedAt)
                emitStateChange(jobId, fromState, JobState.FAILED, reason, job.retryCount)
                if (!job.pairId.isNullOrBlank()) {
                    failPairPartners(job, "pair_partner_failed")
                }
                dispatchNext()
            }
        }
    }

    private fun handleNetworkChanged(isAvailable: Boolean, wasOffline: Boolean) {
        lastNetworkChangeAtMs = clock.currentTimeMillis()
        if (!isAvailable) {
            networkStabilizeTimer?.cancel()
            networkStabilizeTimer = null
            TransferLog.i("network disconnected")
        } else {
            if (!wasOffline) {
                // 初次注册或未断网时的可用事件（如默认网络切换），不算恢复，仅刷新 15s 宽限窗口
                TransferLog.i("network available but not recovered from offline -> ignore")
                return
            }
            networkStabilizeTimer?.cancel()
            TransferLog.i("network connected after offline, waiting 3s stabilization")
            networkStabilizeTimer = clock.schedule(NETWORK_STABILIZATION_MS) {
                send(SchedulerEvent.NetworkStabilized)
            }
        }
    }

    private fun handleNetworkStabilized() {
        lastNetworkChangeAtMs = clock.currentTimeMillis()
        TransferLog.i("network stabilized, requeuing waiting_network jobs")
        networkStabilizeTimer = null
        var requeuedCount = 0
        for ((jobId, job) in jobs) {
            if (job.state == JobState.WAITING_NETWORK && (!isRestore(job) || restoreCanUseNetwork())) {
                if (JobState.validateAndLog(jobId, JobState.WAITING_NETWORK, JobState.QUEUED, "network_restored", job.retryCount)) {
                    job.state = JobState.QUEUED
                    job.updatedAt = clock.currentTimeMillis()
                    store.updateJobState(jobId, JobState.QUEUED, job.retryCount, job.updatedAt)
                    emitStateChange(jobId, JobState.WAITING_NETWORK, JobState.QUEUED, "network_restored", job.retryCount)
                    requeuedCount++
                }
            }
        }
        if (requeuedCount > 0) {
            dispatchNext()
        }
    }

    private fun handleWorkerResult(jobId: String, result: WorkerResult) {
        runningWorkers.remove(jobId)
        val job = jobs[jobId] ?: return
        if (job.state != JobState.RUNNING) {
            return
        }

        when (result) {
            is WorkerResult.Success -> {
                val pId = job.pairId
                if (pId.isNullOrBlank()) {
                    if (JobState.validateAndLog(jobId, JobState.RUNNING, JobState.FINISHING, "transfer_complete", job.retryCount)) {
                        job.state = JobState.FINISHING
                        job.updatedAt = clock.currentTimeMillis()
                        store.updateJobState(jobId, JobState.FINISHING, job.retryCount, job.updatedAt)
                        emitStateChange(jobId, JobState.RUNNING, JobState.FINISHING, "transfer_complete", job.retryCount)

                        launchFinalizer(job)
                    }
                } else {
                    val partners = findPairPartners(job)
                    val failedPartner = partners.firstOrNull { it.state == JobState.FAILED }
                    val canceledPartner = partners.firstOrNull { it.state == JobState.CANCELED }
                    val waitingPartners = partners.filter { it.state == JobState.WAITING_PAIR }

                    when {
                        failedPartner != null -> {
                            if (JobState.validateAndLog(jobId, JobState.RUNNING, JobState.FAILED, "pair_partner_failed", job.retryCount)) {
                                job.state = JobState.FAILED
                                job.updatedAt = clock.currentTimeMillis()
                                store.updateJobState(jobId, JobState.FAILED, job.retryCount, job.updatedAt)
                                emitStateChange(jobId, JobState.RUNNING, JobState.FAILED, "pair_partner_failed", job.retryCount)
                            }
                        }
                        canceledPartner != null -> {
                            if (JobState.validateAndLog(jobId, JobState.RUNNING, JobState.CANCELED, "pair_partner_canceled", job.retryCount)) {
                                job.state = JobState.CANCELED
                                job.updatedAt = clock.currentTimeMillis()
                                store.updateJobState(jobId, JobState.CANCELED, job.retryCount, job.updatedAt)
                                emitStateChange(jobId, JobState.RUNNING, JobState.CANCELED, "pair_partner_canceled", job.retryCount)
                            }
                        }
                        waitingPartners.size == expectedPairSize(job) - 1 -> {
                            val now = clock.currentTimeMillis()
                            for (partner in waitingPartners) {
                                if (JobState.validateAndLog(partner.jobId, JobState.WAITING_PAIR, JobState.FINISHING, "pair_ready", partner.retryCount)) {
                                    partner.state = JobState.FINISHING
                                    partner.updatedAt = now
                                    store.updateJobState(partner.jobId, JobState.FINISHING, partner.retryCount, now)
                                    emitStateChange(partner.jobId, JobState.WAITING_PAIR, JobState.FINISHING, "pair_ready", partner.retryCount)
                                }
                            }
                            if (JobState.validateAndLog(jobId, JobState.RUNNING, JobState.FINISHING, "pair_ready", job.retryCount)) {
                                job.state = JobState.FINISHING
                                job.updatedAt = now
                                store.updateJobState(jobId, JobState.FINISHING, job.retryCount, now)
                                emitStateChange(jobId, JobState.RUNNING, JobState.FINISHING, "pair_ready", job.retryCount)
                            }
                            val pairList = (waitingPartners + job).sortedWith(compareBy({ it.category != JobCategory.IMAGE }, { it.createdAt }, { it.jobId }))
                            launchPairFinalizer(pId, pairList)
                        }
                        else -> {
                            if (JobState.validateAndLog(jobId, JobState.RUNNING, JobState.WAITING_PAIR, "waiting_pair", job.retryCount)) {
                                job.state = JobState.WAITING_PAIR
                                job.updatedAt = clock.currentTimeMillis()
                                store.updateJobState(jobId, JobState.WAITING_PAIR, job.retryCount, job.updatedAt)
                                emitStateChange(jobId, JobState.RUNNING, JobState.WAITING_PAIR, "waiting_pair", job.retryCount)
                            }
                        }
                    }
                }
            }
            is WorkerResult.NetworkError -> {
                // 先等待 2 秒（通过 clock 定时），给底层网络断开事件充分传播时间，再检查网络是否 VALIDATED
                networkErrorTimers.remove(jobId)?.cancel()
                val timer = clock.schedule(NETWORK_ERROR_EVAL_DELAY_MS) {
                    channel.trySend(SchedulerEvent.NetworkErrorResolved(jobId, result.error))
                }
                networkErrorTimers[jobId] = timer
            }
            is WorkerResult.StorageFull -> {
                if (JobState.validateAndLog(jobId, JobState.RUNNING, JobState.STORAGE_FULL, "storage_full", job.retryCount)) {
                    job.state = JobState.STORAGE_FULL
                    job.updatedAt = clock.currentTimeMillis()
                    store.updateJobState(jobId, JobState.STORAGE_FULL, job.retryCount, job.updatedAt)
                    eventListener?.invoke(
                        TransferEvent.StateChanged(
                            jobId = jobId,
                            from = JobState.RUNNING,
                            to = JobState.STORAGE_FULL,
                            reason = "storage_full",
                            retryCount = job.retryCount,
                            requiredBytes = result.requiredBytes,
                            availableBytes = result.availableBytes,
                        )
                    )
                }
            }
            is WorkerResult.PolicyRejected -> {
                if (JobState.validateAndLog(jobId, JobState.RUNNING, JobState.FAILED, result.error, job.retryCount)) {
                    job.state = JobState.FAILED
                    job.updatedAt = clock.currentTimeMillis()
                    store.updateJobState(jobId, JobState.FAILED, job.retryCount, job.updatedAt)
                    emitStateChange(jobId, JobState.RUNNING, JobState.FAILED, result.error, job.retryCount)
                    if (!job.pairId.isNullOrBlank()) {
                        failPairPartners(job, "pair_partner_failed")
                    }
                }
            }
            is WorkerResult.UrlExpired -> {
                if (job.reresolveCount >= MAX_RERESOLVE_ATTEMPTS) {
                    val failReason = if (result.error == "cookie_missing_after_restart") {
                        "cookie_missing_reresolve_limit"
                    } else {
                        "url_expired_reresolve_limit"
                    }
                    if (JobState.validateAndLog(jobId, JobState.RUNNING, JobState.FAILED, failReason, job.retryCount)) {
                        job.state = JobState.FAILED
                        job.updatedAt = clock.currentTimeMillis()
                        store.updateJobState(jobId, JobState.FAILED, job.retryCount, job.updatedAt)
                        emitStateChange(jobId, JobState.RUNNING, JobState.FAILED, failReason, job.retryCount)
                        if (!job.pairId.isNullOrBlank()) {
                            failPairPartners(job, "pair_partner_failed")
                        }
                    }
                } else {
                    job.reresolveCount++
                    if (JobState.validateAndLog(jobId, JobState.RUNNING, JobState.INTERRUPTED, result.error, job.retryCount)) {
                        job.state = JobState.INTERRUPTED
                        job.updatedAt = clock.currentTimeMillis()
                        store.updateJobState(jobId, JobState.INTERRUPTED, job.retryCount, job.updatedAt)
                        emitStateChange(jobId, JobState.RUNNING, JobState.INTERRUPTED, result.error, job.retryCount)
                        eventListener?.invoke(TransferEvent.ReresolveRequired(jobId, result.error))
                    }
                }
            }
            is WorkerResult.OtherError -> {
                handleOtherError(jobId, job, result.error)
            }
        }

        dispatchNext()
    }

    private fun handleNetworkErrorResolved(jobId: String, error: String) {
        networkErrorTimers.remove(jobId)
        val job = jobs[jobId] ?: return
        if (job.state != JobState.RUNNING) return

        val isValidated = networkChecker.isDefaultNetworkValidated()
        if (!isValidated) {
            // 无可用网络：进入 waiting_network，不计次数
            if (JobState.validateAndLog(jobId, JobState.RUNNING, JobState.WAITING_NETWORK, "network_error", job.retryCount)) {
                job.state = JobState.WAITING_NETWORK
                job.updatedAt = clock.currentTimeMillis()
                store.updateJobState(jobId, JobState.WAITING_NETWORK, job.retryCount, job.updatedAt)
                emitStateChange(jobId, JobState.RUNNING, JobState.WAITING_NETWORK, "network_error", job.retryCount)
            }
        } else {
            val now = clock.currentTimeMillis()
            val lastChange = lastNetworkChangeAtMs
            val withinGraceWindow = lastChange != null && (now - lastChange) <= NETWORK_CHANGE_GRACE_MS
            if (withinGraceWindow) {
                // 任何网络变化后 15 秒内出现的网络类错误：不计次，5 秒后重新排队处理
                job.updatedAt = now
                store.updateJobState(jobId, job.state, job.retryCount, job.updatedAt)
                TransferLog.i("job=${TransferLog.shortId(jobId)} network error within 15s of network change -> retry in ${NETWORK_GRACE_RETRY_DELAY_MS / 1000}s without counting (retry=${job.retryCount})")
                val timer = clock.schedule(NETWORK_GRACE_RETRY_DELAY_MS) {
                    send(SchedulerEvent.RetryTimerFired(jobId, job.retryCount))
                }
                pendingTimers[jobId] = timer
            } else {
                // 超过 15 秒，网络可用但出现网络类错误：按「其他错误」处理，计次，退避
                handleOtherError(jobId, job, "network_error_while_validated")
            }
        }
        dispatchNext()
    }

    private fun handleOtherError(jobId: String, job: TransferJob, reason: String) {
        if (isRestore(job) && reason != "network_error") {
            transfersDir?.let { directory ->
                val file = java.io.File(directory, "$jobId.meta")
                TransferMeta.read(file)?.let { meta ->
                    val code = reason.takeIf { it.matches(Regex("[a-z0-9_]{1,48}")) } ?: "restore_failed"
                    runCatching { TransferMeta.write(file, meta.copy(restoreFailure = code)) }
                }
            }
            job.state = JobState.FAILED
            job.updatedAt = clock.currentTimeMillis()
            store.updateJobState(jobId, JobState.FAILED, job.retryCount, job.updatedAt)
            emitStateChange(jobId, JobState.RUNNING, JobState.FAILED, reason, job.retryCount)
            failPairPartners(job, "pair_partner_failed")
            if (reason == "cloud_missing") {
                for (member in listOf(job) + findPairPartners(job)) {
                    if (member.state != JobState.FAILED) continue
                    val dir = transfersDir ?: continue
                    val asset = TransferMeta.read(java.io.File(dir, "${member.jobId}.meta"))
                        ?.driveRestore?.optString("assetId") ?: continue
                    if (store.rememberMissing(member.jobId, asset)) removeParts(member.jobId)
                }
            }
            return
        }
        if (reason != "cloud_missing" && reason != "md5_mismatch" && job.retryCount < MAX_RETRIES) {
            val delayMs = RETRY_DELAYS_MS[job.retryCount]
            val attempt = job.retryCount + 1
            job.retryCount = attempt
            job.updatedAt = clock.currentTimeMillis()
            store.updateJobState(jobId, job.state, job.retryCount, job.updatedAt)

            TransferLog.i("job=${TransferLog.shortId(jobId)} scheduled retry #$attempt in ${delayMs / 1000}s (reason: $reason)")

            val timer = clock.schedule(delayMs) {
                send(SchedulerEvent.RetryTimerFired(jobId, attempt))
            }
            pendingTimers[jobId] = timer
        } else {
            // 第 6 次失败（5 次重试耗尽），进 interrupted
            if (JobState.validateAndLog(jobId, JobState.RUNNING, JobState.INTERRUPTED, "max_retries_exceeded", job.retryCount)) {
                job.state = JobState.INTERRUPTED
                job.updatedAt = clock.currentTimeMillis()
                store.updateJobState(jobId, JobState.INTERRUPTED, job.retryCount, job.updatedAt)
                emitStateChange(jobId, JobState.RUNNING, JobState.INTERRUPTED, "max_retries_exceeded", job.retryCount)
            }
        }
    }

    private fun handleWorkerProgress(jobId: String, bytesRead: Long, totalBytes: Long) {
        val job = jobs[jobId] ?: return
        job.bytesRead = bytesRead
        job.totalBytes = totalBytes
        eventListener?.invoke(TransferEvent.Progress(jobId, bytesRead, totalBytes))
    }

    private fun handleRetryTimerFired(jobId: String, attempt: Int) {
        pendingTimers.remove(jobId)
        val job = jobs[jobId] ?: return
        if (job.state == JobState.RUNNING) {
            launchWorker(job)
        }
    }

    fun handleRestoreFromStore() {
        val recovered = store.recoverRunningJobs()
        val allStored = store.getAllJobs()
        for (stJob in allStored) {
            jobs[stJob.jobId] = stJob
        }
        for (job in recovered) {
            TransferLog.i("job=${TransferLog.shortId(job.jobId)} recovered from running to queued")
            emitStateChange(job.jobId, JobState.RUNNING, JobState.QUEUED, "process_kill_recovery", job.retryCount)
        }
        // 被杀恢复：检查处于 FINISHING 状态的任务并恢复收尾
        val finishingSingles = allStored.filter { it.state == JobState.FINISHING && it.pairId.isNullOrBlank() }
        for (stJob in finishingSingles) {
            TransferLog.i("job=${TransferLog.shortId(stJob.jobId)} recovered in FINISHING state -> resume finalizer (step=${stJob.finalizeStep})")
            launchFinalizer(stJob)
        }
        val finishingPairs = allStored.filter { it.state == JobState.FINISHING && !it.pairId.isNullOrBlank() }.groupBy { it.pairId!! }
        for ((pairId, pairJobs) in finishingPairs) {
            val allInPair = allStored.filter { it.pairId == pairId }
            val anyFailed = allInPair.any { it.state == JobState.FAILED || it.state == JobState.CANCELED }
            if (anyFailed) {
                for (stJob in pairJobs) {
                    if (JobState.validateAndLog(stJob.jobId, JobState.FINISHING, JobState.FAILED, "pair_partner_failed", stJob.retryCount)) {
                        stJob.state = JobState.FAILED
                        stJob.updatedAt = clock.currentTimeMillis()
                        store.updateJobState(stJob.jobId, JobState.FAILED, stJob.retryCount, stJob.updatedAt)
                        emitStateChange(stJob.jobId, JobState.FINISHING, JobState.FAILED, "pair_partner_failed", stJob.retryCount)
                    }
                }
            } else {
                // 若有同伴停留在 WAITING_PAIR，补转至 FINISHING 后一起收尾
                for (wJob in allInPair.filter { it.state == JobState.WAITING_PAIR }) {
                    if (JobState.validateAndLog(wJob.jobId, JobState.WAITING_PAIR, JobState.FINISHING, "pair_ready", wJob.retryCount)) {
                        wJob.state = JobState.FINISHING
                        wJob.updatedAt = clock.currentTimeMillis()
                        store.updateJobState(wJob.jobId, JobState.FINISHING, wJob.retryCount, wJob.updatedAt)
                        emitStateChange(wJob.jobId, JobState.WAITING_PAIR, JobState.FINISHING, "pair_ready", wJob.retryCount)
                    }
                }
                val readyList = allInPair.filter { it.state == JobState.FINISHING }
                    .sortedWith(compareBy({ it.category != JobCategory.IMAGE }, { it.createdAt }, { it.jobId }))
                if (readyList.size >= expectedPairSize(pairJobs.first())) {
                    TransferLog.i("pairId=${readyList.first().postId?.let { DriveLog.shortHash(it) } ?: "-"} recovered in FINISHING state -> resume pair finalizer")
                    launchPairFinalizer(pairId, readyList)
                }
            }
        }
        dispatchNext()
        publishSnapshots()
    }

    private fun launchFinalizer(job: TransferJob) {
        val tDir = transfersDir ?: java.io.File(".")
        val metaFile = java.io.File(tDir, "${job.jobId}.meta")
        val partFile = java.io.File(tDir, "${job.jobId}.part")
        val params = TransferParamsRegistry.get(job.jobId)
        val meta = TransferMeta.read(metaFile) ?: TransferMeta(
            url = params?.url ?: "",
            total = job.totalBytes,
            mime = params?.mime,
            policyKey = params?.policyKey,
            provenance = params?.provenance,
        )

        workScope.launch(Dispatchers.IO) {
            val outcome = finalizer.execute(job, meta, partFile)
            send(SchedulerEvent.FinalizeResultEvent(job.jobId, outcome))
        }
    }

    private fun expectedPairSize(job: TransferJob): Int {
        val dir = transfersDir ?: return 2
        val source = TransferMeta.read(java.io.File(dir, "${job.jobId}.meta"))?.driveRestore
        return source?.optInt("groupSize", 3)?.coerceIn(2, 3) ?: 2
    }

    private fun findPairPartners(job: TransferJob): List<TransferJob> {
        val pId = job.pairId ?: return emptyList()
        // A new download of the same post reuses the provenance pair id.
        // Discarding the old pair must not cancel the fresh batch.
        return jobs.values.filter {
            it.pairId == pId && it.jobId != job.jobId &&
                (!job.jobId.startsWith("xfer_") || it.batchId == job.batchId)
        }
    }

    private fun failPairPartners(sourceJob: TransferJob, reason: String) {
        val now = clock.currentTimeMillis()
        for (partner in findPairPartners(sourceJob)) {
            val from = partner.state
            if (!from.isTerminal && from != JobState.FINISHING) {
                cancelWorker(partner.jobId)
                pendingTimers.remove(partner.jobId)?.cancel()
                networkErrorTimers.remove(partner.jobId)?.cancel()
                if (JobState.validateAndLog(partner.jobId, from, JobState.FAILED, reason, partner.retryCount)) {
                    partner.state = JobState.FAILED
                    partner.updatedAt = now
                    store.updateJobState(partner.jobId, JobState.FAILED, partner.retryCount, now)
                    emitStateChange(partner.jobId, from, JobState.FAILED, reason, partner.retryCount)
                }
            }
        }
    }

    private fun cancelPairPartners(sourceJob: TransferJob, reason: String) {
        val now = clock.currentTimeMillis()
        for (partner in findPairPartners(sourceJob)) {
            val from = partner.state
            if (!from.isTerminal && from != JobState.FINISHING) {
                cancelWorker(partner.jobId)
                pendingTimers.remove(partner.jobId)?.cancel()
                networkErrorTimers.remove(partner.jobId)?.cancel()
                if (JobState.validateAndLog(partner.jobId, from, JobState.CANCELED, reason, partner.retryCount)) {
                    partner.state = JobState.CANCELED
                    partner.updatedAt = now
                    store.updateJobState(partner.jobId, JobState.CANCELED, partner.retryCount, now)
                    emitStateChange(partner.jobId, from, JobState.CANCELED, reason, partner.retryCount)
                    TransferParamsRegistry.remove(partner.jobId)
                }
            }
        }
    }

    private fun launchPairFinalizer(pairId: String, pairJobs: List<TransferJob>) {
        val tDir = transfersDir ?: java.io.File(".")
        val items = pairJobs.map { job ->
            val metaFile = java.io.File(tDir, "${job.jobId}.meta")
            val partFile = java.io.File(tDir, "${job.jobId}.part")
            val params = TransferParamsRegistry.get(job.jobId)
            val meta = TransferMeta.read(metaFile) ?: TransferMeta(
                url = params?.url ?: "",
                total = job.totalBytes,
                mime = params?.mime,
                policyKey = params?.policyKey,
                provenance = params?.provenance,
            )
            PairFinalizeItem(job, meta, partFile)
        }

        workScope.launch(Dispatchers.IO) {
            val outcome = finalizer.executePair(items)
            send(SchedulerEvent.PairFinalizeResultEvent(pairId, pairJobs.map { it.jobId }, outcome))
        }
    }

    private fun handlePairFinalizeResult(pairId: String, jobIds: List<String>, outcome: PairFinalizeOutcome) {
        when (outcome) {
            is PairFinalizeOutcome.Success -> {
                for (jobId in jobIds) {
                    val job = jobs[jobId] ?: continue
                    if (job.state != JobState.FINISHING) continue
                    val res = outcome.outcomes[jobId] ?: continue
                    job.mediaId = res.publishedMedia.mediaId
                    job.title = res.publishedMedia.title
                    job.relativePath = res.publishedMedia.relativePath
                    job.md5 = res.publishedMedia.md5
                    job.fileSize = res.publishedMedia.size
                    job.partSha256 = res.partSha256
                    job.provenanceStatus = res.provenanceStatus
                    job.readbackMatch = res.readbackMatch
                    job.verifyMs = res.verifyMs
                    job.provenanceMs = res.provenanceMs
                    job.importMs = res.importMs
                    job.readbackMs = res.readbackMs
                    job.historyPending = true
                    store.updateJobFinalizeProgress(jobId, relativePath = job.relativePath)

                    if (JobState.validateAndLog(jobId, JobState.FINISHING, JobState.DONE, "finalized", job.retryCount)) {
                        job.state = JobState.DONE
                        job.updatedAt = clock.currentTimeMillis()
                        store.updateJobState(jobId, JobState.DONE, job.retryCount, job.updatedAt)
                        emitStateChange(jobId, JobState.FINISHING, JobState.DONE, "finalized", job.retryCount)
                        eventListener?.invoke(
                            TransferEvent.Completed(
                                jobId = jobId,
                                mediaId = job.mediaId,
                                md5 = job.md5,
                                title = job.title,
                                fileSize = job.fileSize,
                                relativePath = job.relativePath,
                            )
                        )
                    }
                }
            }
            is PairFinalizeOutcome.Failed -> {
                for (jobId in jobIds) {
                    val job = jobs[jobId] ?: continue
                    if (job.state != JobState.FINISHING) continue
                    if (JobState.validateAndLog(jobId, JobState.FINISHING, JobState.FAILED, outcome.reason, job.retryCount)) {
                        job.state = JobState.FAILED
                        job.updatedAt = clock.currentTimeMillis()
                        store.updateJobState(jobId, JobState.FAILED, job.retryCount, job.updatedAt)
                        emitStateChange(jobId, JobState.FINISHING, JobState.FAILED, outcome.reason, job.retryCount)
                    }
                }
            }
        }
        dispatchNext()
    }

    private fun handleFinalizeResult(jobId: String, outcome: FinalizeOutcome) {
        val job = jobs[jobId] ?: return
        if (job.state != JobState.FINISHING) return

        when (outcome) {
            is FinalizeOutcome.Success -> {
                job.mediaId = outcome.publishedMedia.mediaId
                job.title = outcome.publishedMedia.title
                job.relativePath = outcome.publishedMedia.relativePath
                job.md5 = outcome.publishedMedia.md5
                job.fileSize = outcome.publishedMedia.size
                job.partSha256 = outcome.partSha256
                job.provenanceStatus = outcome.provenanceStatus
                job.readbackMatch = outcome.readbackMatch
                job.verifyMs = outcome.verifyMs
                job.provenanceMs = outcome.provenanceMs
                job.importMs = outcome.importMs
                job.readbackMs = outcome.readbackMs
                job.historyPending = true
                store.updateJobFinalizeProgress(jobId, relativePath = job.relativePath)

                if (JobState.validateAndLog(jobId, JobState.FINISHING, JobState.DONE, "finalized", job.retryCount)) {
                    job.state = JobState.DONE
                    job.updatedAt = clock.currentTimeMillis()
                    store.updateJobState(jobId, JobState.DONE, job.retryCount, job.updatedAt)
                    emitStateChange(jobId, JobState.FINISHING, JobState.DONE, "finalized", job.retryCount)

                    eventListener?.invoke(
                        TransferEvent.Completed(
                            jobId = jobId,
                            mediaId = job.mediaId,
                            md5 = job.md5,
                            title = job.title,
                            fileSize = job.fileSize,
                            relativePath = job.relativePath,
                        )
                    )
                }
            }
            is FinalizeOutcome.Failed -> {
                if (JobState.validateAndLog(jobId, JobState.FINISHING, JobState.FAILED, outcome.reason, job.retryCount)) {
                    job.state = JobState.FAILED
                    job.updatedAt = clock.currentTimeMillis()
                    store.updateJobState(jobId, JobState.FAILED, job.retryCount, job.updatedAt)
                    emitStateChange(jobId, JobState.FINISHING, JobState.FAILED, outcome.reason, job.retryCount)
                }
            }
        }
        dispatchNext()
    }

    private fun handleServiceTimeout(reason: String) {
        TransferLog.i("Service timeout: $reason. Stopping all running jobs → interrupted")
        for ((jobId, workerJob) in runningWorkers) {
            workerJob.cancel(CancellationException("fgs_timeout"))
        }
        runningWorkers.clear()

        for ((_, timer) in pendingTimers) {
            timer.cancel()
        }
        pendingTimers.clear()
        for ((_, timer) in networkErrorTimers) {
            timer.cancel()
        }
        networkErrorTimers.clear()

        for ((jobId, job) in jobs) {
            if (job.state == JobState.RUNNING) {
                if (JobState.validateAndLog(jobId, JobState.RUNNING, JobState.INTERRUPTED, reason, job.retryCount)) {
                    job.state = JobState.INTERRUPTED
                    job.updatedAt = clock.currentTimeMillis()
                    store.updateJobState(jobId, JobState.INTERRUPTED, job.retryCount, job.updatedAt)
                    emitStateChange(jobId, JobState.RUNNING, JobState.INTERRUPTED, reason, job.retryCount)
                }
            }
        }
    }

    private fun handleClearJobsByBatch(batchId: String, callback: () -> Unit) {
        val targets = jobs.values.filter { it.batchId == batchId }
        for (job in targets) {
            cancelWorker(job.jobId)
            pendingTimers.remove(job.jobId)?.cancel()
            networkErrorTimers.remove(job.jobId)?.cancel()
            jobs.remove(job.jobId)
            FakeWorkerRegistry.reset(job.jobId)
        }
        store.deleteJobsByBatch(batchId)
        TransferLog.i("cleared ${targets.size} jobs for batch=$batchId")
        dispatchNext()
        callback()
    }

    fun dispatchNext() {
        if (!lifetime.isActive) return
        if (!restoreCanUseNetwork()) updateRestoreNetwork()
        var runningImages = jobs.values.count { it.state == JobState.RUNNING && it.category == JobCategory.IMAGE && runningWorkers.containsKey(it.jobId) }
        var runningLarge = jobs.values.count { it.state == JobState.RUNNING && it.category == JobCategory.LARGE_FILE && runningWorkers.containsKey(it.jobId) }

        // 分发图片类（并发上限 3）
        for ((jobId, job) in jobs) {
            if (!lifetime.isActive || runningImages >= MAX_CONCURRENT_IMAGES) break
            if (job.state == JobState.QUEUED && job.category == JobCategory.IMAGE) {
                if (JobState.validateAndLog(jobId, JobState.QUEUED, JobState.RUNNING, "dispatch", job.retryCount)) {
                    job.state = JobState.RUNNING
                    job.updatedAt = clock.currentTimeMillis()
                    store.updateJobState(jobId, JobState.RUNNING, job.retryCount, job.updatedAt)
                    emitStateChange(jobId, JobState.QUEUED, JobState.RUNNING, "dispatch", job.retryCount)
                    launchWorker(job)
                    runningImages++
                }
            }
        }

        // 分发大文件类（并发上限 1）
        for ((jobId, job) in jobs) {
            if (!lifetime.isActive || runningLarge >= MAX_CONCURRENT_LARGE_FILES) break
            if (job.state == JobState.QUEUED && job.category == JobCategory.LARGE_FILE) {
                if (JobState.validateAndLog(jobId, JobState.QUEUED, JobState.RUNNING, "dispatch", job.retryCount)) {
                    job.state = JobState.RUNNING
                    job.updatedAt = clock.currentTimeMillis()
                    store.updateJobState(jobId, JobState.RUNNING, job.retryCount, job.updatedAt)
                    emitStateChange(jobId, JobState.QUEUED, JobState.RUNNING, "dispatch", job.retryCount)
                    launchWorker(job)
                    runningLarge++
                }
            }
        }

    }

    private fun isRestore(job: TransferJob): Boolean = job.jobId.startsWith("drive-restore-")

    fun isWaitingForRestoreWifi(job: TransferJob): Boolean =
        isRestore(job) && job.state == JobState.WAITING_NETWORK && restoreWifiOnly() &&
            networkChecker.isDefaultNetworkValidated() && !networkChecker.isDefaultNetworkUnmetered()

    private fun restoreCanUseNetwork(): Boolean = networkChecker.isDefaultNetworkValidated() &&
        (!restoreWifiOnly() || networkChecker.isDefaultNetworkUnmetered())

    private fun updateRestoreNetwork() {
        val allowed = restoreCanUseNetwork()
        val now = clock.currentTimeMillis()
        for (job in jobs.values.filter(::isRestore)) {
            val before = job.state
            val next = when {
                allowed && before == JobState.WAITING_NETWORK -> JobState.QUEUED
                !allowed && before in setOf(JobState.QUEUED, JobState.RUNNING) -> JobState.WAITING_NETWORK
                else -> continue
            }
            val reason = when {
                allowed -> "network_restored"
                networkChecker.isDefaultNetworkValidated() -> "waiting_wifi"
                else -> "network_error"
            }
            cancelWorker(job.jobId)
            pendingTimers.remove(job.jobId)?.cancel()
            networkErrorTimers.remove(job.jobId)?.cancel()
            job.state = next
            job.updatedAt = now
            store.updateJobState(job.jobId, next, job.retryCount, now)
            emitStateChange(job.jobId, before, next, reason, job.retryCount)
        }
    }

    private fun launchWorker(job: TransferJob) {
        val worker = workerFactory(job)
        // 保证 Worker 运行在 Dispatchers.IO，不占用主线程与 actor 线程
        val workerJob = workScope.launch(Dispatchers.IO) {
            try {
                val result = worker.execute(job) { bytesRead, totalBytes ->
                    if (isActive) {
                        send(SchedulerEvent.WorkerProgressEvent(job.jobId, bytesRead, totalBytes))
                    }
                }
                if (isActive) {
                    send(SchedulerEvent.WorkerResultEvent(job.jobId, result))
                }
            } catch (ce: CancellationException) {
                TransferLog.i("job=${TransferLog.shortId(job.jobId)} worker cancelled")
            } catch (t: Throwable) {
                if (isActive) {
                    val result = if (HttpWorker.isNetworkException(t)) {
                        WorkerResult.NetworkError()
                    } else {
                        WorkerResult.OtherError("worker_error")
                    }
                    send(SchedulerEvent.WorkerResultEvent(job.jobId, result))
                }
            }
        }
        runningWorkers[job.jobId] = workerJob
    }

    private fun cancelWorker(jobId: String) {
        val worker = runningWorkers.remove(jobId) ?: return
        val original = jobs[jobId]
        worker.invokeOnCompletion {
            send(SchedulerEvent.GetSnapshot {
                if (jobs[jobId] === original && original?.state == JobState.CANCELED) removeParts(jobId)
            })
        }
        worker.cancel(CancellationException("cancelled_by_scheduler"))
    }

    private fun publishSnapshots() {
        val all = jobs.values
        // In-flight only: a job parked for the user (paused / interrupted /
        // storage_full) must not keep the "传输中" notification alive nor block
        // the 60 s idle stop (build 105: the notification stuck at 5/6 while a
        // stale non-terminal job from an earlier round was counted as active).
        val active = all.filter { it.state.isInFlight }
        if (active.isNotEmpty()) {
            if (!roundActive) {
                roundJobIds.clear()
                roundActive = true
            }
            for (j in active) {
                roundJobIds.add(j.jobId)
            }
        } else {
            roundActive = false
        }
        val roundJobs = roundJobIds.mapNotNull { jobs[it] }.filter { it.state != JobState.CANCELED }
        val totalCount = roundJobs.size
        val doneCount = roundJobs.count { it.state == JobState.DONE }
        val postCount = roundJobs.mapNotNull { it.batchId?.takeIf { b -> b.isNotBlank() } }.distinct().size
        val waitingNetworkCount = roundJobs.count { it.state == JobState.WAITING_NETWORK }
        val failedCount = roundJobs.count { it.state == JobState.FAILED }
        val runningCount = active.count { it.state == JobState.RUNNING }
        val finishingCount = active.count { it.state == JobState.FINISHING }
        val totalBytes = roundJobs.sumOf { if (it.totalBytes > 0) it.totalBytes else 0L }
        val readBytes = roundJobs.sumOf {
            if (it.state == JobState.DONE && it.fileSize > 0) it.fileSize else it.bytesRead
        }
        notificationSnapshot = TransferNotificationSnapshot(
            totalCount = totalCount,
            doneCount = doneCount,
            activeCount = active.size,
            totalBytes = totalBytes,
            readBytes = readBytes,
            isIdle = active.isEmpty(),
            postCount = postCount,
            waitingNetworkCount = waitingNetworkCount,
            failedCount = failedCount,
            runningCount = runningCount,
            finishingCount = finishingCount,
            restoringCount = active.count(::isRestore),
            restoreWaitingWifi = active.any { isRestore(it) && it.state == JobState.WAITING_NETWORK } &&
                restoreWifiOnly() && networkChecker.isDefaultNetworkValidated() && !networkChecker.isDefaultNetworkUnmetered(),
        )
        publishJobSnapshot()
    }

    private fun publishJobSnapshot() {
        jobsSnapshot = jobs.values.map { it.copy() }
    }

    private fun emitStateChange(jobId: String, from: JobState, to: JobState, reason: String?, retryCount: Int) {
        if (jobId.startsWith("drive-restore-") && to.isTerminal) {
            val payload = transfersDir?.let { TransferMeta.read(java.io.File(it, "$jobId.meta")) }?.driveRestore
            val asset = payload?.optString("assetId").orEmpty()
            val role = asset.substringAfterLast(':').takeIf { it in setOf("main", "live_video", "xmp") } ?: "unknown"
            val req = DriveLog.shortHash(jobId.substringBeforeLast('-'))
            DriveLog.d("[RESTORE] restore_finish req=$req asset=${DriveLog.shortHash(asset)} role=$role reason=${to.value} count=1")
        }
        // The overlay can read jobsSnapshot synchronously. A terminal event may
        // be the last one, so publish before notifying, without deferring enqueue.
        // Only app downloads own xfer_ checkpoints. Restore metadata remains
        // until history ACK, and self-check transfers have their own lifecycle.
        if (to == JobState.CANCELED || (to == JobState.DONE && jobId.startsWith("xfer_"))) {
            removeParts(jobId)
        }
        if (to.isTerminal) publishJobSnapshot()
        eventListener?.invoke(TransferEvent.StateChanged(jobId, from, to, reason, retryCount))
    }

    fun onTimeout(reason: String = "fgs_timeout") {
        send(SchedulerEvent.ServiceTimeout(reason))
    }

    // Independent of the cancelled work scope. All callers share one deadline.
    private val cleanup by lazy {
        CoroutineScope(Dispatchers.IO).launch {
            try {
                if (withTimeoutOrNull(4_000L) { lifetime.join() } == null) {
                    TransferLog.w("event=shutdown_timeout reason=work_pending")
                }
            } finally {
                releaseResources()
            }
        }
    }

    /** Main-thread callers initiate teardown only. Store owners should shut
     * down on a background thread before releasing their database handle. */
    fun shutdown() {
        channel.cancel()
        lifetime.cancel()
        val completion = cleanup
        if (Thread.currentThread() !== Looper.getMainLooper().thread) {
            val finished = runBlocking { withTimeoutOrNull(5_000L) { completion.join() } }
            if (finished == null) TransferLog.w("event=shutdown_timeout reason=cleanup_pending")
        }
    }

    private fun releaseResources() {
        runningWorkers.clear()
        for ((_, timer) in pendingTimers) {
            timer.cancel()
        }
        pendingTimers.clear()
        for ((_, timer) in networkErrorTimers) {
            timer.cancel()
        }
        networkErrorTimers.clear()
        networkStabilizeTimer?.cancel()
        defaultActorExecutor.shutdown()
    }
}
