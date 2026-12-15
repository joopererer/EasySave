package com.james.easysave.drive

import org.json.JSONArray
import org.json.JSONObject

data class PostTags(val names: List<String> = emptyList(), val version: Long = 0) {
    companion object {
        fun from(array: JSONArray, version: Long) =
            PostTags(List(array.length()) { array.getString(it) }, version)
    }
}

/** Only the history database owns editable names. The upload database holds
 * the last acknowledged snapshot, never a speculative copy from Flutter. */
class DrivePostTags(
    private val catalog: DriveHistoryCatalog,
    private val store: DriveUploadStore,
    val enabled: () -> Boolean,
) {
    fun forWrite(key: String) = catalog.tags(key) ?: store.writtenTags(key)

    fun acknowledged(key: String, body: String) {
        val sent = JSONObject(body)
        val snapshot = PostTags.from(sent.getJSONArray("tags"), sent.getLong("tagsUpdatedAt"))
        store.recordWrittenTags(key, snapshot)
        DriveLog.d("[DRIVE] tags_written post=${DriveLog.shortHash(key)} count=${snapshot.names.size}")
    }

    fun needsUpdate(key: String): Boolean {
        val local = catalog.tags(key) ?: return false
        return local.version != store.writtenTags(key).version
    }

    fun scan(scheduler: DriveUploadScheduler, keys: Set<String>? = null, enqueue: Boolean): Map<String, Int> {
        val local = if (keys == null) catalog.versions() else keys.mapNotNull { key ->
            catalog.tags(key)?.let { key to it.version }
        }.toMap()
        val written = if (keys == null) store.writtenTagVersions() else emptyMap()
        val allowed = enabled()
        var pending = 0
        var waiting = 0
        var active = 0
        var failed = 0
        var queued = 0
        for ((key, version) in local) {
            val previous = if (keys == null) written[key] ?: 0L else store.writtenTags(key).version
            if (version == previous) continue
            val job = scheduler.jobs["post:$key"]
            if (job?.driveFileId.isNullOrBlank() && store.getPostCacheByKey(key) == null) {
                waiting++
                continue
            }
            if (enqueue && allowed && scheduler.enqueuePostJson(key.substringBefore(':'), key.substringAfter(':'), "tags_changed")) {
                queued++
                pending++
                continue
            }
            when (job?.state) {
                DriveJobState.UPLOADING, DriveJobState.VERIFYING -> active++
                DriveJobState.FAILED -> failed++
                else -> pending++
            }
        }
        if (enqueue) DriveLog.d("[DRIVE] tags_reconcile compared=${local.size} queued=$queued")
        // The actor publishes the same network policy it uses to admit workers.
        // Include newly queued posts even before their WAITING_WIFI event.
        val network = scheduler.notificationSummary()
        val waitingWifi = allowed && pending > 0 && network.wifiOnly && !network.unmetered
        return mapOf("waitingWifi" to if (waitingWifi) 1 else 0,
            "pending" to pending, "waiting" to waiting, "active" to active,
            "failed" to failed, "queued" to queued, "disabled" to if (allowed) 0 else 1)
    }
}
