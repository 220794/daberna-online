package site.daberna.online

import android.app.DownloadManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.Settings
import androidx.appcompat.app.AlertDialog
import androidx.core.content.FileProvider
import org.json.JSONObject
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors

/**
 * Checks the project's latest signed GitHub release and offers an in-app APK update.
 * Android still requires the user to approve installation in its system installer.
 */
class AppUpdater(private val activity: MainActivity) {
    private val worker = Executors.newSingleThreadExecutor()
    private val prefs = activity.getSharedPreferences("app_updates", Context.MODE_PRIVATE)
    private var receiverRegistered = false

    private val downloadReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != DownloadManager.ACTION_DOWNLOAD_COMPLETE) return
            val id = intent.getLongExtra(DownloadManager.EXTRA_DOWNLOAD_ID, -1L)
            if (id != prefs.getLong("download_id", -2L)) return
            val manager = activity.getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager
            val query = DownloadManager.Query().setFilterById(id)
            manager.query(query).use { cursor ->
                if (!cursor.moveToFirst()) return
                val status = cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS))
                if (status == DownloadManager.STATUS_SUCCESSFUL) {
                    prefs.edit().putBoolean("install_pending", true).apply()
                    installDownloadedApkIfAllowed()
                } else {
                    activity.runOnUiThread {
                        AlertDialog.Builder(activity)
                            .setTitle("دانلود ناموفق بود")
                            .setMessage("دریافت نسخه جدید کامل نشد. لطفاً دوباره تلاش کنید.")
                            .setPositiveButton("باشه", null)
                            .show()
                    }
                }
            }
        }
    }

    fun start() {
        registerReceiver()
        checkForUpdate()
    }

    fun onResume() {
        if (prefs.getBoolean("install_pending", false)) installDownloadedApkIfAllowed()
    }

    fun destroy() {
        if (receiverRegistered) {
            runCatching { activity.unregisterReceiver(downloadReceiver) }
            receiverRegistered = false
        }
        worker.shutdown()
    }

    private fun registerReceiver() {
        if (receiverRegistered) return
        val filter = IntentFilter(DownloadManager.ACTION_DOWNLOAD_COMPLETE)
        if (Build.VERSION.SDK_INT >= 33) {
            activity.registerReceiver(downloadReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("DEPRECATION")
            activity.registerReceiver(downloadReceiver, filter)
        }
        receiverRegistered = true
    }

    private fun checkForUpdate() {
        worker.execute {
            try {
                val connection = (URL(RELEASE_API).openConnection() as HttpURLConnection).apply {
                    connectTimeout = 8000
                    readTimeout = 8000
                    setRequestProperty("Accept", "application/vnd.github+json")
                    setRequestProperty("User-Agent", "Daberna-Android")
                }
                val release = connection.inputStream.bufferedReader().use { JSONObject(it.readText()) }
                connection.disconnect()
                val latest = release.optString("tag_name").removePrefix("android-v").removePrefix("v")
                val current = activity.packageManager.getPackageInfo(activity.packageName, 0).versionName ?: "0"
                val apkUrl = release.optJSONArray("assets")?.let { assets ->
                    (0 until assets.length()).map { assets.getJSONObject(it) }
                        .firstOrNull { it.optString("name") == APK_ASSET }
                        ?.optString("browser_download_url")
                }.orEmpty()
                if (apkUrl.isBlank() || compareVersions(latest, current) <= 0) return@execute
                activity.runOnUiThread {
                    if (activity.isFinishing || activity.isDestroyed) return@runOnUiThread
                    AlertDialog.Builder(activity)
                        .setTitle("نسخه جدید دبرنا آماده است")
                        .setMessage("نسخه $latest منتشر شده. می‌خواهید دانلود و نصبش کنید؟")
                        .setCancelable(true)
                        .setNegativeButton("بعداً", null)
                        .setPositiveButton("به‌روزرسانی") { _, _ -> download(apkUrl, latest) }
                        .show()
                }
            } catch (_: Exception) {
                // Update checks are best-effort; an offline user can continue using the app.
            }
        }
    }

    private fun download(url: String, version: String) {
        try {
            val request = DownloadManager.Request(Uri.parse(url))
                .setTitle("به‌روزرسانی دبرنا")
                .setDescription("در حال دریافت نسخه $version")
                .setMimeType("application/vnd.android.package-archive")
                .setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
                .setDestinationInExternalFilesDir(activity, Environment.DIRECTORY_DOWNLOADS, APK_ASSET)
                .setAllowedOverMetered(true)
                .setAllowedOverRoaming(false)
            val manager = activity.getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager
            val id = manager.enqueue(request)
            prefs.edit().putLong("download_id", id).putBoolean("install_pending", false).apply()
            android.widget.Toast.makeText(activity, "دانلود به‌روزرسانی آغاز شد.", android.widget.Toast.LENGTH_LONG).show()
        } catch (_: Exception) {
            android.widget.Toast.makeText(activity, "شروع دانلود ممکن نشد؛ دوباره تلاش کنید.", android.widget.Toast.LENGTH_LONG).show()
        }
    }

    private fun installDownloadedApkIfAllowed() {
        val file = File(activity.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS), APK_ASSET)
        if (!file.exists()) {
            prefs.edit().putBoolean("install_pending", false).apply()
            return
        }
        if (Build.VERSION.SDK_INT >= 26 && !activity.packageManager.canRequestPackageInstalls()) {
            activity.runOnUiThread {
                AlertDialog.Builder(activity)
                    .setTitle("اجازه نصب به‌روزرسانی")
                    .setMessage("برای نصب نسخه جدید، اجازه نصب برنامه از این منبع را در تنظیمات فعال کنید.")
                    .setNegativeButton("فعلاً نه", null)
                    .setPositiveButton("رفتن به تنظیمات") { _, _ ->
                        activity.startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                            Uri.parse("package:${activity.packageName}")))
                    }
                    .show()
            }
            return
        }
        try {
            val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.fileprovider", file)
            val install = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            activity.startActivity(install)
            prefs.edit().putBoolean("install_pending", false).apply()
        } catch (_: Exception) {
            android.widget.Toast.makeText(activity, "باز کردن نصب‌کننده اندروید ممکن نشد.", android.widget.Toast.LENGTH_LONG).show()
        }
    }

    private fun compareVersions(a: String, b: String): Int {
        val left = a.split(".", "-", "+").map { it.toIntOrNull() ?: 0 }
        val right = b.split(".", "-", "+").map { it.toIntOrNull() ?: 0 }
        for (i in 0 until maxOf(left.size, right.size)) {
            val diff = (left.getOrElse(i) { 0 }).compareTo(right.getOrElse(i) { 0 })
            if (diff != 0) return diff
        }
        return 0
    }

    companion object {
        private const val RELEASE_API = "https://api.github.com/repos/220794/daberna-online/releases/latest"
        private const val APK_ASSET = "Daberna-Online.apk"
    }
}
