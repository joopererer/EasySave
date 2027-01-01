package com.james.easysave

import android.animation.ValueAnimator
import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.common.Format
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.TextureView
import android.view.View
import android.view.ViewConfiguration
import android.text.InputType
import android.view.inputmethod.EditorInfo
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.GridLayout
import android.widget.ScrollView
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import android.content.res.ColorStateList
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.os.SystemClock
import android.view.GestureDetector
import android.view.KeyEvent
import android.widget.SeekBar
import com.james.easysave.playback.PlaybackCache
import com.james.easysave.playback.PlaybackFailure
import com.james.easysave.playback.PreviewLoadControl
import com.james.easysave.playback.PreviewStream
import com.james.easysave.playback.previewFailureOf
import com.james.easysave.playback.previewMediaSource
import com.james.easysave.playback.previewNeedsConsent
import okhttp3.OkHttpClient
import java.util.Locale
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors
import kotlin.math.hypot

/**
 * Native "选择下载" panel shown as a TYPE_APPLICATION_OVERLAY window. Plain
 * Android views (no FlutterView): attaching a FlutterView to an overlay window
 * proved unreliable on some devices (transparent SurfaceView, dead touch).
 * Thumbnails load off the main thread using cookie-free policy declarations; the chosen
 * indices are handed back through [onResult].
 *
 * Supports long-press fullscreen preview for images and videos (default muted).
 * When [stickyPreview] is false, previews are peek-and-pop (releasing finger closes).
 * When [stickyPreview] is true, previews are persistent (tap to close).
 */
