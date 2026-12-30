package com.james.easysave.drive

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import java.util.concurrent.atomic.AtomicInteger

/**
 * Progress event emitted during [DriveCatalogSyncer.sync].
 *
 * Stages:
 * - `"listing"`: listing `kind=post` & `kind=media` (full) or `changes.list` (incremental)
 * - `"fetching_json"`: downloading uncached / modified post JSONs (`completed` of `total`)
 */
data class CatalogSyncProgress(
    val stage: String,
    val completed: Int = 0,
    val total: Int = 0,
)

data class CatalogSyncResult(
    val mode: String,
    val posts: List<DriveCachedPost>,
    val media: List<DriveCachedRemoteMedia>,
    val fetched: Int,
    val cached: Int,
    val elapsedMs: Long,
)

/**
 * v1.15 P2-1: Cloud catalog sync & local SQLite cache (`drive_post_cache` +
 * `drive_remote_media_cache`).
 *
 * - First sync / empty cache / invalid pageToken (`400`/`404`/`410`): lists
 *   `kind=post` and `kind=media` concurrently, downloads only uncached or
 *   changed `(modifiedTime, md5Checksum)` post JSONs with bounded concurrency
 *   (`<= 8`), and sets its [PREF_PAGE_TOKEN].
 * - Subsequent syncs: reuses its own [PREF_PAGE_TOKEN]
 *   with a single `changes.list` pass handling both `post` and `media` updates,
 *   deletions, and trashed items.
 */
