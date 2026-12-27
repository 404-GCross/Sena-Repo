package com.github.senarepo

import android.content.Intent
import android.content.pm.PackageInfo
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.provider.Settings
import android.os.Build
import android.os.StatFs
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity: FlutterActivity() {

    @Suppress("DEPRECATION")
    private fun version(info: PackageInfo): Long =
        if (Build.VERSION.SDK_INT >= 28) info.longVersionCode else info.versionCode.toLong()

    @Suppress("DEPRECATION")
    private fun installedCode() = version(packageManager.getPackageInfo(packageName, 0))

    @Suppress("DEPRECATION")
    private fun installUpdate(file: File, target: Long): Boolean {
        val root = File(filesDir, "client-updates").canonicalFile
        require(file.canonicalFile.parentFile?.parentFile == root && file.name.endsWith(".apk"))
        val info = requireNotNull(packageManager.getPackageArchiveInfo(file.absolutePath, 0))
        require(info.packageName == packageName && version(info) == target && target > installedCode())
        if (Build.VERSION.SDK_INT >= 26 && !packageManager.canRequestPackageInstalls()) {
            startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName")))
            return false
        }
        val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
        startActivity(Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            flags = Intent.FLAG_GRANT_READ_URI_PERMISSION
        })
        return true
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // APK installer channel
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.github.senarepo/installer")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "installedCode" -> result.success(installedCode())
                    "isWifi" -> {
                        val manager = getSystemService(CONNECTIVITY_SERVICE) as ConnectivityManager
                        val network = manager.getNetworkCapabilities(manager.activeNetwork)
                        result.success(network?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true)
                    }
                    "installUpdate" -> try {
                        val file = File(requireNotNull(call.argument<String>("filePath")))
                        val code = requireNotNull(call.argument<Number>("versionCode")).toLong()
                        result.success(installUpdate(file, code))
                    } catch (_: Exception) {
                        result.error("UPDATE_ERROR", "无法打开更新包，请核对应用和版本", null)
                    }
                    "installApk" -> {
                        val filePath = call.argument<String>("filePath")!!
                        try {
                            val file = File(filePath)
                            val uri = FileProvider.getUriForFile(
                                this@MainActivity,
                                "${applicationContext.packageName}.fileprovider",
                                file
                            )
                            val intent = Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(uri, "application/vnd.android.package-archive")
                                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION
                            }
                            startActivity(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("INSTALL_ERROR", e.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        // Foreground service channel for background downloads
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.github.senarepo/foreground")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> {
                        val intent = Intent(this@MainActivity, DownloadForegroundService::class.java)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startForegroundService(intent)
                        } else {
                            startService(intent)
                        }
                        result.success(true)
                    }
                    "stop" -> {
                        stopService(Intent(this@MainActivity, DownloadForegroundService::class.java))
                        result.success(true)
                    }
                    "isRunning" -> {
                        result.success(DownloadForegroundService.isRunning)
                    }
                    else -> result.notImplemented()
                }
            }

        // Storage channel for pre-download free-space checks
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.github.senarepo/storage")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "freeBytes" -> {
                        val path = call.argument<String>("path")
                        if (path.isNullOrBlank()) {
                            result.error("STORAGE_ERROR", "empty path", null)
                        } else {
                            try {
                                result.success(StatFs(path).availableBytes)
                            } catch (e: Exception) {
                                result.error("STORAGE_ERROR", e.message, null)
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }
}