class SelectPanelView(
    context: Context,
    private val stickyPreview: Boolean = false,
    private val onPolicyRejected: (String, String, String, String) -> Unit = { _, _, _, _ -> },
    private val onOpenPreview: () -> Unit = {},
    private val onRequestPreviewHd: ((Int, (String?) -> Unit) -> Unit)? = null,
    private val onHdDecodeFailed: (Int, String) -> Unit = { _, _ -> },
    private val onCancelPreviewHd: ((Int?) -> Unit)? = null,
    private val onResult: (List<Int>?) -> Unit,
) : FrameLayout(context) {

    companion object {
        const val TAG = "V16SEL"
        private const val COLS = 3
        /** The same limit as historyTagLimit on the Dart side. */
        private const val POST_TAG_LIMIT = 20
        private const val TARGET_PX = 300
    }

    private class ChevronView(context: Context, private val isLeft: Boolean) : View(context) {
        private val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0x66000000
            style = Paint.Style.FILL
        }
        private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            style = Paint.Style.STROKE
            strokeWidth = 2.8f * resources.displayMetrics.density
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
        }
        private val path = Path()

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val w = width.toFloat()
            val h = height.toFloat()
            val cx = w / 2f
            val cy = h / 2f
            val radius = Math.min(w, h) / 2f
            canvas.drawCircle(cx, cy, radius, bgPaint)

            path.reset()
            val arrowHalfW = radius * 0.22f
            val arrowHalfH = radius * 0.40f
            if (isLeft) {
                path.moveTo(cx + arrowHalfW, cy - arrowHalfH)
                path.lineTo(cx - arrowHalfW, cy)
                path.lineTo(cx + arrowHalfW, cy + arrowHalfH)
            } else {
                path.moveTo(cx - arrowHalfW, cy - arrowHalfH)
                path.lineTo(cx + arrowHalfW, cy)
                path.lineTo(cx - arrowHalfW, cy + arrowHalfH)
            }
            canvas.drawPath(path, strokePaint)
        }
    }

    private class PlayPauseView(context: Context) : View(context) {
        var isPlaying: Boolean = false
            set(value) {
                field = value
                invalidate()
            }

        private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            style = Paint.Style.FILL
        }
        private val path = Path()

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val w = width.toFloat()
            val h = height.toFloat()
            val cx = w / 2f
            val cy = h / 2f
            val s = Math.min(w, h)

            if (isPlaying) {
                val barW = s * 0.16f
                val barH = s * 0.52f
                val gap = s * 0.16f
                val top = cy - barH / 2f
                val bottom = cy + barH / 2f
                val corner = barW / 3f

                val left1 = cx - gap / 2f - barW
                val right1 = cx - gap / 2f
                canvas.drawRoundRect(left1, top, right1, bottom, corner, corner, fillPaint)

                val left2 = cx + gap / 2f
                val right2 = cx + gap / 2f + barW
                canvas.drawRoundRect(left2, top, right2, bottom, corner, corner, fillPaint)
            } else {
                path.reset()
                val triW = s * 0.44f
                val triH = s * 0.48f
                val left = cx - triW * 0.42f
                val right = cx + triW * 0.58f
                val top = cy - triH / 2f
                val bottom = cy + triH / 2f
                path.moveTo(left, top)
                path.lineTo(right, cy)
                path.lineTo(left, bottom)
                path.close()
                canvas.drawPath(path, fillPaint)
            }
        }
    }

    /** Same geometry and animation in the translucent Activity and the service overlay. */
    private class PreviewSpinner(context: Context) : View(context) {
        private val disk = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0x99000000.toInt()
        }
        private val arc = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            style = Paint.Style.STROKE
            strokeCap = Paint.Cap.ROUND
            strokeWidth = 3f * resources.displayMetrics.density
        }
        private val startedAt = SystemClock.uptimeMillis()

        override fun onDraw(canvas: Canvas) {
            val cx = width / 2f
            val cy = height / 2f
            val radius = minOf(cx, cy)
            canvas.drawCircle(cx, cy, radius, disk)
            val r = radius * 14f / 24f
            val elapsed = SystemClock.uptimeMillis() - startedAt
            val angle = (elapsed % 1000L) * 0.36f
            canvas.drawArc(cx - r, cy - r, cx + r, cy + r, angle, 240f, false, arc)
            if (isShown) postInvalidateOnAnimation()
        }
    }

    private class HoldProgressView(context: Context) : View(context) {
        var progress = 0f
            set(value) { field = value; invalidate() }
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 4f * resources.displayMetrics.density
            strokeCap = Paint.Cap.ROUND
        }
        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val backgroundPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = 0xB3222222.toInt() }
            canvas.drawRoundRect(0f, 0f, width.toFloat(), height.toFloat(), 12f, 12f, backgroundPaint)
            val numeral = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = Color.WHITE; textAlign = Paint.Align.CENTER
                textSize = height * 0.44f; typeface = Typeface.DEFAULT_BOLD
            }
            canvas.drawText(holdCountdown(progress).toString(), width / 2f,
                height / 2f - (numeral.ascent() + numeral.descent()) / 2f, numeral)
            val inset = paint.strokeWidth / 2f + width * 0.08f
            paint.color = 0x66FFFFFF
            canvas.drawArc(inset, inset, width - inset, height - inset, 0f, 360f, false, paint)
            paint.color = Color.WHITE
            canvas.drawArc(inset, inset, width - inset, height - inset, -90f, 360f * progress, false, paint)
        }
    }

    private class Cell(
        val originalSize: PreviewBounds?,
        val gif: Boolean,
        val hasSeparateThumb: Boolean,
        val thumbRequest: NativeMediaRequest,
        val imageRequest: NativeMediaRequest,
        val videoRequest: NativeMediaRequest,
        val thumbFallbacks: List<NativeMediaRequest>,
        val imageFallbacks: List<NativeMediaRequest>,
        val video: Boolean,
        val live: Boolean,
        val saved: Boolean,
        val openOnHold: Boolean,
        /** MediaStore id of the already-saved copy, when the album has it. */
        val savedMediaId: String?,
    )

    private val main = Handler(Looper.getMainLooper())
    private val pool = Executors.newFixedThreadPool(2)
    private val cells = ArrayList<Cell>()
    private val selected = LinkedHashSet<Int>()
    private val shimmers = ArrayList<View>()
    private val syncers = ArrayList<() -> Unit>()
    private var shimmerAnim: ValueAnimator? = null
    private var finished = false

    // Thumbnails cost mobile data, so they stay off until the user asks.
    private var showThumbs = false
    private lateinit var specInput: EditText
    private lateinit var specHint: TextView
    private lateinit var thumbToggle: TextView

    private lateinit var countLabel: TextView
    private lateinit var allBtn: TextView
    private val pickedTags = linkedSetOf<Long>()
    val selectedTagIds: List<Long> get() = pickedTags.toList()

    fun allowSelectionRetry() {
        finished = false
        downloadBtn.isEnabled = true
    }

    private fun tagCheckmark(): android.graphics.drawable.Drawable {
        val path = Path().apply {
            moveTo(1.5f, 6.5f)
            lineTo(5f, 10f)
            lineTo(11.5f, 3f)
        }
        return android.graphics.drawable.ShapeDrawable(
            android.graphics.drawable.shapes.PathShape(path, 13f, 13f)
        ).apply {
            paint.apply {
                isAntiAlias = true
                color = 0xFF1C1430.toInt()
                style = Paint.Style.STROKE
                strokeWidth = 1.6f
                strokeCap = Paint.Cap.ROUND
                strokeJoin = Paint.Join.ROUND
            }
            setBounds(0, 0, dp(13), dp(13))
        }
    }

    /** Shows [tags] in one row, and all of them in several rows on request. */
    fun setRecentTags(tags: List<*>) {
        val sheet = downloadBtn.parent as LinearLayout
        val density = resources.displayMetrics.density
        val chips = linkedMapOf<Long, TextView>()
        val linkedTags = mutableSetOf<Long>()
        var favoriteTag: Long? = null
        for (raw in tags) {
            val item = raw as? Map<*, *> ?: continue
            val id = (item["id"] as? Number)?.toLong() ?: continue
            val name = item["name"] as? String ?: continue
            // The favourite tag may not exist yet; its id is then not positive.
            val favorite = item["favorite"] == true
            if ((id <= 0 && !favorite) || name.isBlank() || id in chips) continue
            val linked = item["linked"] == true
            if (favorite) favoriteTag = id
            if (linked) linkedTags.add(id)
            chips[id] = TextView(context).apply {
                textSize = 13f
                gravity = Gravity.CENTER
                setPadding(dp(11), 0, dp(11), 0)
                setSingleLine()
                fun refresh() {
                    val checked = linked || id in pickedTags
                    isSelected = checked
                    text = if (favorite) "⭐ $name" else name
                    compoundDrawablePadding = dp(6)
                    setCompoundDrawablesRelative(if (checked) tagCheckmark() else null, null, null, null)
                    contentDescription = if (linked) "$name，已添加" else name
                    setTextColor(if (checked) 0xFF1C1430.toInt() else 0xFFCBC4C0.toInt())
                    background = GradientDrawable().apply {
                        cornerRadius = dp(15).toFloat()
                        val stroke = (1.5f * density + 0.5f).toInt()
                        if (checked) {
                            setColor(0xFFA98BF5.toInt())
                            setStroke(stroke, 0xFFA98BF5.toInt())
                        } else {
                            setColor(Color.TRANSPARENT)
                            setStroke(stroke, 0xFF827973.toInt(), 3 * density, 3 * density)
                        }
                    }
                }
                refresh()
                if (!linked) setOnClickListener {
                    if (finished) return@setOnClickListener
                    if (!pickedTags.remove(id)) {
                        if (linkedTags.size + pickedTags.size >= POST_TAG_LIMIT) {
                            android.widget.Toast.makeText(context,
                                "每个帖子最多 $POST_TAG_LIMIT 个标签", android.widget.Toast.LENGTH_SHORT).show()
                            return@setOnClickListener
                        }
                        pickedTags.add(id)
                    }
                    refresh()
                }
            }
        }
        if (chips.isEmpty()) return
        val row = LinearLayout(context).apply { gravity = Gravity.CENTER_VERTICAL }
        fun fillRow(order: List<Long>) {
            for (id in order) row.addView(chips.getValue(id),
                LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, dp(30)).apply {
                    if (row.childCount > 0) marginStart = dp(8)
                })
        }
        fillRow(chips.keys.toList())
        val strip = TagScrollView(context).apply {
            isHorizontalScrollBarEnabled = false
            contentDescription = "标签"
            addView(row)
        }
        val flow = TagFlowLayout(context, dp(8)).apply { isClickable = true }
        val list = TagListView(context, minOf(dp(160), resources.displayMetrics.heightPixels / 4)).apply {
            visibility = View.GONE
            addView(flow, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
        }
        val toggle = TextView(context).apply {
            textSize = 13f
            gravity = Gravity.CENTER
            setTextColor(0xFFA98BF5.toInt())
            setPaddingRelative(dp(10), 0, 0, 0)
            fun label(expanded: Boolean) {
                text = if (expanded) "收起" else "全部"
                contentDescription = if (expanded) "收起标签" else "展开全部标签"
            }
            label(false)
            setOnClickListener {
                val expand = list.visibility != View.VISIBLE
                row.removeAllViews()
                flow.removeAllViews()
                if (expand) {
                    for (chip in chips.values) flow.addView(chip, LayoutParams(LayoutParams.WRAP_CONTENT, dp(30)))
                    list.scrollTo(0, 0)
                } else {
                    // What was picked further down stays in sight.
                    fillRow(chips.keys.sortedBy {
                        if (it == favoriteTag) 0 else if (it in linkedTags) 1 else if (it in pickedTags) 2 else 3
                    })
                    strip.scrollTo(0, 0)
                }
                if (list.parent == null) sheet.addView(list, sheet.indexOfChild(downloadBtn),
                    LinearLayout.LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { topMargin = dp(8) })
                list.visibility = if (expand) View.VISIBLE else View.GONE
                strip.visibility = if (expand) View.INVISIBLE else View.VISIBLE
                label(expand)
            }
        }
        val tagBar = LinearLayout(context).apply {
            // Consume taps missed by the chips before they reach the dismiss backdrop.
            isClickable = true
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            gravity = Gravity.CENTER_VERTICAL
            addView(TextView(context).apply {
                text = "添加标签"
                textSize = 13f
                setTextColor(0xFFA8A29F.toInt())
                setPaddingRelative(0, 0, dp(8), 0)
            })
            addView(strip, LinearLayout.LayoutParams(0, dp(30), 1f))
            addView(toggle, LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, dp(30)))
        }
        sheet.addView(tagBar, sheet.indexOfChild(downloadBtn),
            LinearLayout.LayoutParams(LayoutParams.MATCH_PARENT, dp(30)).apply { topMargin = dp(8) })
        expandTags = {
            if (list.visibility != View.VISIBLE) toggle.performClick()
            list.maxHeight = resources.displayMetrics.heightPixels / 2
            tagBar.visibility = View.GONE
        }
    }

    private var expandTags: (() -> Unit)? = null

    /**
     * Long press on 全部下载: only the tags, all of them in rows. Everything is
     * downloaded on confirmation; cancelling or a tap outside does nothing.
     */
    fun showTagsOnly() {
        val sheet = downloadBtn.parent as LinearLayout
        expandTags?.invoke()
        val title = postTitleView.parent as View
        for (i in 0 until sheet.childCount) {
            val child = sheet.getChildAt(i)
            if (i > 0 && child !== title && child !is TagListView && child !== downloadBtn) {
                child.visibility = View.GONE
            }
        }
        // A tap between the chips stays in the sheet.
        sheet.isClickable = true
        sheet.addView(TextView(context).apply {
            text = "选择要加上的标签，确认后下载全部内容"
            setTextColor(0x99FFFFFF.toInt())
            textSize = 13f
            setPadding(0, 0, 0, dp(4))
        }, sheet.indexOfChild(title) + 1)
        val buttons = LinearLayout(context).apply { orientation = LinearLayout.HORIZONTAL }
        val place = downloadBtn.layoutParams
        val at = sheet.indexOfChild(downloadBtn)
        sheet.removeView(downloadBtn)
        buttons.addView(TextView(context).apply {
            text = "取消"
            gravity = Gravity.CENTER
            setTextColor(Color.WHITE)
            textSize = 16f
            background = GradientDrawable().apply {
                cornerRadius = dp(25).toFloat()
                setStroke(dp(1), 0x66FFFFFF)
            }
            setOnClickListener { finish(null) }
        }, LinearLayout.LayoutParams(0, LayoutParams.MATCH_PARENT, 1f))
        downloadBtn.text = "开始下载"
        downloadBtn.isEnabled = true
        downloadBtn.setOnClickListener { finish(emptyList()) }
        buttons.addView(downloadBtn, LinearLayout.LayoutParams(0, LayoutParams.MATCH_PARENT, 2f).apply {
            marginStart = dp(10)
        })
        sheet.addView(buttons, at, place)
        sheet.layoutParams = LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT, Gravity.BOTTOM)
        requestFocus()
    }

    private lateinit var downloadBtn: TextView
    private lateinit var grid: GridLayout
    private lateinit var savedBanner: TextView
    private lateinit var postTitleView: TextView
    private lateinit var aiBadge: TextView
    private var aiDialog: AlertDialog? = null

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        postTitleView.maxWidth = (View.MeasureSpec.getSize(widthMeasureSpec) - dp(80)).coerceAtLeast(0)
        super.onMeasure(widthMeasureSpec, heightMeasureSpec)
    }

    fun setPostMetadata(title: String?, label: Map<*, *>?) {
        aiDialog?.dismiss()
        postTitleView.text = title?.takeIf { it.isNotBlank() } ?: "选择要下载的内容"
        val text = (label?.get("text") as? String)?.takeIf { it.isNotBlank() }
        aiBadge.visibility = if (text == null) View.GONE else View.VISIBLE
        aiBadge.setOnClickListener(if (text == null) null else OnClickListener {
            val source = when (label?.get("source")) {
                "platform" -> "平台识别"
                "author" -> "作者声明"
                else -> "来源未知"
            }
            val content = LinearLayout(context).apply {
                orientation = LinearLayout.VERTICAL
                setPadding(dp(24), dp(12), dp(24), dp(12))
                for (line in listOf(text, source, "来自平台标注，仅供参考")) {
                    addView(TextView(context).apply {
                        this.text = line
                        setTextIsSelectable(true)
                        setPadding(0, dp(4), 0, dp(4))
                    })
                }
            }
            aiDialog = AlertDialog.Builder(context).setTitle("AI 标注").setView(content)
                .setPositiveButton("关闭") { dialog, _ -> dialog.dismiss() }.create().also {
                    if (context !is Activity) {
                        val overlayType = if (android.os.Build.VERSION.SDK_INT >= 26) {
                            android.view.WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
                        } else {
                            @Suppress("DEPRECATION")
                            android.view.WindowManager.LayoutParams.TYPE_PHONE
                        }
                        it.window?.setType(overlayType)
                    }
                    it.show()
                }
        })
    }

    // Fullscreen preview components
    private var previewOverlay: FrameLayout? = null
    private var previewImage: ImageView? = null
    private var previewTexture: TextureView? = null
    private var previewProgress: PreviewSpinner? = null
    private var previewTitle: TextView? = null
    private var previewCloseBtn: TextView? = null
    private var mediaPlayer: ExoPlayer? = null
    private val playerSessions = PreviewSessions<ExoPlayer> {
        it.clearVideoSurface()
        it.release()
    }
    private var previewIndex = -1
    private enum class StillState { IDLE, LOADING, READY, FAILED }
    private var stillState = StillState.IDLE
    private var stillAttempt = 0
    private var stillFrame: PreviewBounds? = null
    private lateinit var previewFailure: TextView
    private var previewGeneration = 0
    private var previewFrameTimeout: Runnable? = null
    private var previewOpenedAt = 0L
    private val holdToOpen = HoldToOpen()
    private var holdAnimator: ValueAnimator? = null
    private var holdIndicator: HoldProgressView? = null
    private var holdTrigger: Runnable? = null
    private var holdTick: Runnable? = null
    private var holdPreview = false

    // Navigation and video control components
    private var prevArrowBtn: View? = null
    private var nextArrowBtn: View? = null
    private var videoControlBar: LinearLayout? = null
    private var playPauseBtn: PlayPauseView? = null
    private var videoSeekBar: SeekBar? = null
    private var videoTimeText: TextView? = null
    private var isTrackingTouch = false

    /** Set while the preview asks about mobile data; a click accepts. */
    private var meteredPrompt: (() -> Unit)? = null

    /** The user agreed to mobile data: the peek stays open until it is closed. */
    private var pinnedPreview = false

    /** Where the finger is, in this view. */
    private var touchX = 0f
    private var touchY = 0f
    private var overPrompt = false

    internal var previewHttp: OkHttpClient = PreviewStream.shared
    private var videoPlay: VideoPlay? = null

    private val isStickyPreview: Boolean
        get() = pinnedPreview || try {
            val prefs = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            if (prefs.contains("flutter.bubblePreviewSticky")) {
                prefs.getBoolean("flutter.bubblePreviewSticky", false)
            } else {
                stickyPreview
            }
        } catch (_: Exception) { stickyPreview }

    init {
        setBackgroundColor(0x99000000.toInt())
        isClickable = true
        isFocusable = true
        isFocusableInTouchMode = true
        setOnClickListener { finish(null) }
        addView(
            buildSheet(),
            LayoutParams(LayoutParams.MATCH_PARENT, (resources.displayMetrics.heightPixels * 0.72).toInt(), Gravity.BOTTOM)
        )
        addView(
            buildPreviewOverlay(),
            LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT)
        )
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        requestFocus()
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (event.keyCode == KeyEvent.KEYCODE_BACK) {
            if (event.action == KeyEvent.ACTION_UP) {
                if (previewOverlay?.visibility == View.VISIBLE) {
                    hidePreview()
                    return true
                }
                finish(null)
                return true
            }
            return true
        }
        return super.dispatchKeyEvent(event)
    }

    override fun dispatchTouchEvent(ev: MotionEvent): Boolean {
        touchX = ev.x
        touchY = ev.y
        if ((!isStickyPreview || holdPreview) && previewOverlay?.visibility == View.VISIBLE) {
            val accept = meteredPrompt
            when (ev.actionMasked) {
                // The grid below would take a slide for scrolling and end the peek.
                MotionEvent.ACTION_MOVE -> if (accept != null) {
                    hoverPrompt(promptAt(ev.x, ev.y))
                    return true
                }
                MotionEvent.ACTION_UP -> {
                    if (accept != null && promptAt(ev.x, ev.y)) accept() else hidePreview()
                    return true
                }
                MotionEvent.ACTION_CANCEL -> {
                    hidePreview()
                    return true
                }
            }
        }
        return super.dispatchTouchEvent(ev)
    }

    fun setItems(items: List<Any?>) {
        cells.clear()
        for (raw in items) {
            val m = raw as? Map<*, *> ?: continue
            fun request(key: String) = NativeMediaRequest(
                m[key] as? Map<*, *>, key, onPolicyRejected,
            )
            fun fallbackRequests(key: String, field: String) =
                (m[key] as? List<*>)?.map {
                    NativeMediaRequest(it as? Map<*, *>, field, onPolicyRejected)
                } ?: emptyList()
            cells.add(
                Cell(
                    originalSize = PreviewBounds(
                        (m["imageWidth"] as? Number)?.toInt() ?: 0,
                        (m["imageHeight"] as? Number)?.toInt() ?: 0,
                    ).takeIf { it.width > 0 && it.height > 0 },
                    gif = m["gif"] == true,
                    hasSeparateThumb = m["hasSeparateThumb"] != false,
                    thumbRequest = request("thumbRequest"),
                    imageRequest = request("imageRequest"),
                    videoRequest = request("videoRequest"),
                    thumbFallbacks = fallbackRequests("thumbFallbacks", "thumbRequest"),
                    imageFallbacks = fallbackRequests("imageFallbacks", "imageRequest"),
                    video = m["video"] as? Boolean ?: false,
                    live = m["live"] as? Boolean ?: false,
                    saved = m["saved"] as? Boolean ?: false,
                    openOnHold = m["openOnHold"] as? Boolean ?: false,
                    savedMediaId = (m["savedMediaId"] as? String)?.takeIf { it.isNotBlank() },
                )
            )
        }
        selected.clear()
        selected.addAll(cells.indices)
        main.post { render() }
    }

    private fun dp(v: Int): Int = (v * resources.displayMetrics.density).toInt()

    private fun buildSheet(): View = sheet()

    private fun sheet(): View {
        val sheet = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(14), dp(10), dp(14), 0)
            background = GradientDrawable().apply {
                cornerRadii = floatArrayOf(
                    dp(20).toFloat(), dp(20).toFloat(),
                    dp(20).toFloat(), dp(20).toFloat(), 0f, 0f, 0f, 0f
                )
                setColor(PANEL_BACKGROUND)
            }
        }
        sheet.layoutParams =
            LayoutParams(LayoutParams.MATCH_PARENT, (resources.displayMetrics.heightPixels * 0.72).toInt())

        sheet.addView(
            View(context).apply {
                background = GradientDrawable().apply {
                    cornerRadius = dp(2).toFloat()
                    setColor(0x40FFFFFF)
                }
            },
            LinearLayout.LayoutParams(dp(40), dp(4)).apply {
                gravity = Gravity.CENTER_HORIZONTAL
                bottomMargin = dp(8)
            }
        )

        savedBanner = TextView(context).apply {
            text = "此帖子已下载过，可勾选补下缺失的"
            setTextColor(0xFFFFB26A.toInt())
            textSize = 12f
            setPadding(0, 0, 0, dp(6))
            visibility = View.GONE
        }
        sheet.addView(savedBanner)

        val postHeader = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(4), 0, dp(4))
        }
        postTitleView = TextView(context).apply {
            text = "选择要下载的内容"
            setTextColor(Color.WHITE)
            textSize = 16f
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.END
        }
        postHeader.addView(postTitleView, LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT))
        aiBadge = TextView(context).apply {
            text = "AI"
            textSize = 11f
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(Color.WHITE)
            setPadding(dp(4), 0, dp(4), 0)
            background = GradientDrawable().apply {
                setColor(Color.TRANSPARENT)
                setStroke(dp(2), 0xFFFF6A3D.toInt())
                cornerRadius = dp(8).toFloat()
            }
            contentDescription = "AI 标注"
            visibility = View.GONE
        }
        postHeader.addView(aiBadge, LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply {
            leftMargin = dp(4)
        })
        sheet.addView(postHeader)

        val header = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(4), 0, dp(6))
        }
        header.addView(
            TextView(context).apply {
                text = "选择要下载的内容"
                setTextColor(Color.WHITE)
                textSize = 16f
            }
        )
        countLabel = TextView(context).apply {
            setTextColor(0x99FFFFFF.toInt())
            textSize = 13f
        }
        header.addView(
            countLabel,
            LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT)
                .apply { leftMargin = dp(8) }
        )
        header.addView(View(context), LinearLayout.LayoutParams(0, 1).apply { weight = 1f })
        allBtn = TextView(context).apply {
            setTextColor(0xFFFF6A3D.toInt())
            textSize = 14f
            setPadding(dp(12), dp(6), dp(12), dp(6))
            setOnClickListener { toggleAll() }
        }
        header.addView(allBtn)
        header.addView(
            TextView(context).apply {
                text = "✕"
                setTextColor(0xB3FFFFFF.toInt())
                textSize = 20f
                setPadding(dp(12), dp(4), dp(6), dp(4))
                setOnClickListener { finish(null) }
            }
        )
        sheet.addView(header)

        // Number entry: type the item numbers chosen elsewhere (e.g. 1,3,5-8)
        // instead of loading thumbnails to tap them.
        val specRow = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        specInput = EditText(context).apply {
            hint = "输入编号，如 1,3,5-8"
            setHintTextColor(0x66FFFFFF)
            setTextColor(Color.WHITE)
            textSize = 14f
            setSingleLine(true)
            inputType = InputType.TYPE_CLASS_TEXT
            imeOptions = EditorInfo.IME_ACTION_DONE
            setPadding(dp(12), dp(8), dp(12), dp(8))
            background = GradientDrawable().apply {
                cornerRadius = dp(10).toFloat()
                setColor(0xFF2A2928.toInt())
            }
            setOnEditorActionListener { _, actionId, _ ->
                if (actionId == EditorInfo.IME_ACTION_DONE) {
                    applySpec()
                    true
                } else false
            }
        }
        specRow.addView(
            specInput,
            LinearLayout.LayoutParams(0, LayoutParams.WRAP_CONTENT).apply { weight = 1f }
        )
        specRow.addView(
            TextView(context).apply {
                text = "应用"
                setTextColor(0xFFFF6A3D.toInt())
                textSize = 14f
                setPadding(dp(14), dp(8), dp(6), dp(8))
                setOnClickListener { applySpec() }
            }
        )
        sheet.addView(specRow)

        val subRow = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(4), 0, dp(4))
        }
        specHint = TextView(context).apply {
            setTextColor(0x99FFFFFF.toInt())
            textSize = 12f
        }
        subRow.addView(
            specHint,
            LinearLayout.LayoutParams(0, LayoutParams.WRAP_CONTENT).apply { weight = 1f }
        )
        thumbToggle = TextView(context).apply {
            text = "显示预览图（耗流量）"
            setTextColor(0xFFFF6A3D.toInt())
            textSize = 12f
            setPadding(dp(8), dp(4), 0, dp(4))
            setOnClickListener {
                showThumbs = !showThumbs
                text = if (showThumbs) "隐藏预览图" else "显示预览图（耗流量）"
                render()
            }
        }
        subRow.addView(thumbToggle)
        sheet.addView(subRow)

        grid = GridLayout(context).apply { columnCount = COLS }
        val scroll = ScrollView(context).apply {
            isFillViewport = false
            addView(grid, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
        }
        sheet.addView(
            scroll,
            LinearLayout.LayoutParams(LayoutParams.MATCH_PARENT, 0).apply { weight = 1f }
        )

        downloadBtn = TextView(context).apply {
            gravity = Gravity.CENTER
            setTextColor(Color.WHITE)
            textSize = 16f
            background = GradientDrawable().apply {
                cornerRadius = dp(25).toFloat()
                setColor(0xFFFF5340.toInt())
            }
            setOnClickListener {
                if (selected.isNotEmpty()) finish(selected.toList())
            }
        }
        sheet.addView(
            downloadBtn,
            LinearLayout.LayoutParams(LayoutParams.MATCH_PARENT, dp(50)).apply {
                topMargin = dp(10)
                bottomMargin = dp(14)
            }
        )
        return sheet
    }

    private fun buildPreviewOverlay(): View {
        val overlay = FrameLayout(context).apply {
            setBackgroundColor(0xF4000000.toInt())
            visibility = View.GONE
            isClickable = true
            setOnClickListener {
                if (!isStickyPreview) {
                    hidePreview()
                } else {
                    if (SystemClock.uptimeMillis() - previewOpenedAt > 400L) {
                        hidePreview()
                    }
                }
            }
        }

        val contentContainer = FrameLayout(context)
        contentContainer.addOnLayoutChangeListener { view, _, _, _, _, _, _, _, _ ->
            stillFrame?.let { fitStillFrame(view, it) }
        }
        overlay.addView(
            contentContainer,
            LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT)
        )

        previewImage = ImageView(context).apply {
            scaleType = ImageView.ScaleType.FIT_CENTER
        }
        contentContainer.addView(
            previewImage,
            LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT, Gravity.CENTER)
        )

        previewTexture = TextureView(context).apply {
            visibility = View.GONE
            addOnLayoutChangeListener { view, _, _, _, _, _, _, _, _ ->
                val mp = mediaPlayer ?: return@addOnLayoutChangeListener
                fitVideoToView(mp.videoSize.width, mp.videoSize.height, view.width, view.height)
            }
        }
        contentContainer.addView(
            previewTexture,
            LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT, Gravity.CENTER)
        )

        val gestureDetector = GestureDetector(context, object : GestureDetector.SimpleOnGestureListener() {
            override fun onDown(e: MotionEvent): Boolean = true
            override fun onFling(
                e1: MotionEvent?,
                e2: MotionEvent,
                velocityX: Float,
                velocityY: Float
            ): Boolean {
                if (e1 == null) return false
                val diffX = e2.x - e1.x
                val diffY = e2.y - e1.y
                if (Math.abs(diffX) > Math.abs(diffY) && Math.abs(diffX) > dp(36) && Math.abs(velocityX) > 150) {
                    if (diffX < 0) {
                        if (previewIndex < cells.size - 1) {
                            showPreview(previewIndex + 1)
                            return true
                        }
                    } else {
                        if (previewIndex > 0) {
                            showPreview(previewIndex - 1)
                            return true
                        }
                    }
                }
                return false
            }
            override fun onSingleTapConfirmed(e: MotionEvent): Boolean {
                if (previewIndex in cells.indices && previewUsesVideo(cells[previewIndex].video, cells[previewIndex].live)) {
                    togglePlayPause()
                    return true
                }
                if (isStickyPreview && SystemClock.uptimeMillis() - previewOpenedAt > 400L) {
                    hidePreview()
                    return true
                }
                return false
            }
        })
        contentContainer.setOnTouchListener { _, event ->
            gestureDetector.onTouchEvent(event)
            true
        }

        // Navigation arrows (custom drawn for exact geometric centering)
        prevArrowBtn = ChevronView(context, isLeft = true).apply {
            visibility = View.GONE
            setOnClickListener {
                if (previewIndex > 0) showPreview(previewIndex - 1)
            }
        }
        overlay.addView(
            prevArrowBtn,
            LayoutParams(dp(44), dp(44), Gravity.CENTER_VERTICAL or Gravity.START).apply {
                marginStart = dp(12)
            }
        )

        nextArrowBtn = ChevronView(context, isLeft = false).apply {
            visibility = View.GONE
            setOnClickListener {
                if (previewIndex < cells.size - 1) showPreview(previewIndex + 1)
            }
        }
        overlay.addView(
            nextArrowBtn,
            LayoutParams(dp(44), dp(44), Gravity.CENTER_VERTICAL or Gravity.END).apply {
                marginEnd = dp(12)
            }
        )

        previewProgress = PreviewSpinner(context).apply {
            visibility = View.GONE
        }
        overlay.addView(
            previewProgress,
            LayoutParams(dp(48), dp(48), Gravity.CENTER)
        )
        holdIndicator = HoldProgressView(context).apply {
            visibility = View.GONE
        }
        overlay.addView(holdIndicator, LayoutParams(dp(48), dp(48), Gravity.CENTER).apply {
            topMargin = dp(80)
        })

        val topBar = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(16), dp(28), dp(16), dp(16))
        }
        previewTitle = TextView(context).apply {
            setTextColor(Color.WHITE)
            textSize = 15f
            typeface = Typeface.DEFAULT_BOLD
        }
        topBar.addView(
            previewTitle,
            LinearLayout.LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f)
        )

        val closeBtn = TextView(context).apply {
            text = "✕"
            setTextColor(Color.WHITE)
            textSize = 20f
            setPadding(dp(12), dp(8), dp(12), dp(8))
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(0x55000000)
            }
            setOnClickListener { hidePreview() }
        }
        previewCloseBtn = closeBtn
        topBar.addView(closeBtn)

        overlay.addView(
            topBar,
            LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT, Gravity.TOP)
        )

        // Video control bar
        val bar = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(12), dp(6), dp(12), dp(6))
            visibility = View.GONE
            background = GradientDrawable().apply {
                cornerRadius = dp(24).toFloat()
                setColor(0x99000000.toInt())
            }
        }
        playPauseBtn = PlayPauseView(context).apply {
            setOnClickListener { togglePlayPause() }
        }
        bar.addView(playPauseBtn, LinearLayout.LayoutParams(dp(36), dp(36)))

        videoSeekBar = SeekBar(context).apply {
            max = 1000
            progressTintList = ColorStateList.valueOf(0xFFFF5340.toInt())
            thumbTintList = ColorStateList.valueOf(0xFFFF5340.toInt())
            setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                override fun onProgressChanged(seekBar: SeekBar?, progress: Int, fromUser: Boolean) {
                    if (fromUser) {
                        val mp = mediaPlayer
                        val total = mp?.duration?.toInt() ?: 0
                        if (total > 0) {
                            val targetMs = (progress.toLong() * total / 1000L).toInt()
                            videoTimeText?.text = "${formatTime(targetMs)} / ${formatTime(total)}"
                        }
                    }
                }
                override fun onStartTrackingTouch(seekBar: SeekBar?) {
                    isTrackingTouch = true
                }
                override fun onStopTrackingTouch(seekBar: SeekBar?) {
                    val mp = mediaPlayer
                    val total = mp?.duration?.toInt() ?: 0
                    if (mp != null && total > 0 && seekBar != null) {
                        val targetMs = (seekBar.progress.toLong() * total / 1000L).toInt()
                        try { mp.seekTo(targetMs.toLong()) } catch (_: Exception) {}
                    }
                    isTrackingTouch = false
                }
            })
        }
        bar.addView(videoSeekBar, LinearLayout.LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f))

        videoTimeText = TextView(context).apply {
            setTextColor(Color.WHITE)
            textSize = 11f
            text = "00:00 / 00:00"
            setPadding(dp(6), 0, dp(4), 0)
        }
        bar.addView(videoTimeText, LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT))

        videoControlBar = bar
        overlay.addView(
            bar,
            LayoutParams(LayoutParams.MATCH_PARENT, dp(48), Gravity.BOTTOM).apply {
                setMargins(dp(16), 0, dp(16), dp(32))
            }
        )

        previewFailure = TextView(context).apply {
            visibility = View.GONE
            gravity = Gravity.CENTER
            setTextColor(Color.WHITE)
            textSize = 15f
            minHeight = dp(48)
            setPadding(dp(20), dp(10), dp(20), dp(10))
            background = promptBackground(false)
            setOnClickListener {
                val accept = meteredPrompt
                if (accept != null) {
                    accept()
                } else if (isStickyPreview && stillState == StillState.FAILED) {
                    requestStillHd(previewIndex, previewGeneration)
                }
            }
        }
        overlay.addView(previewFailure, LayoutParams(
            LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT, Gravity.CENTER,
        ))
        previewOverlay = overlay
        return overlay
    }

    private fun render() {
        NativeThumbBitmaps.configure(context)
        grid.removeAllViews()
        syncers.clear()
        shimmers.clear()
        val anySaved = cells.any { it.saved }
        savedBanner.visibility = if (anySaved) View.VISIBLE else View.GONE
        val cell = (resources.displayMetrics.widthPixels - dp(28) - dp(8) * (COLS - 1)) / COLS
        val touchSlop = ViewConfiguration.get(context).scaledTouchSlop
        val longPressTimeout = ViewConfiguration.getLongPressTimeout().toLong()

        for (i in cells.indices) {
            val box = FrameLayout(context)
            box.layoutParams = GridLayout.LayoutParams(
                GridLayout.spec(i / COLS), GridLayout.spec(i % COLS)
            ).apply {
                width = cell
                height = cell
                setMargins(0, 0, dp(8), dp(8))
            }
            box.background = GradientDrawable().apply {
                cornerRadius = dp(10).toFloat()
                setColor(0xFF2A2928.toInt())
            }
            box.clipToOutline = true

            val iv = ImageView(context).apply {
                scaleType = ImageView.ScaleType.CENTER_CROP
            }
            box.addView(iv, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
            val memory = if (showThumbs && cells[i].thumbRequest.canUseMemory())
                NativeThumbBitmaps.get(cells[i].thumbRequest.bitmapKey(cell)) else null
            if (memory != null) {
                iv.setImageBitmap(memory)
                NativeLog.i("ThumbLoad", "event=memory_hit queue=read waitMs=0 ioMs=0 ms=0 key=${cells[i].thumbRequest.cacheLabel}")
            }

            // Shimmer placeholder while the thumbnail is still downloading.
            val shimmer = View(context).apply {
                background = GradientDrawable(
                    GradientDrawable.Orientation.TL_BR,
                    intArrayOf(0xFF3A3937.toInt(), 0xFF4A4846.toInt(), 0xFF3A3937.toInt()),
                ).apply { cornerRadius = dp(10).toFloat() }
                alpha = 0.6f
            }
            box.addView(shimmer, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
            if (memory == null && showThumbs && (listOf(cells[i].thumbRequest) + cells[i].thumbFallbacks).any { !it.requiresAppPreview }) {
                shimmers.add(shimmer)
                startShimmer()
            } else {
                shimmer.visibility = View.GONE
            }
            val needsHint = cells[i].thumbRequest.requiresAppPreview
            val badge = showThumbs && !needsHint
            val number = TextView(context).apply {
                text = "${i + 1}"
                setTextColor(Color.WHITE)
                typeface = Typeface.DEFAULT_BOLD
                if (badge) {
                    textSize = 11f
                    gravity = Gravity.CENTER
                    background = GradientDrawable().apply {
                        cornerRadius = dp(4).toFloat()
                        setColor(0x99000000.toInt())
                    }
                } else {
                    textSize = 26f
                    gravity = Gravity.CENTER
                }
            }
            if (needsHint) {
                val stack = LinearLayout(context).apply {
                    orientation = LinearLayout.VERTICAL
                    gravity = Gravity.CENTER
                    addView(number)
                    addView(TextView(context).apply {
                        text = "请在 App 内预览"
                        setTextColor(Color.WHITE)
                        textSize = 12f
                        gravity = Gravity.CENTER
                        setPadding(dp(3), dp(2), dp(3), 0)
                    })
                }
                box.addView(stack, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
            } else {
                box.addView(number, if (badge) {
                    LayoutParams(dp(26), dp(18), Gravity.BOTTOM or Gravity.END)
                        .apply { setMargins(0, 0, dp(6), dp(6)) }
                } else {
                    LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT)
                })
            }

            if (cells[i].live) {
                box.addView(TextView(context).apply {
                    text = "LIVE"
                    includeFontPadding = false
                    setTextColor(Color.WHITE)
                    textSize = 11f
                    setPadding(dp(6), dp(2), dp(6), dp(2))
                    background = GradientDrawable().apply {
                        cornerRadius = dp(6).toFloat()
                        setColor(0x8A000000.toInt())
                    }
                }, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT,
                    Gravity.BOTTOM or Gravity.START).apply { setMargins(dp(6), 0, 0, dp(6)) })
            } else if (cells[i].video) {
                box.addView(
                    TextView(context).apply {
                        text = "▶"
                        setTextColor(Color.WHITE)
                        textSize = 14f
                    },
                    LayoutParams(dp(26), dp(26), Gravity.BOTTOM or Gravity.START)
                        .apply { setMargins(dp(6), 0, 0, dp(6)) }
                )
            }
            if (cells[i].saved) {
                val tag = TextView(context).apply {
                    text = "已存"
                    setTextColor(Color.WHITE)
                    textSize = 10f
                    gravity = Gravity.CENTER
                    background = GradientDrawable().apply {
                        cornerRadius = dp(4).toFloat()
                        setColor(0xCC2E7D32.toInt())
                    }
                }
                box.addView(
                    tag,
                    LayoutParams(dp(34), dp(18), Gravity.TOP or Gravity.START)
                        .apply { setMargins(dp(6), dp(6), 0, 0) }
                )
            }
            val tick = TextView(context).apply {
                text = "✓"
                setTextColor(Color.WHITE)
                textSize = 13f
                gravity = Gravity.CENTER
                background = GradientDrawable().apply {
                    shape = GradientDrawable.OVAL
                    setColor(0xFFFF5340.toInt())
                    setStroke(dp(2), Color.WHITE)
                }
            }
            box.addView(
                tick,
                LayoutParams(dp(24), dp(24), Gravity.TOP or Gravity.END)
                    .apply { setMargins(0, dp(6), dp(6), 0) }
            )
            val dim = View(context).apply { setBackgroundColor(0x99000000.toInt()) }
            box.addView(dim, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))

            fun sync() {
                val on = selected.contains(i)
                tick.visibility = if (on) View.VISIBLE else View.INVISIBLE
                dim.visibility = if (on) View.GONE else View.VISIBLE
            }
            sync()
            syncers.add(::sync)

            var downX = 0f
            var downY = 0f
            var isLongPress = false
            val longPressRunnable = Runnable {
                isLongPress = true
                box.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                showPreview(i)
            }

            box.setOnTouchListener { _, event ->
                when (event.actionMasked) {
                    MotionEvent.ACTION_DOWN -> {
                        isLongPress = false
                        downX = event.x
                        downY = event.y
                        main.postDelayed(longPressRunnable, longPressTimeout)
                        true
                    }
                    MotionEvent.ACTION_MOVE -> {
                        if (hypot(event.x - downX, event.y - downY) > touchSlop) {
                            main.removeCallbacks(longPressRunnable)
                        }
                        true
                    }
                    MotionEvent.ACTION_UP -> {
                        main.removeCallbacks(longPressRunnable)
                        if (isLongPress) {
                            if (!isStickyPreview) {
                                hidePreview()
                            }
                        } else {
                            if (!selected.remove(i)) selected.add(i)
                            sync()
                            updateFooter()
                        }
                        true
                    }
                    MotionEvent.ACTION_CANCEL -> {
                        main.removeCallbacks(longPressRunnable)
                        if (isLongPress && !isStickyPreview) {
                            hidePreview()
                        }
                        true
                    }
                    else -> false
                }
            }

            grid.addView(box)
            if (memory == null && showThumbs && !cells[i].thumbRequest.requiresAppPreview) {
                // Start only visible cells. ScrollView layout creates all number
                // selectors, but offscreen selectors do not fetch or decode.
                var started = false
                var onScroll: android.view.ViewTreeObserver.OnScrollChangedListener? = null
                fun stopWatching() {
                    onScroll?.let { if (iv.viewTreeObserver.isAlive) iv.viewTreeObserver.removeOnScrollChangedListener(it) }
                }
                fun loadVisible() {
                    if (!started && iv.getGlobalVisibleRect(android.graphics.Rect())) {
                        started = true
                        stopWatching()
                        loadThumb(listOf(cells[i].thumbRequest) + cells[i].thumbFallbacks, iv, shimmer)
                    }
                }
                iv.post { loadVisible() }
                onScroll = android.view.ViewTreeObserver.OnScrollChangedListener { loadVisible() }
                iv.viewTreeObserver.addOnScrollChangedListener(onScroll)
                iv.addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
                    override fun onViewAttachedToWindow(view: View) {}
                    override fun onViewDetachedFromWindow(view: View) { stopWatching() }
                })
            }
        }
        updateFooter()
    }

    private val updateProgressRunnable = object : Runnable {
        override fun run() {
            val mp = mediaPlayer
            if (mp != null && !isTrackingTouch) {
                try {
                    val current = mp.currentPosition.toInt()
                    val total = mp.duration.toInt()
                    if (total > 0) {
                        videoSeekBar?.progress = ((current.toLong() * 1000L) / total).toInt()
                        videoTimeText?.text = "${formatTime(current)} / ${formatTime(total)}"
                    }
                } catch (_: Exception) {}
            }
            if (previewIndex != -1 && previewOverlay?.visibility == View.VISIBLE) {
                main.postDelayed(this, 250L)
            }
        }
    }

    private fun formatTime(ms: Int): String {
        val totalSec = (ms / 1000).coerceAtLeast(0)
        val m = totalSec / 60
        val s = totalSec % 60
        return String.format(Locale.US, "%02d:%02d", m, s)
    }

    private fun togglePlayPause() {
        val mp = mediaPlayer ?: return
        try {
            if (mp.isPlaying) {
                mp.pause()
                playPauseBtn?.isPlaying = false
            } else {
                if (mp.playbackState == Player.STATE_ENDED) mp.seekTo(0L)
                mp.play()
                playPauseBtn?.isPlaying = true
            }
        } catch (_: Exception) {}
    }

    private fun showPreview(index: Int) {
        if (index !in cells.indices) return
        val prevIndex = previewIndex
        if (prevIndex >= 0 && prevIndex != index) {
            onCancelPreviewHd?.invoke(prevIndex)
        }
        cancelHoldPreview()
        previewIndex = index
        val generation = ++previewGeneration
        resetStill()
        previewImage?.setImageBitmap(null)
        previewOpenedAt = SystemClock.uptimeMillis()
        val cell = cells[index]
        val playMotion = previewUsesVideo(cell.video, cell.live)
        val request = if (playMotion) cell.videoRequest else cell.imageRequest
        previewTitle?.text = if (cell.video) {
            "视频预览 (${index + 1}/${cells.size})"
        } else {
            "大图预览 (${index + 1}/${cells.size})"
        }
        previewCloseBtn?.visibility = if (isStickyPreview) View.VISIBLE else View.GONE
        prevArrowBtn?.visibility = if (isStickyPreview && index > 0) View.VISIBLE else View.GONE
        nextArrowBtn?.visibility = if (isStickyPreview && index < cells.size - 1) View.VISIBLE else View.GONE
        previewOverlay?.visibility = View.VISIBLE
        previewProgress?.visibility = View.VISIBLE

        releasePlayer()
        previewTitle?.setOnClickListener(null)

        if (cell.openOnHold) {
                holdPreview = true
                previewTexture?.visibility = View.GONE
                previewImage?.visibility = View.VISIBLE
                previewImage?.setImageBitmap(null)
                previewProgress?.visibility = View.GONE
                videoControlBar?.visibility = View.GONE
                previewCloseBtn?.visibility = View.GONE
                prevArrowBtn?.visibility = View.GONE
                nextArrowBtn?.visibility = View.GONE
                previewTitle?.text = "继续按住在 App 中打开"
                if ((listOf(cell.thumbRequest) + cell.thumbFallbacks).any { !it.requiresAppPreview }) {
                    loadImage(listOf(cell.thumbRequest) + cell.thumbFallbacks, generation)
                }
                val indicator = holdIndicator
                indicator?.visibility = View.VISIBLE
                holdToOpen.start(SystemClock.uptimeMillis())
                val trigger = Runnable {
                    if (holdToOpen.takeTrigger(SystemClock.uptimeMillis()) &&
                        previewCurrent(generation)) {
                        hidePreview()
                        onOpenPreview()
                    }
                }
                holdTrigger = trigger
                main.postDelayed(trigger, 3000L)
                val tick = object : Runnable {
                    override fun run() {
                        if (!previewCurrent(generation) || !holdPreview) return
                        indicator?.progress = holdToOpen.progress(SystemClock.uptimeMillis())
                        main.postDelayed(this, 50L)
                    }
                }
                holdTick = tick
                main.post(tick)
                return
        }
        if (request.requiresAppPreview) {
            if (cell.live) {
                showLiveStill(cell, generation)
                return
            }
            previewTexture?.visibility = View.GONE
            previewImage?.visibility = View.GONE
            previewProgress?.visibility = View.GONE
            videoControlBar?.visibility = View.GONE
            previewTitle?.text = "请在 App 内预览（点击打开 App）"
            previewTitle?.setOnClickListener {
                context.packageManager.getLaunchIntentForPackage(context.packageName)?.let {
                    context.startActivity(it)
                }
            }
            return
        }
        if (playMotion) {
            videoControlBar?.visibility = if (isStickyPreview) View.VISIBLE else View.GONE
            playPauseBtn?.isPlaying = true
            videoSeekBar?.progress = 0
            videoTimeText?.text = "00:00 / 00:00"
            previewImage?.visibility = View.VISIBLE
            previewImage?.setImageBitmap(null)
            previewTexture?.visibility = View.VISIBLE
            previewTexture?.alpha = 0f
            previewImage?.bringToFront()
            val poster = if (cell.live) listOf(cell.imageRequest) + cell.imageFallbacks
                else listOf(cell.thumbRequest) + cell.thumbFallbacks
            if (poster.any { !it.requiresAppPreview }) loadImage(poster, generation, keepProgress = true)
            playVideo(VideoPlay(cell, generation).also { videoPlay = it })
            main.removeCallbacks(updateProgressRunnable)
            main.post(updateProgressRunnable)
        } else {
            videoControlBar?.visibility = View.GONE
            main.removeCallbacks(updateProgressRunnable)
            previewTexture?.visibility = View.GONE
            previewImage?.visibility = View.VISIBLE
            // A file the album already holds is opened from the album: no
            // network request, no thumbnail placeholder and no spinner. Only
            // items that are not saved locally go through the network path.
            val savedId = cell.savedMediaId
            if (cell.saved && !cell.video && savedId != null) {
                loadSavedImage(savedId, generation)
            } else {
                if (onRequestPreviewHd != null && !cell.gif) {
                    stillFrame = cell.originalSize
                    if (cell.hasSeparateThumb && !cell.thumbRequest.requiresAppPreview) {
                        loadStillThumbnail(cell, generation)
                    }
                    requestStillHd(index, generation)
                } else {
                    loadImage(listOf(cell.imageRequest) + cell.imageFallbacks, generation)
                }
            }
        }
    }

    /**
     * Decode the already-saved album copy of an image for the fullscreen
     * preview. Runs off the main thread like [loadImage]; falls back to the
     * network request when MediaStore no longer serves the id.
     */
    private fun loadSavedImage(mediaId: String, generation: Int) {
        val target = previewImage ?: return
        val cell = cells.getOrNull(previewIndex)
        previewProgress?.visibility = View.GONE
        val maxDim = resources.displayMetrics.widthPixels.coerceAtLeast(resources.displayMetrics.heightPixels)
        pool.execute {
            val bitmap = runCatching {
                val id = mediaId.toLongOrNull() ?: return@runCatching null
                val uri = android.content.ContentUris.withAppendedId(
                    android.provider.MediaStore.Images.Media.EXTERNAL_CONTENT_URI, id
                )
                NativeLocalBitmap.decode(context, uri, maxDim)
            }.getOrNull()
            main.post {
                if (!previewCurrent(generation)) return@post
                if (bitmap != null) {
                    val parent = target.parent as? View
                    val fit = stillLetterbox(bitmap.width, bitmap.height,
                        parent?.width ?: target.width, parent?.height ?: target.height)
                    target.scaleType = ImageView.ScaleType.FIT_CENTER
                    if (fit != null) target.layoutParams = LayoutParams(fit.width, fit.height, Gravity.CENTER)
                    target.setImageBitmap(bitmap)
                } else if (cell != null) {
                    NativeLog.w(TAG, "local preview unavailable, using network")
                    previewProgress?.visibility = View.VISIBLE
                    loadImage(listOf(cell.imageRequest) + cell.imageFallbacks, generation)
                }
            }
        }
    }

    private fun resetStill() {
        stillAttempt++
        stillState = StillState.IDLE
        stillFrame = null
        meteredPrompt = null
        previewFailure.visibility = View.GONE
        previewFailure.translationY = 0f
        hoverPrompt(false)
    }

    private fun loadStillThumbnail(cell: Cell, generation: Int) {
        val thumb = cell.thumbRequest
        val pixels = (resources.displayMetrics.widthPixels - dp(28) - dp(8) * (COLS - 1)) / COLS
        val memory = if (thumb.canUseMemory()) NativeThumbBitmaps.get(thumb.bitmapKey(pixels)) else null
        if (memory != null) {
            acceptStillThumbnail(memory, generation)
            return
        }
        // Never walk the HD fallback ladder while the Flutter request is running.
        pool.execute {
            val bitmap = decodeFirstImage(listOf(thumb), pixels).first ?: return@execute
            main.post { acceptStillThumbnail(bitmap, generation) }
        }
    }

    private fun acceptStillThumbnail(bitmap: Bitmap, generation: Int) {
        if (!previewCurrent(generation) || stillState == StillState.READY) return
        if (!previewAspectMatches(bitmap.width, bitmap.height, stillFrame)) {
            // With unknown source dimensions the first thumbnail fixes the frame until HD.
            if (cells[previewIndex].originalSize == null) return
            stillFrame = null
        }
        displayStill(bitmap)
    }

    private fun displayStill(bitmap: Bitmap) {
        val target = previewImage ?: return
        val frame = stillFrame ?: PreviewBounds(bitmap.width, bitmap.height).also { stillFrame = it }
        target.scaleType = ImageView.ScaleType.FIT_CENTER
        target.setImageBitmap(bitmap)
        fitStillFrame(target.parent as? View ?: return, frame)
    }

    private fun fitStillFrame(parent: View, frame: PreviewBounds) {
        val target = previewImage ?: return
        val bounds = stillLetterbox(frame.width, frame.height, parent.width, parent.height) ?: return
        val lp = target.layoutParams
        if (lp.width != bounds.width || lp.height != bounds.height) {
            target.layoutParams = LayoutParams(bounds.width, bounds.height, Gravity.CENTER)
        }
    }

    private fun requestStillHd(index: Int, generation: Int) {
        if (!previewCurrent(generation) || stillState == StillState.LOADING) return
        val request = onRequestPreviewHd ?: return
        val attempt = ++stillAttempt
        stillState = StillState.LOADING
        previewFailure.visibility = View.GONE
        previewProgress?.visibility = View.VISIBLE
        request(index) { path ->
            if (!stillPending(generation, attempt)) return@request
            if (path.isNullOrBlank()) {
                failStill()
                return@request
            }
            val maxDim = maxOf(resources.displayMetrics.widthPixels, resources.displayMetrics.heightPixels)
            pool.execute {
                val bitmap = runCatching {
                    NativeLocalBitmap.decode(context, Uri.fromFile(java.io.File(path)), maxDim)
                }.getOrNull()
                main.post {
                    if (!stillPending(generation, attempt)) return@post
                    if (bitmap == null) {
                        onHdDecodeFailed(index, path)
                        failStill()
                    } else {
                        if (!previewAspectMatches(bitmap.width, bitmap.height, stillFrame)) {
                            stillFrame = null
                        }
                        stillState = StillState.READY
                        displayStill(bitmap)
                        previewProgress?.visibility = View.GONE
                    }
                }
            }
        }
    }

    private fun stillPending(generation: Int, attempt: Int) =
        previewCurrent(generation) && stillAttempt == attempt && stillState == StillState.LOADING

    private fun failStill() {
        stillState = StillState.FAILED
        previewProgress?.visibility = View.GONE
        previewFailure.apply {
            val sticky = isStickyPreview
            text = if (sticky) "加载失败，点击重试" else "加载失败"
            isClickable = sticky
            isFocusable = sticky
            visibility = View.VISIBLE
        }
    }

    private fun previewCurrent(generation: Int) =
        previewGeneration == generation && previewOverlay?.visibility == View.VISIBLE

    private fun showLiveStill(cell: Cell, generation: Int, failed: Boolean = false) {
        if (!previewCurrent(generation)) return
        releasePlayer()
        previewImage?.setImageBitmap(null)
        previewTexture?.setTransform(Matrix())
        previewImage?.scaleType = ImageView.ScaleType.FIT_CENTER
        if (failed) previewTitle?.text = "视频加载失败，显示静态图"
        videoControlBar?.visibility = View.GONE
        previewTexture?.visibility = View.GONE
        previewImage?.visibility = View.VISIBLE
        val stills = if (cell.video && !cell.live) listOf(cell.thumbRequest) + cell.thumbFallbacks
            else listOf(cell.imageRequest) + cell.imageFallbacks
        if (stills.all { it.requiresAppPreview }) {
            previewProgress?.visibility = View.GONE
            previewTitle?.text = "请在 App 内预览（点击打开 App）"
            previewTitle?.setOnClickListener {
                context.packageManager.getLaunchIntentForPackage(context.packageName)?.let {
                    context.startActivity(it)
                }
            }
        } else {
            loadImage(stills, generation)
        }
    }

    private class MeteredNetwork : java.io.IOException("METERED_NETWORK")

    /** One video on screen. Consent is for this video on one network only. */
    private inner class VideoPlay(val cell: Cell, val generation: Int) {
        val request get() = cell.videoRequest
        val control = PreviewLoadControl(limited = false)
        val disk: PlaybackCache.Session? = request.streamKey
            ?.let { PlaybackCache.previews(context).session("preview", it) }
        @Volatile var approved: String? = null
        @Volatile var stream: PreviewStream? = null
        @Volatile private var cancelled = false

        /** The network that still needs a yes. */
        fun unapproved() = NetworkStatusChannel.meteredId(context)?.takeIf { it != approved }

        /** Every request passes here, on the loader's thread. */
        private fun admit() {
            val metered = NetworkStatusChannel.meteredId(context)
            if (metered != null && metered != approved) throw PlaybackFailure("metered")
            control.metered = metered != null
            stream?.economical = metered != null
        }

        fun open(size: Long) = stream ?: PreviewStream(request, previewHttp, disk, ::admit, size,
            onSize = { NativeLog.i("PreviewPlayer", "event=file source=overlay sizeBytes=$it") },
        ).also {
            it.play()
            stream = it
            if (cancelled) it.cancel()
        }

        fun cancel() {
            cancelled = true
            stream?.let {
                it.cancel()
                NativeLog.i("PreviewPlayer", "event=release source=overlay networkBytes=${it.networkBytes}")
            }
        }
    }

    private fun promptBackground(active: Boolean) = GradientDrawable().apply {
        setColor((if (active) 0xFFFF5340 else 0xCC202020).toInt())
        cornerRadius = dp(24).toFloat()
    }

    private fun promptAt(x: Float, y: Float) = previewFailure.run {
        visibility == View.VISIBLE && x >= this.x && x < this.x + width && y >= this.y && y < this.y + height
    }

    private fun hoverPrompt(over: Boolean) {
        if (over == overPrompt) return
        overPrompt = over
        previewFailure.background = promptBackground(over)
        if (over) performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
    }

    /** Lifting the finger where it already rests must not be a yes. */
    private fun movePromptAwayFromFinger() {
        previewFailure.measure(
            MeasureSpec.makeMeasureSpec(width, MeasureSpec.AT_MOST),
            MeasureSpec.makeMeasureSpec(height, MeasureSpec.AT_MOST),
        )
        val half = previewFailure.measuredHeight / 2f
        val middle = height / 2f
        val target = when {
            kotlin.math.abs(touchY - middle) >= half + dp(72) -> middle
            touchY >= middle -> touchY - half - dp(72)
            else -> touchY + half + dp(72)
        }
        previewFailure.translationY = target - middle
    }

    /**
     * Asks before mobile data is used. During a peek the finger is still down:
     * it slides onto the button and lets go to accept, anywhere else to cancel.
     */
    private fun askMetered(play: VideoPlay, network: String, size: Long?, go: () -> Unit) {
        if (!previewCurrent(play.generation)) return
        val peek = !isStickyPreview
        NativeLog.i("PreviewPlayer", "event=hold source=overlay reason=metered total=${size ?: -1} peek=$peek")
        previewProgress?.visibility = View.GONE
        videoControlBar?.visibility = View.GONE
        previewFailure.apply {
            text = meteredPreviewText(size, slide = peek)
            isClickable = true
            isFocusable = true
            visibility = View.VISIBLE
            bringToFront()
        }
        if (peek) movePromptAwayFromFinger()
        meteredPrompt = {
            NativeLog.i("PreviewPlayer", "event=consent source=overlay peek=$peek")
            meteredPrompt = null
            play.approved = network
            previewFailure.visibility = View.GONE
            hoverPrompt(false)
            previewProgress?.visibility = View.VISIBLE
            pinnedPreview = true
            previewCloseBtn?.visibility = View.VISIBLE
            prevArrowBtn?.visibility = if (previewIndex > 0) View.VISIBLE else View.GONE
            nextArrowBtn?.visibility = if (previewIndex < cells.size - 1) View.VISIBLE else View.GONE
            videoControlBar?.visibility = View.VISIBLE
            go()
        }
    }

    private fun videoFailed(play: VideoPlay, code: String) {
        if (!previewCurrent(play.generation)) return
        NativeLog.i("PreviewPlayer", "event=error source=overlay errorCode=$code")
        showLiveStill(play.cell, play.generation, failed = true)
    }

    private fun playVideo(play: VideoPlay) {
        pool.execute {
            try {
                val (received, whole) = runCatching { play.disk?.coverage() }.getOrNull() ?: (0L to null)
                val source = play.open(whole ?: 0L)
                // A complete copy on disk is checked before it counts as one.
                val complete = whole != null && received >= whole &&
                    runCatching { play.disk?.complete(whole) }.getOrNull() == true
                val metered = NetworkStatusChannel.meteredId(context)
                if (previewNeedsConsent(metered, play.approved, if (complete) received else 0L, whole)) {
                    // The question names the size. This one byte is all it costs.
                    val size = runCatching { source.probe() }.getOrNull()?.takeIf { it > 0 }
                    main.post { askMetered(play, metered!!, size) { playVideo(play) } }
                    return@execute
                }
                play.request.checkedHeaders(play.request.checkedUri(play.request.url).host)
                main.post {
                    if (previewCurrent(play.generation)) startPlayer(play, source, null) else play.cancel()
                }
            } catch (error: Exception) {
                val code = if (error is NativeMediaRequest.Rejected) error.code else "SOURCE_OPEN_FAILED"
                main.post { videoFailed(play, code) }
            }
        }
    }

    /** For servers that do not answer ranges: the whole file is fetched before it plays. */
    private fun downloadVideo(play: VideoPlay) {
        pool.execute {
            fun ask(network: String) {
                val size = runCatching { play.request.videoSize() }.getOrNull()
                main.post { askMetered(play, network, size) { downloadVideo(play) } }
            }
            play.unapproved()?.let { ask(it); return@execute }
            val file = try { PreviewPool.files.acquire(true) } catch (_: Exception) {
                main.post { videoFailed(play, "SOURCE_NO_SPACE") }
                return@execute
            }
            try {
                // All HTTPS headers and every redirect remain policy checked here.
                // ExoPlayer receives only a private local file, never cookies.
                play.request.writeVideo(
                    file,
                    admit = { if (play.unapproved() != null) throw MeteredNetwork() },
                ) { PreviewPool.files.reserve(file, it) }
            } catch (error: Exception) {
                PreviewPool.files.release(file)
                if (error !is NativeMediaRequest.Rejected) {
                    play.unapproved()?.let { ask(it); return@execute }
                }
                main.post { videoFailed(play, "SOURCE_DOWNLOAD_FAILED") }
                return@execute
            }
            main.post {
                if (!previewCurrent(play.generation)) { PreviewPool.files.release(file); return@post }
                previewVideoFile = file
                startPlayer(play, null, file)
            }
        }
    }

    /** Plays [stream], or the downloaded [file]. */
    private fun startPlayer(play: VideoPlay, stream: PreviewStream?, file: java.io.File?) {
        val opened = SystemClock.elapsedRealtime()
        var mime = "unknown"
        var decoder = "unknown"
        var width = 0
        var height = 0
        var fallback = false
        var shown = false
        val fallbackTrace = DecoderFallbackTrace()
        val (token, player) = playerSessions.begin {
            val renderers = object : DefaultRenderersFactory(context) {
                override fun getCodecAdapterFactory(): MediaCodecAdapter.Factory {
                    val delegate = super.getCodecAdapterFactory()
                    return MediaCodecAdapter.Factory { configuration ->
                        try { delegate.createAdapter(configuration) }
                        catch (error: Exception) {
                            if (configuration.format.sampleMimeType?.startsWith("video/") == true) {
                                fallbackTrace.initializationFailed(configuration.codecInfo.name)
                            }
                            throw error
                        }
                    }
                }
            }.setEnableDecoderFallback(true)
            ExoPlayer.Builder(context, renderers)
                .apply { if (stream != null) setLoadControl(play.control) }.build()
        }
        mediaPlayer = player
        fun current() = previewCurrent(play.generation) && playerSessions.accepts(token, player)
        fun log(event: String, code: String = "none") {
            if (!current()) return
            fun safe(value: String) = value.take(120).replace(Regex("[^A-Za-z0-9_./-]"), "_")
            NativeLog.i("PreviewPlayer", "event=$event source=${if (stream != null) "overlay" else "overlay_file"} " +
                "generation=$token host=${play.request.diagnosticHost} " +
                "mime=${safe(mime)} width=$width height=$height decoder=${safe(decoder)} " +
                "decoderFallback=$fallback fallbackEnabled=true errorCode=${safe(code)} " +
                "networkBytes=${stream?.networkBytes ?: 0} elapsedMs=${SystemClock.elapsedRealtime() - opened}")
        }
        fun failed(code: String) {
            if (!current()) return
            log("error", code)
            // Invalidate first, unbind and release before displaying a still.
            releasePlayer()
            showLiveStill(play.cell, play.generation, failed = true)
        }
        fun stopTimeout() {
            previewFrameTimeout?.let { main.removeCallbacks(it) }
            previewFrameTimeout = null
        }
        fun startTimeout() {
            stopTimeout()
            // A stream also has to fetch its beginning.
            val timeout = Runnable { failed("ERROR_CODE_TIMEOUT") }
            previewFrameTimeout = timeout
            main.postDelayed(timeout, if (stream != null) 30000L else 15000L)
        }
        player.addAnalyticsListener(object : AnalyticsListener {
            override fun onVideoInputFormatChanged(eventTime: AnalyticsListener.EventTime,
                format: Format, decoderReuseEvaluation: androidx.media3.exoplayer.DecoderReuseEvaluation?) {
                if (!current()) return
                mime = format.sampleMimeType ?: "unknown"
                width = format.width.coerceAtLeast(0)
                height = format.height.coerceAtLeast(0)
                log("format")
            }
            override fun onVideoCodecError(eventTime: AnalyticsListener.EventTime, videoCodecError: Exception) {
                if (!current()) return
                fallbackTrace.codecFailed()
                log("decoderError", "VIDEO_CODEC_ERROR")
            }
            override fun onVideoDecoderInitialized(eventTime: AnalyticsListener.EventTime,
                decoderName: String, initializedTimestampMs: Long, initializationDurationMs: Long) {
                if (!current()) return
                fallback = fallbackTrace.initialized(decoderName)
                decoder = decoderName
                log("decoderInitialized")
            }
        })
        player.addListener(object : Player.Listener {
            override fun onVideoSizeChanged(videoSize: VideoSize) {
                if (!current()) return
                width = videoSize.width
                height = videoSize.height
                fitVideoToView(width, height)
            }
            override fun onRenderedFirstFrame() {
                if (!current()) return
                shown = true
                log("firstFrame")
                previewTexture?.alpha = 1f
                stopTimeout()
                previewProgress?.visibility = View.GONE
                previewImage?.visibility = View.GONE
            }
            override fun onPlaybackStateChanged(state: Int) {
                if (!current()) return
                if (state == Player.STATE_READY) {
                    // Looping a video that does not fit the cache would load it again and again.
                    player.repeatMode = if (stream == null || stream.replayable) Player.REPEAT_MODE_ONE
                        else Player.REPEAT_MODE_OFF
                    if (shown) previewProgress?.visibility = View.GONE
                } else if (state == Player.STATE_ENDED) {
                    // As in the App, consent ends with the video.
                    play.approved = null
                    player.pause()
                    playPauseBtn?.isPlaying = false
                }
            }
            override fun onPlayerError(error: PlaybackException) {
                if (!current()) return
                val cause = previewFailureOf(error)
                val metered = play.unapproved()
                when {
                    stream != null && metered != null && cause?.reason in setOf("metered", "io") -> {
                        // The last picture stays under the question.
                        stopTimeout()
                        log("hold")
                        askMetered(play, metered, stream.size.takeIf { it > 0 }) {
                            if (!shown) startTimeout()
                            player.prepare()
                            player.play()
                        }
                    }
                    stream != null && cause?.reason == "range" && !shown -> {
                        log("fallback", "range")
                        stopTimeout()
                        playerSessions.close()
                        mediaPlayer = null
                        downloadVideo(play)
                    }
                    // The network came back free between the failure and this call.
                    cause?.reason == "metered" -> player.prepare()
                    else -> failed(cause?.reason ?: error.errorCodeName)
                }
            }
        })
        try {
            player.volume = 0f
            player.setVideoTextureView(previewTexture)
            if (stream != null) player.setMediaSource(previewMediaSource(stream))
            else player.setMediaItem(MediaItem.fromUri(Uri.fromFile(file!!)))
            startTimeout()
            log("prepare")
            player.prepare()
            player.play()
        } catch (_: Exception) { failed("ERROR_CODE_UNSPECIFIED") }
    }

    private fun loadImage(requests: List<NativeMediaRequest>, generation: Int, keepProgress: Boolean = false) {
        val target = previewImage ?: return
        val cell = cells.getOrNull(previewIndex)
        val thumb = cell?.thumbRequest
        val pixels = (resources.displayMetrics.widthPixels - dp(28) - dp(8) * (COLS - 1)) / COLS
        val memory = if (thumb?.canUseMemory() == true) NativeThumbBitmaps.get(thumb.bitmapKey(pixels)) else null
        target.scaleType = ImageView.ScaleType.FIT_CENTER
        target.setImageBitmap(memory)
        val maxDim = resources.displayMetrics.widthPixels.coerceAtLeast(resources.displayMetrics.heightPixels)
        pool.execute {
            val (bmp, denied) = decodeFirstImage(requests, maxDim)
            val result = bmp
            main.post {
                if (previewCurrent(generation)) {
                    if (!keepProgress) previewProgress?.visibility = View.GONE
                    if (denied && !keepProgress) previewTitle?.text = "该资源地址不在允许范围内"
                    if (result != null) {
                        val parent = target.parent as? View
                        val fit = stillLetterbox(result.width, result.height,
                            parent?.width ?: target.width, parent?.height ?: target.height)
                        target.scaleType = ImageView.ScaleType.FIT_CENTER
                        if (fit != null) target.layoutParams = LayoutParams(fit.width, fit.height, Gravity.CENTER)
                        target.setImageBitmap(result)
                    }
                }
            }
        }
    }

    private fun cancelHoldPreview() {
        holdToOpen.cancel()
        holdTrigger?.let { main.removeCallbacks(it) }
        holdTrigger = null
        holdTick?.let { main.removeCallbacks(it) }
        holdTick = null
        holdAnimator?.cancel()
        holdAnimator = null
        holdIndicator?.visibility = View.GONE
        holdPreview = false
    }

    private fun hidePreview() {
        val prevIndex = previewIndex
        if (prevIndex >= 0) {
            onCancelPreviewHd?.invoke(prevIndex)
        }
        cancelHoldPreview()
        previewIndex = -1
        previewGeneration++
        pinnedPreview = false
        resetStill()
        releasePlayer()
        previewOverlay?.visibility = View.GONE
        previewImage?.setImageBitmap(null)
        videoControlBar?.visibility = View.GONE
        previewTexture?.setTransform(null)
    }

    /**
     * Letterbox the preview video.
     *
     * A TextureView always stretches its surface to its own bounds, so a 9:16
     * clip in a portrait overlay looked pulled out of shape. Scale it uniformly
     * to fit inside the visible area and let the overlay background fill the
     * rest. No-op until both the media and the view have a size.
     */
    private fun fitVideoToView(
        videoWidth: Int,
        videoHeight: Int,
        viewWidth: Int = previewTexture?.width ?: 0,
        viewHeight: Int = previewTexture?.height ?: 0,
    ) {
        val texture = previewTexture ?: return
        val fit = videoFitScale(videoWidth, videoHeight, viewWidth, viewHeight) ?: return
        val matrix = Matrix()
        matrix.setScale(
            fit.scaleX,
            fit.scaleY,
            viewWidth / 2f,
            viewHeight / 2f,
        )
        texture.setTransform(matrix)
    }

    private var previewVideoFile: java.io.File? = null

    private fun releasePlayer() {
        main.removeCallbacks(updateProgressRunnable)
        previewFrameTimeout?.let { main.removeCallbacks(it) }
        previewFrameTimeout = null
        playerSessions.close()
        mediaPlayer = null
        videoPlay?.cancel()
        videoPlay = null
        previewTexture?.surfaceTextureListener = null
        previewTexture?.setTransform(Matrix())
        previewTexture?.alpha = 0f
        previewImage?.scaleType = ImageView.ScaleType.FIT_CENTER
        previewImage?.imageMatrix = Matrix()
        previewImage?.layoutParams = LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT, Gravity.CENTER)
        previewVideoFile?.let(PreviewPool.files::release)
        previewVideoFile = null
    }

    /// Pulsing placeholder animation shared by every pending thumbnail.
    private fun startShimmer() {
        if (shimmerAnim != null) return
        shimmerAnim = ValueAnimator.ofFloat(0.35f, 0.95f).apply {
            duration = 550
            repeatCount = ValueAnimator.INFINITE
            repeatMode = ValueAnimator.REVERSE
            addUpdateListener { anim ->
                val v = anim.animatedValue as Float
                for (s in shimmers) s.alpha = v
            }
            start()
        }
    }

    private fun updateFooter() {
        val total = cells.size
        countLabel.text = "已选 ${selected.size}/$total"
        allBtn.text = if (total > 0 && selected.size == total) "取消全选" else "全选"
        downloadBtn.text = "下载 (${selected.size})"
        downloadBtn.alpha = if (selected.isEmpty()) 0.5f else 1f
    }

    /** Replace the selection with the numbers typed in [specInput]. */
    private fun applySpec() {
        val text = specInput.text.toString()
        if (text.isBlank()) return
        val total = cells.size
        val r = IndexSpec.parse(text, total)
        selected.clear()
        selected.addAll(r.indices)
        for (s in syncers) s()
        updateFooter()
        specHint.setTextColor(
            if (r.invalid || r.outOfRange) 0xFFFFB26A.toInt() else 0x99FFFFFF.toInt()
        )
        specHint.text = when {
            r.invalid -> "有无法识别的编号，共 $total 张"
            r.outOfRange -> "部分编号超出范围，共 $total 张"
            else -> "已选 ${r.indices.size} 项"
        }
        // Hide the keyboard so the download button is reachable.
        runCatching {
            val imm = context.getSystemService(Context.INPUT_METHOD_SERVICE)
                as android.view.inputmethod.InputMethodManager
            imm.hideSoftInputFromWindow(specInput.windowToken, 0)
        }
    }

    private fun toggleAll() {
        if (selected.size == cells.size) {
            selected.clear()
        } else {
            selected.clear()
            selected.addAll(cells.indices)
        }
        for (s in syncers) s()
        updateFooter()
    }

    private fun loadThumb(requests: List<NativeMediaRequest>, target: ImageView, shimmer: View) {
        val pixels = target.width.takeIf { it > 0 } ?: dp(TARGET_PX)
        val first = requests.firstOrNull()
        val memory = if (first?.canUseMemory() == true) NativeThumbBitmaps.get(first.bitmapKey(pixels)) else null
        if (memory != null) {
            target.setImageBitmap(memory)
            shimmer.visibility = View.GONE
            shimmers.remove(shimmer)
            NativeLog.i("ThumbLoad", "event=memory_hit queue=read waitMs=0 ioMs=0 ms=0 key=${first?.cacheLabel}")
            return
        }
        fun display(bmp: Bitmap?, denied: Boolean) {
            main.post {
                if (target.isAttachedToWindow) {
                    if (bmp != null) target.setImageBitmap(bmp)
                    if (bmp == null && !denied) {
                        val box = target.parent as? FrameLayout
                        val retry = TextView(context).apply {
                            text = "加载失败，点击重试"
                            setTextColor(Color.WHITE)
                            textSize = 11f
                            gravity = Gravity.CENTER
                            setOnClickListener {
                                box?.removeView(this)
                                shimmer.visibility = View.VISIBLE
                                loadThumb(requests, target, shimmer)
                            }
                        }
                        box?.addView(retry, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
                    }
                    if (denied) {
                        target.setImageResource(android.R.drawable.ic_delete)
                        android.widget.Toast.makeText(context,
                            "该资源地址不在允许范围内", android.widget.Toast.LENGTH_SHORT).show()
                    }
                    shimmer.visibility = View.GONE
                    shimmers.remove(shimmer)
                }
            }
        }
        fun next(index: Int, denied: Boolean, retry: Boolean = true) {
            if (index >= requests.size) { display(null, denied); return }
            val request = requests[index]
            if (request.requiresAppPreview) { next(index + 1, denied); return }
            request.imageAsync { bytes, error ->
                if (bytes == null) { next(index + 1, denied || error is NativeMediaRequest.Rejected); return@imageAsync }
                val queued = System.nanoTime()
                NativeThumbBitmaps.decoders.execute {
                    val start = System.nanoTime()
                    val bitmap = runCatching { decodeSampled(bytes, pixels, request.cacheLabel) }.getOrNull()
                    val end = System.nanoTime()
                    NativeLog.i("ThumbLoad", "event=decode queue=read worker=bitmap waitMs=${(start - queued) / 1_000_000} ioMs=${(end - start) / 1_000_000} ms=${(end - queued) / 1_000_000} key=${request.cacheLabel}")
                    if (bitmap != null) {
                        NativeThumbBitmaps.put(first?.bitmapKey(pixels), bitmap, request.memoryExpiry())
                        display(bitmap, false)
                    } else if (retry && request.cacheKey != null) {
                        SharedPreviewBridge.queues.write(request.cacheLabel, { SharedPreviewBridge.invalidate(request.cacheKey) }) {
                            next(index, denied, false)
                        }
                    } else next(index + 1, denied)
                }
            }
        }
        next(0, false)
    }

    private fun decodeFirstImage(requests: List<NativeMediaRequest>, target: Int): Pair<Bitmap?, Boolean> {
        var denied = false
        for (request in requests) {
            if (request.requiresAppPreview) continue
            try {
                val bitmap = decodeSampled(request.readImage(), target, request.cacheLabel)
                if (bitmap != null) return bitmap to false
                NativeLog.i("PreviewImage", "event=error host=${request.diagnosticHost} errorCode=decode")
            } catch (error: NativeMediaRequest.Rejected) {
                denied = true
                NativeLog.i("PreviewImage", "event=error host=${request.diagnosticHost} errorCode=${error.code}")
            } catch (error: Exception) {
                val code = error.javaClass.simpleName.takeIf {
                    it.matches(Regex("[A-Za-z0-9_]{1,80}"))
                } ?: "request"
                NativeLog.i("PreviewImage", "event=error host=${request.diagnosticHost} errorCode=$code")
            }
        }
        return null to denied
    }

    private fun decodeSampled(bytes: ByteArray, target: Int, label: String): Bitmap? {
        return OrientedBitmap.decode(bytes, target, label)
    }

    private fun finish(result: List<Int>?) {
        if (finished) return
        finished = true
        downloadBtn.isEnabled = false
        hidePreview()
        main.post { onResult(result) }
    }

    fun release() {
        aiDialog?.dismiss()
        aiDialog = null
        hidePreview()
        shimmerAnim?.cancel()
        shimmerAnim = null
        pool.shutdownNow()
    }
}

