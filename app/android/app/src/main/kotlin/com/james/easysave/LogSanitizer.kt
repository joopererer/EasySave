package com.james.easysave

/** Diagnostics shared by logcat, the device log and transfer listeners. */
object LogSanitizer {
    private const val REDACTED = "<redacted>"
    private val urlPattern = Regex("""https?://[^\s"'<>]+""", RegexOption.IGNORE_CASE)
    private val legacyUrl = Regex("""(?<![\w./@-])((?:[a-z0-9-]+\.)+[a-z]{2,63})(?::\d+)?[/?#][^\s"'<>]*""", RegexOption.IGNORE_CASE)
    private val identifier = Regex("""\b(post|postId|post_id|postKey|pairId|pair_id|sourceId|topPreview|assetId)=([^\s,;)]+)""", RegexOption.IGNORE_CASE)
    private val author = Regex("""(?im)\b(?:author(?:_?name)?|creator)\s*[:=]\s*(?:"[^"\r\n]*"|'[^'\r\n]*'|[^\r\n]*?)(?=\s+[\w.-]+=|[,;]|\r?$)""")
    private val cookies = Regex("""(?im)\b(Cookie|Set-Cookie)\s*:\s*.*""")
    private val key = Regex("""\b(key|first)=([^\s,;)]+)""")
    private val digest = Regex("[a-f0-9]{8}")

    // Match DevLog.shortHash: exact UTF-8 bytes, without trimming or case folding.
    fun shortHash(value: String): String {
        val bytes = java.security.MessageDigest.getInstance("SHA-256").digest(value.toByteArray(Charsets.UTF_8))
        return bytes.take(4).joinToString("") { "%02x".format(it) }
    }

    private fun redactId(match: MatchResult, preserveDigests: Boolean): String {
        val (field, value) = match.destructured
        return if (value == "-" || value == "null" || (preserveDigests && digest.matches(value))) match.value
            else "$field=${shortHash(value)}"
    }

    private val sensitivePair = Regex(
        """([A-Za-z0-9_.-]*(?:cookie|authorization|auth|token|password|passwd|secret|session|api[_-]?key|sig|signature)[A-Za-z0-9_.-]*)\s*[=:]\s*("[^"]*"|'[^']*'|[^\s,;)]+)""",
        RegexOption.IGNORE_CASE,
    )

    private val bearer = Regex("""\b(Bearer|Basic)\s+[A-Za-z0-9._\-]+""", RegexOption.IGNORE_CASE)

    fun scrub(message: String, preserveDigests: Boolean = false): String {
        var out = urlPattern.replace(message) { match ->
            runCatching { java.net.URI(match.value).host?.lowercase() }.getOrNull() ?: "<url>"
        }
        out = legacyUrl.replace(out) { it.groupValues[1] }
        out = author.replace(out, "author=$REDACTED")
        out = identifier.replace(out) { redactId(it, preserveDigests) }
        if ("[ThumbLoad]" in out || "[ThumbCache]" in out || "[CLIP]" in out ||
            "[V16CLIP]" in out || "[V15SHARECHOOSE]" in out || "[PreviewImage]" in out) {
            out = key.replace(out) { redactId(it, preserveDigests) }
        }
        out = cookies.replace(out) { "${it.groupValues[1]}: $REDACTED" }
        out = bearer.replace(out, REDACTED)
        return sensitivePair.replace(out) { "${it.groupValues[1]}=$REDACTED" }
    }

    /** Never echo clipboard contents, including unsupported URLs and author names. */
    fun summarize(text: String?, context: android.content.Context): String {
        val link = text?.let { urlPattern.find(it)?.value } ?: return "platform=unknown first=-"
        val platform = SupportedLinks.platformForLog(link, context)
        return "platform=$platform first=${shortHash(link)}"
    }
}
