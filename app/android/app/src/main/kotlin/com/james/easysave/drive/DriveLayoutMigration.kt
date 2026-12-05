package com.james.easysave.drive

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

/** Successful moves checkpoint themselves by removing the old parent. */
internal class DriveLayoutMigration(
    private val api: DriveApiClient,
    private val tokens: DriveTokenProvider,
    private val folders: DriveFolderCache,
) {
    private val folderMime = "application/vnd.google-apps.folder"
    private val monthName = Regex("[0-9]{4}-(0[1-9]|1[0-2])")

    suspend fun run(): Boolean {
        val started = System.currentTimeMillis()
        var moved = 0
        var failed = 0
        var foldersRemoved = 0
        try {
            val root = namedFolder("root", "EasySave") ?: return true
            val media = namedFolder(root, "media") ?: return true
            for (platform in DriveUploadScheduler.ALLOWED_PLATFORMS) {
                val destination = namedFolder(media, platform) ?: continue
                folders.putFolderId("$media/$platform", destination, media, platform)
                for (month in children(destination, "mimeType='$folderMime' and trashed=false")) {
                    if (!monthName.matches(month.name)) continue
                    try {
                        // Always read the first remaining batch: changing the parent
                        // mutates the result set and can invalidate paging offsets.
                        val mediaFilter = "trashed=false and " +
                            "appProperties has { key='kind' and value='media' }"
                        while (true) {
                            currentCoroutineContext().ensureActive()
                            val batch = firstNonEmptyPage(month.id, mediaFilter)
                            if (batch.isEmpty()) break
                            for (file in batch) {
                                currentCoroutineContext().ensureActive()
                                api.moveFile(file.id, month.id, destination, tokens)
                                moved++
                            }
                        }
                        // Include trashed children and unrelated files in the emptiness check.
                        if (firstNonEmptyPage(month.id).isEmpty()) {
                            api.deleteFile(month.id, tokens)
                            folders.deleteFolderId("$destination/${month.name}")
                            foldersRemoved++
                        }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        failed++
                    }
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            failed++
        } finally {
            val elapsed = System.currentTimeMillis() - started
            DriveLog.d("[DRIVE] layout_migrate moved=$moved failed=$failed folders_removed=$foldersRemoved ms=$elapsed")
        }
        return failed == 0
    }

    private suspend fun namedFolder(parent: String, name: String): String? =
        firstNonEmptyPage(parent, "name='$name' and mimeType='$folderMime' and trashed=false")
            .firstOrNull()?.id

    private suspend fun firstNonEmptyPage(
        parent: String,
        filter: String? = null,
    ): List<DriveApiClient.FolderChild> {
        var cursor: String? = null
        do {
            val page = api.listFolderChildren(parent, tokens, cursor, filter)
            if (page.children.isNotEmpty()) return page.children
            cursor = page.nextPageToken
        } while (cursor != null)
        return emptyList()
    }

    private suspend fun children(parent: String, filter: String): List<DriveApiClient.FolderChild> {
        val result = mutableListOf<DriveApiClient.FolderChild>()
        var cursor: String? = null
        do {
            val page = api.listFolderChildren(parent, tokens, cursor, filter)
            result.addAll(page.children)
            cursor = page.nextPageToken
        } while (cursor != null)
        return result
    }
}