/**
 * Uniform scale needed to fit a video inside a view without distortion.
 *
 * Pure math, kept next to its only caller and unit-tested on the JVM: applying
 * these factors about the view centre letterboxes the clip instead of pulling
 * it out of shape.
 */
internal data class VideoFit(val scaleX: Float, val scaleY: Float)

internal fun meteredPreviewText(size: Long?, slide: Boolean = false): String {
    val cost = when {
        size == null -> "视频大小未知"
        size >= 100L * 1024 * 1024 -> "视频大小 ${size / (1024 * 1024)} MB"
        else -> String.format(Locale.US, "视频大小 %.1f MB", size / (1024.0 * 1024))
    }
    val how = if (slide) "按住滑到此处松手，仅本次播放" else "点按此处仅本次播放"
    return "使用移动数据播放？\n$cost，加载会消耗流量\n$how"
}

internal fun previewUsesVideo(video: Boolean, live: Boolean) = video || live

internal fun previewFirstFrame(info: Int) = info == 3

internal fun videoFitScale(
    videoWidth: Int,
    videoHeight: Int,
    viewWidth: Int,
    viewHeight: Int,
): VideoFit? {
    if (videoWidth <= 0 || videoHeight <= 0 || viewWidth <= 0 || viewHeight <= 0) return null
    val scale = minOf(
        viewWidth.toFloat() / videoWidth,
        viewHeight.toFloat() / videoHeight,
    )
    return VideoFit(
        scaleX = scale * videoWidth / viewWidth,
        scaleY = scale * videoHeight / viewHeight,
    )
}

