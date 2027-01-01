package site.daberna.online

import android.annotation.SuppressLint
import android.content.ActivityNotFoundException
import android.content.Intent
import android.graphics.Color
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Typeface
import android.net.Uri
import android.net.http.SslError
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Message
import android.util.Log
import android.view.View
import android.view.ViewGroup
import android.view.Gravity
import android.webkit.CookieManager
import android.webkit.DownloadListener
import android.webkit.SslErrorHandler
import android.webkit.ValueCallback
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.JavascriptInterface
import android.webkit.WebViewClient
import android.widget.FrameLayout
import android.app.Dialog
import android.graphics.drawable.GradientDrawable
import android.widget.LinearLayout
import android.widget.Toast
import android.widget.TextView
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.core.view.WindowCompat

class MainActivity : AppCompatActivity() {
    private lateinit var webView: WebView
    private lateinit var rootContainer: FrameLayout
    private lateinit var splashScreen: View
    private val splashHandler = Handler(Looper.getMainLooper())
    private var pageLoaded = false
    private var splashMinimumPassed = false
    private var fileCallback: ValueCallback<Array<Uri>>? = null
    private var appUpdater: AppUpdater? = null

    private val filePicker = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        val callback = fileCallback
        fileCallback = null
        if (callback != null) {
            val uris = if (result.resultCode == RESULT_OK && result.data != null) {
                WebChromeClient.FileChooserParams.parseResult(result.resultCode, result.data)
            } else null
            callback.onReceiveValue(uris)
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        WindowCompat.setDecorFitsSystemWindows(window, true)
        window.statusBarColor = Color.rgb(47, 12, 25)
        window.navigationBarColor = Color.rgb(25, 8, 15)

        webView = createWebView()
        webView.addJavascriptInterface(AndroidBridge(), "DabernaAndroid")
        rootContainer = FrameLayout(this)
        rootContainer.addView(webView, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT
        ))
        splashScreen = createSplashScreen()
        rootContainer.addView(splashScreen, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT
        ))
        setContentView(rootContainer)
        appUpdater = AppUpdater(this).also { it.start() }
        splashHandler.postDelayed({
            splashMinimumPassed = true
            hideSplashIfReady()
        }, 900L)

        CookieManager.getInstance().setAcceptCookie(true)
        CookieManager.getInstance().setAcceptThirdPartyCookies(webView, true)

        webView.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            databaseEnabled = true
            loadsImagesAutomatically = true
            mediaPlaybackRequiresUserGesture = false
            allowFileAccess = false
            allowContentAccess = true
            javaScriptCanOpenWindowsAutomatically = true
            setSupportMultipleWindows(true)
            builtInZoomControls = false
            displayZoomControls = false
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            cacheMode = WebSettings.LOAD_DEFAULT
            userAgentString = "$userAgentString DabernaAndroid/1.1"
        }

        webView.webViewClient = object : WebViewClient() {
            override fun onPageStarted(view: WebView?, url: String?, favicon: android.graphics.Bitmap?) {
                Log.d(TAG, "Page started: $url")
            }

            override fun onPageFinished(view: WebView?, url: String?) {
                Log.d(TAG, "Page finished: $url")
                // Apply a subtle Android-only card-grid polish; the live website remains unchanged.
                view?.evaluateJavascript(APP_CARD_STYLE_SCRIPT, null)
                pageLoaded = true
                hideSplashIfReady()
            }

            override fun onReceivedError(
                view: WebView?,
                request: WebResourceRequest?,
                error: android.webkit.WebResourceError?
            ) {
                if (request?.isForMainFrame == true) {
                    pageLoaded = true
                    hideSplashIfReady()
                    Toast.makeText(
                        this@MainActivity,
                        "اتصال به سایت برقرار نشد؛ اینترنت را بررسی و دوباره تلاش کنید.",
                        Toast.LENGTH_LONG
                    ).show()
                } else {
                    Log.w(TAG, "Subresource error: ${request?.url} / ${error?.description}")
                }
            }

            override fun onReceivedHttpError(
                view: WebView?,
                request: WebResourceRequest?,
                errorResponse: android.webkit.WebResourceResponse?
            ) {
                if (request?.isForMainFrame == false) {
                    Log.w(TAG, "HTTP ${errorResponse?.statusCode}: ${request.url}")
                }
            }

            override fun onReceivedSslError(view: WebView?, handler: SslErrorHandler?, error: SslError?) {
                // Never bypass certificate errors.
                handler?.cancel()
            }

            override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean {
                val uri = request?.url ?: return false
                return routeUrl(uri)
            }
        }

        webView.webChromeClient = object : WebChromeClient() {
            override fun onShowFileChooser(
                webView: WebView?,
                callback: ValueCallback<Array<Uri>>?,
                params: FileChooserParams?
            ): Boolean {
                fileCallback?.onReceiveValue(null)
                fileCallback = callback
                return try {
                    val pickerIntent = params?.createIntent() ?: Intent(Intent.ACTION_GET_CONTENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = "*/*"
                    }
                    filePicker.launch(pickerIntent)
                    true
                } catch (e: Exception) {
                    Log.e(TAG, "Unable to open file picker", e)
                    fileCallback?.onReceiveValue(null)
                    fileCallback = null
                    false
                }
            }

            override fun onCreateWindow(
                view: WebView?,
                isDialog: Boolean,
                isUserGesture: Boolean,
                resultMsg: Message?
            ): Boolean {
                if (!isUserGesture || resultMsg == null) return false
                val popup = WebView(this@MainActivity)
                popup.settings.javaScriptEnabled = true
                popup.settings.domStorageEnabled = true
                popup.webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(v: WebView?, request: WebResourceRequest?): Boolean {
                        val uri = request?.url ?: return false
                        if (uri.scheme == "https" && uri.host.equals(APP_HOST, ignoreCase = true)) {
                            webView.loadUrl(uri.toString())
                        } else {
                            routeUrl(uri)
                        }
                        v?.stopLoading()
                        v?.destroy()
                        return true
                    }
                }
                val transport = resultMsg.obj as? WebView.WebViewTransport ?: run {
                    popup.destroy()
                    return false
                }
                transport.webView = popup
                resultMsg.sendToTarget()
                return true
            }

            override fun onConsoleMessage(message: android.webkit.ConsoleMessage?): Boolean {
                message?.let {
                    Log.d(TAG, "JS ${it.message()} -- ${it.sourceId()}:${it.lineNumber()}")
                }
                return true
            }
        }

        webView.setDownloadListener(DownloadListener { url, _, _, _, _ ->
            runCatching { openExternal(Uri.parse(url)) }
                .onFailure { Log.e(TAG, "Download link failed: $url", it) }
        })

        if (savedInstanceState == null || webView.restoreState(savedInstanceState) == null) {
            webView.loadUrl(APP_URL)
        }
    }

    private inner class AndroidBridge {
        @JavascriptInterface
        fun closeApp() {
            runOnUiThread {
                finishAffinity()
            }
        }
    }

    private fun hideSplashIfReady() {
        if (pageLoaded && splashMinimumPassed && ::splashScreen.isInitialized) {
            splashScreen.animate().alpha(0f).setDuration(220L).withEndAction {
                if (splashScreen.parent != null) rootContainer.removeView(splashScreen)
            }.start()
        }
    }

    private fun createSplashScreen(): View {
        val frame = FrameLayout(this).apply {
            setBackgroundColor(Color.rgb(47, 12, 25))
            alpha = 1f
        }
        val cards = object : View(this) {
            private val fill = Paint(Paint.ANTI_ALIAS_FLAG)
            private val text = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = Color.rgb(76, 34, 37)
                textAlign = Paint.Align.CENTER
                typeface = Typeface.create("sans-serif", Typeface.BOLD)
            }
            override fun onDraw(canvas: Canvas) {
                super.onDraw(canvas)
                val w = width.toFloat()
                val h = height.toFloat()
                val cardW = w * 0.39f
                val cardH = h * 0.43f
                val cx = w / 2f
                val cy = h * 0.48f
                val layouts = listOf(
                    Triple(cx - cardW * 0.57f, cy + 10f, -13f),
                    Triple(cx + cardW * 0.57f, cy + 10f, 13f),
                    Triple(cx, cy - 2f, 2f)
                )
                layouts.forEachIndexed { index, (x, y, angle) ->
                    val save = canvas.save()
                    canvas.rotate(angle, x, y)
                    val left = x - cardW / 2f
                    val top = y - cardH / 2f
                    fill.color = Color.rgb(250, 242, 224)
                    fill.setShadowLayer(13f, 0f, 7f, Color.argb(110, 0, 0, 0))
                    canvas.drawRoundRect(left, top, left + cardW, top + cardH, 13f, 13f, fill)
                    fill.clearShadowLayer()
                    fill.style = Paint.Style.STROKE
                    fill.strokeWidth = 3f
                    fill.color = Color.rgb(205, 164, 83)
                    canvas.drawRoundRect(left + 4f, top + 4f, left + cardW - 4f, top + cardH - 4f, 10f, 10f, fill)
                    fill.style = Paint.Style.FILL
                    text.textSize = cardW * 0.095f
                    canvas.drawText("دبرنا", x, top + cardH * 0.16f, text)
                    val gridTop = top + cardH * 0.23f
                    val cell = cardW * 0.235f
                    val gap = cardW * 0.035f
                    val gridLeft = x - (cell * 3f + gap * 2f) / 2f
                    val nums = when (index) {
                        0 -> listOf("۱۲", "", "۳۵", "۴۱", "۵۸", "", "", "۷۲", "۸۹")
                        1 -> listOf("", "۲۴", "۳۶", "۴۴", "", "۶۱", "۷۳", "", "۹۰")
                        else -> listOf("۸", "۱۹", "", "", "۴۷", "۵۵", "۶۶", "", "۸۴")
                    }
                    for (row in 0..2) for (col in 0..2) {
                        val l = gridLeft + col * (cell + gap)
                        val t = gridTop + row * (cell + gap)
                        fill.color = Color.rgb(255, 250, 240)
                        canvas.drawRoundRect(l, t, l + cell, t + cell, 4f, 4f, fill)
                        fill.style = Paint.Style.STROKE
                        fill.strokeWidth = 1.5f
                        fill.color = Color.rgb(190, 151, 75)
                        canvas.drawRoundRect(l, t, l + cell, t + cell, 4f, 4f, fill)
                        fill.style = Paint.Style.FILL
                        val value = nums[row * 3 + col]
                        if (value.isNotEmpty()) {
                            text.textSize = cell * 0.48f
                            canvas.drawText(value, l + cell / 2f, t + cell * 0.67f, text)
                        }
                    }
                    canvas.restoreToCount(save)
                }
            }
        }
        frame.addView(cards, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            (resources.displayMetrics.heightPixels * 0.56f).toInt(),
            Gravity.CENTER
        ))
        val label = TextView(this).apply {
            text = "در حال بارگذاری..."
            setTextColor(Color.rgb(236, 204, 137))
            textSize = 20f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            gravity = Gravity.CENTER
        }
        frame.addView(label, FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
            Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
        ).apply { bottomMargin = (resources.displayMetrics.heightPixels * 0.14f).toInt() })
        return frame
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun createWebView(): WebView {
        return WebView(this).apply {
            setBackgroundColor(Color.rgb(12, 22, 19))
            overScrollMode = WebView.OVER_SCROLL_NEVER
            isVerticalScrollBarEnabled = true
            isHorizontalScrollBarEnabled = false
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            settings.loadsImagesAutomatically = true
        }
    }

    private fun routeUrl(uri: Uri): Boolean {
        val scheme = uri.scheme?.lowercase() ?: return false
        if (scheme == "https" && uri.host.equals(APP_HOST, ignoreCase = true)) return false

        if (scheme == "http" || scheme == "https" ||
            scheme == "mailto" || scheme == "tel" || scheme == "sms" ||
            scheme == "smsto" || scheme == "geo"
        ) {
            openExternal(uri)
            return true
        }

        if (scheme == "intent") {
            return try {
                val intent = Intent.parseUri(uri.toString(), Intent.URI_INTENT_SCHEME)
                startActivity(intent)
                true
            } catch (_: Exception) {
                true
            }
        }
        return try {
            startActivity(Intent(Intent.ACTION_VIEW, uri))
            true
        } catch (_: ActivityNotFoundException) {
            true
        }
    }

    private fun openExternal(uri: Uri) {
        try {
            startActivity(Intent(Intent.ACTION_VIEW, uri))
        } catch (_: ActivityNotFoundException) {
            Toast.makeText(this, "برنامه‌ای برای باز کردن این پیوند پیدا نشد.", Toast.LENGTH_SHORT).show()
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        if (::webView.isInitialized) webView.saveState(outState)
        super.onSaveInstanceState(outState)
    }

    override fun onPause() {
        if (::webView.isInitialized) {
            webView.onPause()
            CookieManager.getInstance().flush()
        }
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        if (::webView.isInitialized) webView.onResume()
        appUpdater?.onResume()
    }

    @Suppress("DEPRECATION")
    override fun onBackPressed() {
        if (::webView.isInitialized && webView.canGoBack()) {
            webView.goBack()
            return
        }

        showDabernaExitDialog()
    }

    private fun showDabernaExitDialog() {
        val dialog = Dialog(this)
        val gold = Color.rgb(224, 184, 105)
        val ivory = Color.rgb(255, 241, 211)
        val deepMaroon = Color.rgb(45, 9, 23)
        val panel = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setPadding(dp(24), dp(22), dp(24), dp(22))
            background = GradientDrawable(
                GradientDrawable.Orientation.TL_BR,
                intArrayOf(Color.rgb(91, 24, 43), deepMaroon, Color.rgb(30, 6, 16))
            ).apply {
                cornerRadius = dp(26).toFloat()
                setStroke(dp(2), gold)
            }
            elevation = dp(18).toFloat()
        }

        val emblem = TextView(this).apply {
            text = "✦"
            textSize = 30f
            gravity = Gravity.CENTER
            setTextColor(gold)
            typeface = Typeface.create("serif", Typeface.BOLD)
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(Color.rgb(67, 15, 33))
                setStroke(dp(1), gold)
            }
            elevation = dp(7).toFloat()
        }
        panel.addView(emblem, LinearLayout.LayoutParams(dp(58), dp(58)).apply {
            gravity = Gravity.CENTER_HORIZONTAL
            bottomMargin = dp(12)
        })

        val title = TextView(this).apply {
            text = "خروج از دبرنا"
            textSize = 22f
            gravity = Gravity.CENTER
            setTextColor(gold)
            typeface = Typeface.create("serif", Typeface.BOLD)
            setShadowLayer(5f, 0f, 2f, Color.argb(150, 0, 0, 0))
        }
        panel.addView(title, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT
        ).apply { bottomMargin = dp(12) })

        val message = TextView(this).apply {
            text = "آیا مطمئن هستید که می‌خواهید از برنامه خارج شوید؟"
            textSize = 16f
            gravity = Gravity.CENTER
            setTextColor(ivory)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            setLineSpacing(dp(5).toFloat(), 1f)
        }
        panel.addView(message, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT
        ).apply {
            leftMargin = dp(4)
            rightMargin = dp(4)
            bottomMargin = dp(24)
        })

        val actions = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
        }
        fun makeButton(label: String, primary: Boolean): TextView {
            return TextView(this).apply {
                text = label
                textSize = 14f
                gravity = Gravity.CENTER
                setTextColor(if (primary) Color.rgb(55, 15, 25) else gold)
                typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
                setPadding(dp(10), dp(13), dp(10), dp(13))
                background = GradientDrawable(
                    GradientDrawable.Orientation.TOP_BOTTOM,
                    if (primary) intArrayOf(Color.rgb(255, 224, 157), Color.rgb(190, 139, 55))
                    else intArrayOf(Color.rgb(104, 31, 52), Color.rgb(57, 13, 29))
                ).apply {
                    cornerRadius = dp(14).toFloat()
                    setStroke(dp(1), if (primary) Color.rgb(255, 230, 174) else gold)
                }
                elevation = dp(7).toFloat()
                isClickable = true
                isFocusable = true
            }
        }

        val stay = makeButton("خیر، ادامه می‌دهم", false)
        val exit = makeButton("بله، خروج", true)
        actions.addView(stay, LinearLayout.LayoutParams(0, dp(50), 1f).apply {
            rightMargin = dp(6)
        })
        actions.addView(exit, LinearLayout.LayoutParams(0, dp(50), 1f).apply {
            leftMargin = dp(6)
        })
        panel.addView(actions, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT
        ))
        stay.setOnClickListener { dialog.dismiss() }
        exit.setOnClickListener {
            dialog.dismiss()
            finish()
        }

        dialog.setContentView(panel)
        dialog.setCancelable(true)
        dialog.window?.apply {
            setBackgroundDrawableResource(android.R.color.transparent)
            val width = (resources.displayMetrics.widthPixels * 0.88f).toInt()
            setLayout(width, ViewGroup.LayoutParams.WRAP_CONTENT)
            addFlags(android.view.WindowManager.LayoutParams.FLAG_DIM_BEHIND)
            setDimAmount(0.72f)
        }
        dialog.show()
        dialog.window?.setLayout(
            (resources.displayMetrics.widthPixels * 0.88f).toInt(),
            ViewGroup.LayoutParams.WRAP_CONTENT
        )
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density + 0.5f).toInt()

    override fun onDestroy() {
        appUpdater?.destroy()
        appUpdater = null
        fileCallback?.onReceiveValue(null)
        fileCallback = null
        if (::webView.isInitialized) {
            (webView.parent as? ViewGroup)?.removeView(webView)
            webView.stopLoading()
            webView.loadUrl("about:blank")
            webView.clearHistory()
            webView.removeAllViews()
            webView.destroy()
        }
        super.onDestroy()
    }

    companion object {
        private const val TAG = "DabernaWebView"
        private const val APP_URL = "https://daberna-online.site.arianet.app/"
        private const val APP_HOST = "daberna-online.site.arianet.app"
        private const val APP_CARD_STYLE_SCRIPT = """
            (function () {
              if (document.getElementById('daberna-android-card-style')) return;
              var style = document.createElement('style');
              style.id = 'daberna-android-card-style';
              style.textContent = `
                .player-card .card-grid { gap: 4px !important; }
                .player-card .cell {
                  aspect-ratio: 1 / 1 !important;
                  border-radius: 7px !important;
                  font-size: clamp(11px, 2.9vw, 16px) !important;
                  box-shadow: 0 2px 0 rgba(111,76,35,.12), inset 0 1px 0 rgba(255,255,255,.9) !important;
                  transition: transform .12s ease, box-shadow .12s ease;
                }
                .player-card .cell.empty {
                  background: linear-gradient(145deg, #fbf4e8, #f2e8d9) !important;
                  border: 1px dashed #d9c6a5 !important;
                  box-shadow: inset 0 1px 2px rgba(99,60,32,.06) !important;
                }
                .player-card .cell.marked {
                  background: linear-gradient(145deg, #ffe9bd, #e9bc69) !important;
                  color: #6e3218 !important;
                  border-color: #c99545 !important;
                  box-shadow: 0 2px 0 #c08b3d, inset 0 1px 0 rgba(255,255,255,.8) !important;
                }
                .player-card .cell.selectable {
                  background: linear-gradient(145deg, #fff4d8, #f6e1b6) !important;
                  border: 2px solid #bd8735 !important;
                  box-shadow: 0 2px 0 #d6b77b !important;
                }
              `;
              document.head.appendChild(style);
            })();
        """
    }
}