class DriveCatalogSyncer(
    private val api: DriveApiClient,
    private val tokenProvider: DriveTokenProvider,
    private val cacheStore: DriveCatalogCacheStore,
    private val prefs: ReconcilePrefs,
    private val nowMs: () -> Long = { System.currentTimeMillis() },
    private val maxConcurrency: Int = MAX_JSON_FETCH_CONCURRENCY,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) {
    private val cacheMutex = Mutex()
    companion object {
        const val MAX_JSON_FETCH_CONCURRENCY = 8
        const val PREF_CATALOG_CACHE_SEEDED = "drive_catalog_cache_seeded"

        /**
         * How far this catalog has read the changes on Drive. The check of the
         * backups has its own marker: a sync does not update the backup states,
         * so it must not mark a change as read for the check (build 222).
         */
        const val PREF_PAGE_TOKEN = "drive_catalog_page_token"

        /** Older versions had one marker for both. The catalog goes on from it once. */
        fun pageToken(prefs: ReconcilePrefs): String? =
            prefs.getString(PREF_PAGE_TOKEN) ?: prefs.getString(DriveChangesReconciler.PREF_START_PAGE_TOKEN)
    }

    private data class PostTarget(
        val driveFileId: String,
        val postKey: String,
        val modifiedTime: String?,
        val md5Checksum: String?,
    )

    suspend fun sync(
        forceFull: Boolean = false,
        onProgress: (CatalogSyncProgress) -> Unit = {},
    ): CatalogSyncResult {
        val startMs = nowMs()
        onProgress(CatalogSyncProgress(stage = "listing"))

        val token = pageToken(prefs)
        val seeded = prefs.getLong(PREF_CATALOG_CACHE_SEEDED, 0L) == 1L
        val existingPosts = cacheStore.getAllPostCaches()
        val existingMedia = cacheStore.getAllRemoteMediaCaches(includeTrashed = true)
        val hasLocalBaseline = seeded && (existingPosts.isNotEmpty() || existingMedia.isNotEmpty())

        if (forceFull || !hasLocalBaseline || token.isNullOrBlank()) {
            return runFull(startMs, onProgress)
        }

        return try {
            runIncremental(token, startMs, onProgress)
        } catch (e: DriveApiException) {
            if (e.statusCode == 410 || e.statusCode == 404 || e.statusCode == 400) {
                DriveLog.w("[DRIVE] catalog_sync token_invalid status=${e.statusCode} fallback=full")
                // Blank, not absent: until the catalog has been read again, the marker
                // of the check must not stand in for it.
                prefs.putString(PREF_PAGE_TOKEN, "")
                runFull(startMs, onProgress)
            } else {
                throw e
            }
        }
    }

    private suspend fun runFull(
        startMs: Long,
        onProgress: (CatalogSyncProgress) -> Unit,
    ): CatalogSyncResult {
        // Before the listing: what changes meanwhile is then read next time.
        val startPageToken = api.getStartPageToken(tokenProvider)
        val (postFiles, mediaFiles) = coroutineScope {
            val postsDeferred = async(ioDispatcher) { api.listPostFiles(tokenProvider) }
            val mediaDeferred = async(ioDispatcher) { api.listMediaFilesBaseline(tokenProvider) }
            postsDeferred.await() to mediaDeferred.await()
        }

        val activePosts = postFiles
            .filter { !it.trashed && it.fileId.isNotBlank() }
            .distinctBy { it.fileId }
        val validPostIds = activePosts.mapTo(HashSet(activePosts.size)) { it.fileId }
        cacheStore.retainPostCacheIds(validPostIds)

        val existingByFileId = cacheStore.getAllPostCaches().associateBy { it.driveFileId }
        val toFetch = mutableListOf<PostTarget>()
        var cacheHits = 0
        for (pf in activePosts) {
            val existing = existingByFileId[pf.fileId]
            if (isCacheFresh(existing, pf.modifiedTime, pf.md5Checksum)) {
                cacheHits++
            } else {
                toFetch.add(
                    PostTarget(
                        driveFileId = pf.fileId,
                        postKey = pf.assetId,
                        modifiedTime = pf.modifiedTime,
                        md5Checksum = pf.md5Checksum,
                    ),
                )
            }
        }

        val now = nowMs()
        val activeMedia = mediaFiles
            .filter { it.kind == DriveUploadJob.KIND_MEDIA && !it.trashed && it.fileId.isNotBlank() }
            .distinctBy { it.fileId }
            .map { it.toCachedMedia(now) }
        cacheStore.replaceAllRemoteMediaCaches(activeMedia)

        fetchAndCachePosts(toFetch, onProgress)

        prefs.putLong(PREF_CATALOG_CACHE_SEEDED, 1L)
        if (!startPageToken.isNullOrBlank()) {
            prefs.putString(PREF_PAGE_TOKEN, startPageToken)
        }

        val finalPosts = cacheStore.getAllPostCaches()
            .filter { it.fetchedAt > 0L && it.jsonContent.isNotEmpty() }
        val finalMedia = cacheStore.getAllRemoteMediaCaches(includeTrashed = false)
        val elapsedMs = (nowMs() - startMs).coerceAtLeast(0L)
        DriveLog.catalogSync(
            mode = "full",
            posts = finalPosts.size,
            fetched = toFetch.size,
            cached = cacheHits,
            media = finalMedia.size,
            ms = elapsedMs,
        )
        return CatalogSyncResult(
            mode = "full",
            posts = finalPosts,
            media = finalMedia,
            fetched = toFetch.size,
            cached = cacheHits,
            elapsedMs = elapsedMs,
        )
    }

    private suspend fun runIncremental(
        pageToken: String,
        startMs: Long,
        onProgress: (CatalogSyncProgress) -> Unit,
    ): CatalogSyncResult {
        val page = api.listChanges(pageToken, tokenProvider)
        val toFetch = LinkedHashMap<String, PostTarget>()
        var appliedChanges = 0

        // Pick up any post JSON entries invalidated earlier by DriveChangesReconciler.
        for (row in cacheStore.getAllPostCaches()) {
            if (row.fetchedAt <= 0L || row.jsonContent.isEmpty()) {
                toFetch[row.driveFileId] = PostTarget(
                    driveFileId = row.driveFileId,
                    postKey = row.postKey,
                    modifiedTime = row.modifiedTime,
                    md5Checksum = row.md5Checksum,
                )
                appliedChanges++
            }
        }

        val now = nowMs()
        for (change in page.changes) {
            val rf = change.file
            val fileId = change.fileId
            val isPost = rf?.kind == DriveUploadJob.KIND_POST ||
                (rf == null && cacheStore.getPostCache(fileId) != null)
            val isMedia = rf?.kind == DriveUploadJob.KIND_MEDIA ||
                (rf == null && cacheStore.getRemoteMediaCache(fileId) != null)

            if (!isPost && !isMedia) continue
            appliedChanges++

            if (change.removed || change.trashed) {
                if (isPost) {
                    cacheStore.deletePostCache(fileId)
                    toFetch.remove(fileId)
                }
                if (isMedia) {
                    if (change.removed) {
                        cacheStore.deleteRemoteMediaCache(fileId)
                    } else {
                        cacheStore.markRemoteMediaTrashed(fileId, trashed = true)
                    }
                }
                continue
            }

            if (rf != null && isMedia) {
                cacheStore.upsertRemoteMediaCache(rf.toCachedMedia(now))
            }
            if (rf != null && isPost) {
                val existing = cacheStore.getPostCache(rf.fileId)
                if (!isCacheFresh(existing, rf.modifiedTime, rf.md5Checksum)) {
                    toFetch[rf.fileId] = PostTarget(
                        driveFileId = rf.fileId,
                        postKey = rf.assetId,
                        modifiedTime = rf.modifiedTime,
                        md5Checksum = rf.md5Checksum,
                    )
                }
            }
        }

        fetchAndCachePosts(toFetch.values.toList(), onProgress)

        val newToken = page.newStartPageToken
        if (!newToken.isNullOrBlank()) {
            prefs.putString(PREF_PAGE_TOKEN, newToken)
        }
        prefs.putLong(PREF_CATALOG_CACHE_SEEDED, 1L)

        val finalPosts = cacheStore.getAllPostCaches()
            .filter { it.fetchedAt > 0L && it.jsonContent.isNotEmpty() }
        val finalMedia = cacheStore.getAllRemoteMediaCaches(includeTrashed = false)
        val fetched = toFetch.size
        val cached = (finalPosts.size - fetched).coerceAtLeast(0)
        val mode = if (fetched > 0 || appliedChanges > 0) "incremental" else "cached"
        val elapsedMs = (nowMs() - startMs).coerceAtLeast(0L)
        DriveLog.catalogSync(
            mode = mode,
            posts = finalPosts.size,
            fetched = fetched,
            cached = cached,
            media = finalMedia.size,
            ms = elapsedMs,
        )
        return CatalogSyncResult(
            mode = mode,
            posts = finalPosts,
            media = finalMedia,
            fetched = fetched,
            cached = cached,
            elapsedMs = elapsedMs,
        )
    }

    private suspend fun fetchAndCachePosts(
        targets: List<PostTarget>,
        onProgress: (CatalogSyncProgress) -> Unit,
    ) {
        if (targets.isEmpty()) return
        val total = targets.size
        onProgress(CatalogSyncProgress(stage = "fetching_json", completed = 0, total = total))
        val limit = maxConcurrency.coerceIn(1, MAX_JSON_FETCH_CONCURRENCY)
        val sem = Semaphore(limit)
        val done = AtomicInteger(0)
        coroutineScope {
            targets.map { target ->
                async(ioDispatcher) {
                    sem.withPermit {
                        val json = api.downloadFileText(target.driveFileId, tokenProvider)
                        val entry = DriveCachedPost(
                            driveFileId = target.driveFileId,
                            postKey = target.postKey,
                            modifiedTime = target.modifiedTime,
                            md5Checksum = target.md5Checksum,
                            jsonContent = json,
                            fetchedAt = nowMs(),
                        )
                        cacheMutex.withLock {
                            cacheStore.upsertPostCache(entry)
                        }
                        val completed = done.incrementAndGet()
                        onProgress(
                            CatalogSyncProgress(
                                stage = "fetching_json",
                                completed = completed,
                                total = total,
                            ),
                        )
                    }
                }
            }.awaitAll()
        }
    }

    private fun isCacheFresh(
        existing: DriveCachedPost?,
        modifiedTime: String?,
        md5Checksum: String?,
    ): Boolean {
        if (existing == null || existing.fetchedAt <= 0L || existing.jsonContent.isEmpty()) {
            return false
        }
        // Require at least one freshness signal (modifiedTime or md5Checksum) to match.
        if (modifiedTime == null && md5Checksum == null) {
            return false
        }
        return existing.modifiedTime == modifiedTime && existing.md5Checksum == md5Checksum
    }

    private fun DriveApiClient.DriveRemoteMedia.toCachedMedia(now: Long): DriveCachedRemoteMedia {
        var platform = props["platform"].orEmpty().trim().lowercase()
        var postId = props["postId"].orEmpty().trim()
        var itemIndex = props["itemIndex"]?.toIntOrNull() ?: 1
        var role = props["role"].orEmpty().trim()
        if (platform.isEmpty() || postId.isEmpty()) {
            val colon = assetId.indexOf(':')
            val hash = assetId.indexOf('#', startIndex = (colon + 1).coerceAtLeast(0))
            if (colon > 0 && hash > colon + 1) {
                if (platform.isEmpty()) platform = assetId.substring(0, colon).trim().lowercase()
                if (postId.isEmpty()) postId = assetId.substring(colon + 1, hash).trim()
                val rest = assetId.substring(hash + 1)
                val roleColon = rest.indexOf(':')
                if (roleColon > 0) {
                    itemIndex = rest.substring(0, roleColon).toIntOrNull() ?: itemIndex
                    if (role.isEmpty()) role = rest.substring(roleColon + 1).trim()
                }
            }
        }
        if (role.isEmpty()) role = "main"
        return DriveCachedRemoteMedia(
            driveFileId = fileId,
            assetId = assetId,
            size = size,
            md5 = md5Checksum,
            modifiedTime = modifiedTime,
            trashed = trashed,
            platform = platform,
            postId = postId,
            itemIndex = itemIndex,
            role = role,
            updatedAt = now,
        )
    }
}