/** Tags the post has already come first; the order is kept otherwise. */
internal fun orderedRecentTags(tags: List<*>) =
    tags.sortedBy {
        val tag = it as? Map<*, *>
        if (tag?.get("favorite") == true) 0 else if (tag?.get("linked") == true) 1 else 2
    }

private val PANEL_BACKGROUND = 0xFF1C1B1A.toInt()

/** Places the tags in rows, from start to end. */
internal class TagFlowLayout(context: Context, private val gap: Int) : android.view.ViewGroup(context) {
    private fun place(width: Int, put: (View, Int, Int) -> Unit): Int {
        var x = 0
        var y = 0
        var line = 0
        for (i in 0 until childCount) {
            val child = getChildAt(i)
            if (x > 0 && x + child.measuredWidth > width) {
                x = 0
                y += line + gap
                line = 0
            }
            put(child, x, y)
            x += child.measuredWidth + gap
            line = maxOf(line, child.measuredHeight)
        }
        return y + line
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val width = MeasureSpec.getSize(widthMeasureSpec)
        for (i in 0 until childCount) {
            val child = getChildAt(i)
            child.measure(MeasureSpec.makeMeasureSpec(width, MeasureSpec.AT_MOST),
                MeasureSpec.makeMeasureSpec(child.layoutParams.height, MeasureSpec.EXACTLY))
        }
        setMeasuredDimension(width, place(width) { _, _, _ -> })
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        place(r - l) { child, x, y ->
            child.layout(x, y, x + child.measuredWidth, y + child.measuredHeight)
        }
    }
}

