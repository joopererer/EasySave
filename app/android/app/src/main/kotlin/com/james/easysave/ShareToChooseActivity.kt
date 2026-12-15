package com.james.easysave

import android.app.Activity
import android.content.Intent
import android.graphics.Color
import android.graphics.drawable.ColorDrawable
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.widget.Toast

/**
 * Share-sheet entry ("EasySave：选择下载"). Transparent and no-animation: it
 * forwards the shared text to HostService with mode="select", then stays alive
 * to host the select panel in its own window (no SYSTEM_ALERT_WINDOW needed).
 *
 * The panel is mounted by [HostService] via
 * [Activity.getWindowManager.addView] instead of TYPE_APPLICATION_OVERLAY when
 * this Activity has registered itself through [HostService.setSelectActivity].
 *
 * Lifecycle:
 *  1. onCreate → register with HostService + submit text with mode="select"
 *  2. HostService's Dart engine parses the URL, then calls showSelectPanel →
 *     HostService mounts the panel to this Activity's window
 *  3. User picks items (or cancels) → result flows back through MethodChannel
 *  4. HostService calls [finishFromSelect] → Activity finishes
 */
class ShareToChooseActivity : Activity() {
    companion object {
        private const val TAG = "V15SHARECHOOSE"
    }

    private var handled = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            window.setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))
        }
        HostService.setSelectActivity(this)
    }

    override fun onResume() {
        super.onResume()
        if (handled) return
        handled = true

        val text = intent?.getStringExtra(Intent.EXTRA_TEXT)
            ?: intent?.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
        NativeLog.i(TAG, "share_choose ${LogSanitizer.summarize(text, this)}")

        if (ExternalHandlers.handle(this, text)) {
            // External URLs never enter the parser/select flow.
            HostService.clearSelectActivity(this)
            finish()
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
            return
        }

        if (text.isNullOrBlank() || !SupportedLinks.containsSupportedUrl(text, this)) {
            Toast.makeText(this, "没有可解析的链接", Toast.LENGTH_SHORT).show()
            HostService.clearSelectActivity(this)
            finish()
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
            return
        }

        HostService.submitText(this, text, "select", "share_choose")
        // Do NOT finish here — the Activity stays alive to host the panel.
        // HostService will call finishFromSelect() when the user picks or cancels.
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        // User pressed back before making a selection: notify Dart so the
        // select completer resolves with null (no download).
        HostService.notifySelectResult(null)
        HostService.clearSelectActivity(this)
        @Suppress("DEPRECATION")
        super.onBackPressed()
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
    }

    override fun onDestroy() {
        HostService.clearSelectActivity(this)
        super.onDestroy()
    }

    fun finishFromSelect() {
        HostService.clearSelectActivity(this)
        if (!isFinishing && !isDestroyed) {
            finish()
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }
    }
}
