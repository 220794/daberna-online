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
import android.webkit.WebViewClient
import android.widget.FrameLayout
import androidx.appcompat.app.AlertDialog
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
    }

    @Suppress("DEPRECATION")
    override fun onBackPressed() {
        if (::webView.isInitialized && webView.canGoBack()) {
            webView.goBack()
            return
        }

        AlertDialog.Builder(this)
            .setTitle("خروج از دبرنا")
            .setMessage("آیا مطمئن هستید که می‌خواهید از برنامه خارج شوید؟")
            .setPositiveButton("بله، خروج") { _, _ -> finish() }
            .setNegativeButton("خیر، ادامه می‌دهم") { dialog, _ -> dialog.dismiss() }
            .setCancelable(true)
            .show()
    }

    override fun onDestroy() {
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
    }
}
