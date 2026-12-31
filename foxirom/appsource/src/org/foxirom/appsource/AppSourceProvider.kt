/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

package org.foxirom.appsource

import android.Manifest
import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.ParcelFileDescriptor
import android.util.Log
import com.aurora.gplayapi.android.NativeDeviceProperties
import com.aurora.gplayapi.device.DeviceRegistry
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.security.MessageDigest
import java.util.Properties
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread
import okhttp3.OkHttpClient
import okhttp3.brotli.BrotliInterceptor

/**
 * What the setup wizard uses:
 * - call("find", package name, {source}) returns {id, version, sizes}, or {error}
 * - content://org.foxirom.appsource/<id>/<number of the file> is the file, straight from the internet.
 *   An error during the download is reported at its end, see [ParcelFileDescriptor.checkError].
 * - call("icon", package name, {source}) returns {icon}, or {error}. It is decoded here, where a manipulated picture can't do much.
 */
class AppSourceProvider : ContentProvider() {

    private val found = ConcurrentHashMap<String, RemoteApp>()
    private val nextId = AtomicInteger()

    /** Slow, so only once. */
    private val properties by lazy { NativeDeviceProperties.read(context!!) }
    private val device by lazy { DeviceRegistry.parse("this", properties) }

    /** Google Play offers some apps only for devices which Google knows, like its own emulator. */
    private val officialEmulator by lazy {
        val emulator =
            when (Build.SUPPORTED_ABIS.first()) {
                "arm64-v8a" -> officialEmulator("sdk_gphone64_arm64", "emu64a")
                "x86_64" -> officialEmulator("sdk_gphone64_x86_64", "emu64xa")
                else -> return@lazy null
            }
        val changed = Properties().apply {
            putAll(properties)
            putAll(emulator)
        }
        DeviceRegistry.parse("emulator", changed)
    }

    private val sources by lazy {
        val http = OkHttpClient.Builder()
            .dns(CloudflareFirstDns())
            .addInterceptor(BrotliInterceptor)
            .build()
        Sources(http, { device }, { officialEmulator })
    }

    override fun onCreate() = true

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle? {
        // The permission in the manifest doesn't protect this method
        context!!.enforceCallingPermission(Manifest.permission.INSTALL_PACKAGES, null)
        return when (method) {
            "find" -> find(arg!!, extras!!.getString("source")!!)
            "icon" -> loadIcon(arg!!, extras!!.getString("source")!!)
            else -> null
        }
    }

    private fun find(packageName: String, source: String): Bundle {
        return try {
            val app = sources.find(source, packageName)
            val id = nextId.incrementAndGet().toString()
            found[id] = app
            Log.i(TAG, "$packageName from $source: ${app.version}, ${app.files.size} files")
            Bundle().apply {
                putString("id", id)
                putString("version", app.version)
                putLongArray("sizes", app.files.map { it.size }.toLongArray())
            }
        } catch (e: Exception) {
            // Also unexpected answers, for example if a website changed
            Log.e(TAG, "Can't get $packageName from $source", e)
            Bundle().apply { putString("error", e.message ?: e.toString()) }
        }
    }

    /** Keeps the file for a week. Without internet an older one is better than nothing. */
    private fun loadIcon(packageName: String, source: String): Bundle {
        val file = File(context!!.cacheDir, "icon-${source.substringBefore(':')}-$packageName")
        return try {
            if (System.currentTimeMillis() - file.lastModified() > TimeUnit.DAYS.toMillis(7)) {
                try {
                    downloadIcon(sources.findIcon(source, packageName), file)
                } catch (e: Exception) {
                    if (!file.exists()) throw e
                    Log.w(TAG, "Can't update the icon of $packageName from $source", e)
                }
            }
            val icon = BitmapFactory.decodeFile(file.path)
            if (icon == null) {
                file.delete()
                throw IOException("$source has a broken icon for $packageName")
            }
            Bundle().apply { putParcelable("icon", icon) }
        } catch (e: Exception) {
            Log.w(TAG, "Can't get the icon of $packageName from $source", e)
            Bundle().apply { putString("error", e.message ?: e.toString()) }
        }
    }

    /** Never leaves half of a file. */
    private fun downloadIcon(icon: RemoteFile, file: File) {
        val download = File.createTempFile("icon", null, context!!.cacheDir)
        try {
            download.outputStream().use { sources.download(icon, it) }
            if (!download.renameTo(file)) throw IOException("Can't write $file")
        } finally {
            download.delete()
        }
    }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        val (id, number) = uri.pathSegments.takeIf { it.size == 2 } ?: throw FileNotFoundException("$uri")
        val file = number.toIntOrNull()?.let { found[id]?.files?.getOrNull(it) } ?: throw FileNotFoundException("$uri")
        val (reader, writer) = ParcelFileDescriptor.createReliablePipe()
        thread(name = "download") {
            try {
                ParcelFileDescriptor.AutoCloseOutputStream(writer.dup()).use { sources.download(file, it) }
                writer.close()
            } catch (e: Exception) {
                Log.e(TAG, "Can't download ${file.url}", e)
                writer.closeWithError(e.message ?: e.toString())
            }
        }
        return reader
    }

    // This is not a database
    override fun getType(uri: Uri): String? = null

    override fun query(uri: Uri, columns: Array<String>?, where: String?, values: Array<String>?, order: String?): Cursor? = null

    override fun insert(uri: Uri, values: ContentValues?): Uri? = null

    override fun update(uri: Uri, values: ContentValues?, where: String?, arguments: Array<String>?) = 0

    override fun delete(uri: Uri, where: String?, arguments: Array<String>?) = 0

    companion object {
        private const val TAG = "FoxiAppSource"

        /**
         * From the images system-images;android-35;google_apis_playstore of the Android SDK. The Android version
         * stays our own one. With the build of the Android 17 images, Google Play doesn't offer its phone app for
         * x86_64.
         */
        private fun officialEmulator(product: String, device: String) =
            mapOf(
                "Build.BRAND" to "google",
                "Build.DEVICE" to device,
                "Build.FINGERPRINT" to "google/$product/$device:15/AE3A.240806.036/12592187:user/dev-keys",
                "Build.ID" to "AE3A.240806.036",
                "Build.MANUFACTURER" to "Google",
                "Build.MODEL" to product,
                "Build.PRODUCT" to product,
            )
    }
}