/** Scrolls once the tags need more than [maxHeight]. */
internal class TagListView(context: Context, maxHeight: Int) : ScrollView(context) {
    var maxHeight = maxHeight
        set(value) {
            field = value
            requestLayout()
        }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) = super.onMeasure(
        widthMeasureSpec, MeasureSpec.makeMeasureSpec(maxHeight, MeasureSpec.AT_MOST))
}

internal class TagScrollView(context: android.content.Context) : android.widget.HorizontalScrollView(context) {
    private val unit = resources.displayMetrics.density
    private val fade = Paint().apply {
        shader = android.graphics.LinearGradient(0f, 0f, 30 * unit, 0f,
            PANEL_BACKGROUND, Color.TRANSPARENT, android.graphics.Shader.TileMode.CLAMP)
    }
    private val arrow = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE
        style = Paint.Style.STROKE
        strokeWidth = 1.6f * unit
        strokeCap = Paint.Cap.ROUND
    }
    private val outline = Paint(arrow).apply {
        color = Color.BLACK
        strokeWidth = arrow.strokeWidth + 2 * unit
        strokeJoin = Paint.Join.ROUND
    }
    private val chevron = Path().apply {
        moveTo(10 * unit, -4 * unit)
        lineTo(6 * unit, 0f)
        lineTo(10 * unit, 4 * unit)
    }

    override fun dispatchDraw(canvas: Canvas) {
        super.dispatchDraw(canvas)
        for (direction in -1..1 step 2) {
            if (!canScrollHorizontally(direction)) continue
            canvas.save()
            canvas.translate(scrollX.toFloat() + if (direction > 0) width else 0, 0f)
            if (direction > 0) canvas.scale(-1f, 1f)
            canvas.drawRect(0f, 0f, 30 * unit, height.toFloat(), fade)
            canvas.translate(4 * unit, height / 2f)
            canvas.drawPath(chevron, outline)
            canvas.drawPath(chevron, arrow)
            canvas.restore()
        }
    }
}
