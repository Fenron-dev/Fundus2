package dev.fundus.fundus2

import android.Manifest
import android.content.Intent
import android.content.IntentFilter
import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.provider.Settings
import com.ryanheise.audioservice.AudioServiceFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * The activity, with the one channel Android cannot do without.
 *
 * A Fundus library is a folder full of media that other tools also write to,
 * so the app needs to read it as files rather than through a document picker:
 * the scanner walks directories, the reader opens archives by path, and a
 * SAF tree URI is none of those things. On Android 11 and later that means
 * "All files access", which only the system settings can grant.
 *
 * It extends audio_service's activity so a media session can outlive the
 * window: an audiobook that stops the moment the app leaves the screen is
 * not an audiobook.
 *
 * The previous client's activity also carried a channel for opening files in
 * other apps and one for rendering PDF pages. The PDF one is gone for good —
 * pdfium now does that on every platform from one codebase. The old file is
 * kept verbatim under legacy/android/MainActivity.kt.reference.
 */
class MainActivity : AudioServiceFragmentActivity() {
    private var exportRequest: Pair<java.io.File, MethodChannel.Result>? = null
    private var treeResult: MethodChannel.Result? = null
    private var pendingStorageResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            STORAGE_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "exportBackup" -> {
                    val file = call.argument<String>("path")?.let { java.io.File(it) }
                    if (exportRequest != null || file == null || !file.isFile ||
                        !file.canonicalPath.startsWith(cacheDir.canonicalPath + java.io.File.separator) ||
                        file.parentFile?.name?.startsWith("fundus-export-") != true ||
                        !file.name.endsWith(".zip")) {
                        result.error("export", "Sicherung nicht verfügbar.", null)
                    } else {
                        exportRequest = file to result
                        try {
                            startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT)
                                .addCategory(Intent.CATEGORY_OPENABLE)
                                .setType("application/zip")
                                .putExtra(Intent.EXTRA_TITLE, file.name), REQUEST_EXPORT)
                        } catch (_: Exception) {
                            exportRequest = null
                            result.error("picker", "Dateiauswahl nicht verfügbar.", null)
                        }
                    }
                }
                "importTree" -> {
                    if (treeResult != null) {
                        result.error("busy", "Import läuft bereits.", null)
                    } else {
                        treeResult = result
                        try {
                            startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION), REQUEST_TREE)
                        } catch (_: Exception) {
                            treeResult = null
                            result.error("picker", "Ordnerauswahl nicht verfügbar.", null)
                        }
                    }
                }
                "isGranted" -> result.success(hasDirectStorageAccess())
                "request" -> requestDirectStorageAccess(result)
                "storageRoot" -> result.success(
                    Environment.getExternalStorageDirectory().absolutePath,
                )
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            DEVICE_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "name" -> result.success(deviceName())
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "dev.fundus/offline_conditions",
        ).setMethodCallHandler { call, result ->
            if (call.method == "freeBytes") {
                // Free space where the app keeps its own files; a large
                // download asks before it fills the phone.
                try {
                    val path = call.argument<String>("path") ?: filesDir.absolutePath
                    result.success(StatFs(path).availableBytes)
                } catch (_: Exception) {
                    result.success(null)
                }
            } else if (call.method != "read") {
                result.notImplemented()
            } else {
                try {
                    val manager = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
                    val caps = manager.getNetworkCapabilities(manager.activeNetwork)
                    val battery = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
                    val status = battery?.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
                    result.success(mapOf(
                        "wifi" to (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                            !caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) &&
                            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)),
                        "charging" to if (status == null || status == -1) null else
                            (status == BatteryManager.BATTERY_STATUS_CHARGING ||
                                status == BatteryManager.BATTERY_STATUS_FULL),
                    ))
                } catch (_: Exception) {
                    // Unknown conditions are not permission to download.
                    result.success(mapOf("wifi" to null, "charging" to null))
                }
            }
        }
    }

    /**
     * The name the phone already has.
     *
     * A person with two Samsungs has named them; „Android-Gerät" twice in a
     * list of paired devices helps nobody. DEVICE_NAME is what they set, and
     * the model is a duller but still distinguishing fallback.
     */
    private fun deviceName(): String {
        val chosen = Settings.Global.getString(contentResolver, Settings.Global.DEVICE_NAME)
        if (!chosen.isNullOrBlank()) return chosen
        val model = Build.MODEL
        if (model.isNullOrBlank()) return "Android-Gerät"
        val brand = Build.MANUFACTURER
        return if (!brand.isNullOrBlank() && !model.startsWith(brand, ignoreCase = true)) {
            "$brand $model"
        } else {
            model
        }
    }

    private fun hasDirectStorageAccess(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            return Environment.isExternalStorageManager()
        }
        val readGranted =
            checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) ==
                PackageManager.PERMISSION_GRANTED
        val writeGranted =
            Build.VERSION.SDK_INT > Build.VERSION_CODES.Q ||
                checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) ==
                PackageManager.PERMISSION_GRANTED
        return readGranted && writeGranted
    }

    private fun requestDirectStorageAccess(result: MethodChannel.Result) {
        if (hasDirectStorageAccess()) {
            result.success(true)
            return
        }
        if (pendingStorageResult != null) {
            result.error(
                "request_in_progress",
                "Eine Speicherfreigabe wird bereits angefordert.",
                null,
            )
            return
        }
        pendingStorageResult = result
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val appSettings = Intent(
                Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                Uri.parse("package:$packageName"),
            )
            try {
                startActivityForResult(appSettings, REQUEST_MANAGE_STORAGE)
            } catch (_: Exception) {
                // Some builds do not carry the per-app screen; the general
                // one is still better than refusing to ask.
                startActivityForResult(
                    Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION),
                    REQUEST_MANAGE_STORAGE,
                )
            }
            return
        }
        requestPermissions(
            arrayOf(
                Manifest.permission.READ_EXTERNAL_STORAGE,
                Manifest.permission.WRITE_EXTERNAL_STORAGE,
            ),
            REQUEST_LEGACY_STORAGE,
        )
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_EXPORT) {
            val (file, result) = exportRequest ?: return
            val uri = data?.data
            if (resultCode != RESULT_OK || uri == null) {
                exportRequest = null
                result.success(false)
                return
            }
            Thread {
                val ok = try {
                    require(uri.scheme == "content")
                    val output = requireNotNull(contentResolver.openOutputStream(uri, "wt"))
                    val bytes = output.use { sink -> file.inputStream().use { it.copyTo(sink) } }
                    bytes == file.length()
                } catch (_: Exception) { false }
                runOnUiThread {
                    exportRequest = null
                    if (ok) result.success(true)
                    else result.error("export", "Sicherung nicht vollständig geschrieben.", null)
                }
            }.start()
            return
        }
        if (requestCode == REQUEST_TREE) {
            val result = treeResult ?: return
            val uri = data?.data
            if (resultCode != RESULT_OK || uri == null) {
                treeResult = null
                result.success(null)
                return
            }
            Thread {
                val path = try { TreeImport(applicationContext).copy(uri) } catch (_: Exception) { null }
                runOnUiThread {
                    treeResult = null
                    if (path == null) result.error("import", "Ordner konnte nicht kopiert werden.", null)
                    else result.success(path)
                }
            }.start()
        }
        if (requestCode == REQUEST_MANAGE_STORAGE) finishStorageRequest()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQUEST_LEGACY_STORAGE) finishStorageRequest()
    }

    private fun finishStorageRequest() {
        val result = pendingStorageResult ?: return
        pendingStorageResult = null
        result.success(hasDirectStorageAccess())
    }

    companion object {
        private const val STORAGE_CHANNEL = "dev.fundus/android_storage_access"
        private const val DEVICE_CHANNEL = "dev.fundus/device"
        private const val REQUEST_EXPORT = 7304
        private const val REQUEST_TREE = 7303
        private const val REQUEST_MANAGE_STORAGE = 7301
        private const val REQUEST_LEGACY_STORAGE = 7302
    }
}
