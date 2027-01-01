package site.daberna.online

import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.appcompat.app.AlertDialog
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors

/**
 * Checks for a newer official release.
 * Updates are opened on the official release page; the app does not download
 * or initiate APK installation and therefore needs no REQUEST_INSTALL_PACKAGES permission.
 */
class AppUpdater(private val activity: MainActivity) {
    private val worker = Executors.newSingleThreadExecutor()
    private val prefs = activity.getSharedPreferences("app_updates", Context.MODE_PRIVATE)

    fun start() {
        val lastCheck = prefs.getLong("last_check", 0L)
        val now = System.currentTimeMillis()
        if (now - lastCheck < CHECK_INTERVAL_MS) return
        prefs.edit().putLong("last_check", now).apply()
        checkForUpdate()
    }

    fun onResume() = Unit

    fun destroy() {
        worker.shutdown()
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
                if (latest.isBlank() || compareVersions(latest, current) <= 0) return@execute

                activity.runOnUiThread {
                    if (activity.isFinishing || activity.isDestroyed) return@runOnUiThread
                    AlertDialog.Builder(activity)
                        .setTitle("نسخه جدید دبرنا آماده است")
                        .setMessage("نسخه $latest منتشر شده است. برای دریافت آن، صفحه رسمی انتشار را باز کنید.")
                        .setCancelable(true)
                        .setNegativeButton("بعداً", null)
                        .setPositiveButton("مشاهده نسخه") { _, _ ->
                            runCatching {
                                activity.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(RELEASE_PAGE)))
                            }
                        }
                        .show()
                }
            } catch (_: Exception) {
                // Update checks are best-effort; users can continue using the app offline.
            }
        }
    }

    private fun compareVersions(a: String, b: String): Int {
        val left = a.split(".", "-", "+").map { it.toIntOrNull() ?: 0 }
        val right = b.split(".", "-", "+").map { it.toIntOrNull() ?: 0 }
        for (i in 0 until maxOf(left.size, right.size)) {
            val diff = left.getOrElse(i) { 0 }.compareTo(right.getOrElse(i) { 0 })
            if (diff != 0) return diff
        }
        return 0
    }

    companion object {
        private const val RELEASE_API = "https://api.github.com/repos/220794/daberna-online/releases/latest"
        private const val RELEASE_PAGE = "https://github.com/220794/daberna-online/releases/latest"
        private const val CHECK_INTERVAL_MS = 6 * 60 * 60 * 1000L
    }
}
