/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

package org.foxirom.appsource

import com.aurora.gplayapi.PlayClient
import com.aurora.gplayapi.PlayException
import com.aurora.gplayapi.device.DeviceProfile
import com.aurora.gplayapi.engine.OkHttpEngine
import com.aurora.gplayapi.model.AppFile
import com.aurora.gplayapi.model.Restriction
import com.aurora.gplayapi.session.DefaultPlaySessions
import com.google.protobuf.CodedInputStream
import com.google.protobuf.WireFormat
import java.io.IOException
import java.io.OutputStream
import java.security.MessageDigest
import java.util.Locale
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response

/** @property size -1 if unknown. @property sha256 null if the source doesn't tell it. */
class RemoteFile(val url: HttpUrl, val size: Long, val sha256: String?)

/** @property files the base APK is the first one */
class RemoteApp(val version: String, val files: List<RemoteFile>)

/** Google Play has this app, but not for this device. */
private class NotOfferedException(message: String) : IOException(message)

/**
 * Where apps come from. This only finds and downloads files, the setup wizard decides by their signature if
 * they are the right ones.
 *
 * @param fallbackDevice for apps which Google Play doesn't offer for [device], null if there is none
 */
class Sources(private val http: OkHttpClient, device: () -> DeviceProfile, fallbackDevice: () -> DeviceProfile?) {

    private val engine = OkHttpEngine(http)

    /** Without an account: Google gets a description of the device, and an ID which is only kept in memory. */
    private inner class GooglePlay(device: () -> DeviceProfile) {
        val sessions = DefaultPlaySessions(engine, device, Locale::getDefault)
        val client = PlayClient(engine, sessions)
    }

    private val play by lazy { GooglePlay(device) }
    private val fallbackPlay by lazy { fallbackDevice()?.let { GooglePlay { it } } }

    /** @param source its name, for GitHub also where: see [findOnGithub] */
    fun find(source: String, packageName: String): RemoteApp =
        when (source.substringBefore(':')) {
            "google" -> if (packageName == PLAY_STORE) findPlayStore() else findOnGooglePlay(packageName)
            "fdroid" -> findOnFdroid(FDROID, packageName)
            "izzyondroid" -> findOnFdroid(IZZYONDROID, packageName)
            "github" -> findOnGithub(source.substringAfter(':'))
            "microg" -> findInMicrogRepository(packageName)
            "cleanapk" -> findOnCleanApk(packageName)
            else -> throw IOException("Unknown source $source")
        }

    fun findIcon(source: String, packageName: String): RemoteFile =
        when (source.substringBefore(':')) {
            "google" ->
                // It has no page on Google Play
                if (packageName == PLAY_STORE) RemoteFile(PLAY_STORE_ICON.toHttpUrl(), -1, null)
                else findIconOnGooglePlay(packageName)
            "fdroid" -> findIconOnPage("$FDROID/en/packages/$packageName/".toHttpUrl())
            "izzyondroid" -> findIconOnPage("$IZZYONDROID/index/apk/$packageName".toHttpUrl())
            "github" -> findIconOnGithub(packageName)
            "microg" -> findIconInMicrogRepository(packageName)
            "cleanapk" -> throw IOException("CleanAPK is only for downloads")
            else -> throw IOException("Unknown source $source")
        }

    fun download(file: RemoteFile, output: OutputStream) {
        val digest = MessageDigest.getInstance("SHA-256")
        var size = 0L
        get(file.url).use { response ->
            response.body.byteStream().use { input ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    digest.update(buffer, 0, count)
                    output.write(buffer, 0, count)
                    size += count
                }
            }
        }
        if (file.size >= 0 && size != file.size) {
            throw IOException("Got $size instead of ${file.size} bytes from ${file.url.host}")
        }
        val sha256 = digest.digest().joinToString("") { "%02x".format(it) }
        if (file.sha256 != null && sha256 != file.sha256) {
            throw IOException("The file from ${file.url.host} is damaged: $sha256 instead of ${file.sha256}")
        }
    }

    private fun findOnGooglePlay(packageName: String): RemoteApp =
        try {
            findOnGooglePlay(play, packageName)
        } catch (e: NotOfferedException) {
            findOnGooglePlay(fallbackPlay ?: throw e, packageName)
        }

    private fun findOnGooglePlay(play: GooglePlay, packageName: String): RemoteApp = runBlocking {
        try {
            val app = play.client.apps.details(packageName)
            if (app.restriction != Restriction.AVAILABLE) {
                throw NotOfferedException("Google Play doesn't offer $packageName for this device: ${app.restriction} ${app.restrictionCode}")
            }
            val libraries = app.dependencies.libraries
            if (libraries.isNotEmpty()) {
                throw IOException("$packageName needs other packages first, that isn't supported yet: $libraries")
            }
            RemoteApp(app.versionName, findFiles(play, app.packageName, app.versionCode, app.offerType))
        } catch (e: PlayException) {
            throw IOException("Google Play: $e", e)
        }
    }

    /** Google Play has no page for the Play Store. It asks this for its own updates, and gets only a number. */
    private fun findPlayStore(): RemoteApp = runBlocking {
        try {
            val request = Request.Builder().url("https://play.googleapis.com/fdfe/selfUpdate")
            PlayHeaders.get(play.sessions.session()).forEach { (name, value) -> request.header(name, value) }
            val answer = execute(request.build()).use { it.body.bytes() }
            val version =
                answer.protobufField(1)?.protobufField(39)?.protobufNumber(2)
                    ?: throw IOException("Google doesn't offer the Play Store for this device")
            RemoteApp("$version", findFiles(play, PLAY_STORE, version, offerType = 1))
        } catch (e: PlayException) {
            throw IOException("Google Play: $e", e)
        }
    }

    private suspend fun findFiles(play: GooglePlay, packageName: String, version: Long, offerType: Int): List<RemoteFile> {
        val files = play.client.delivery.resolve(packageName, version, offerType)
        val apks = files.filter { it.type == AppFile.Type.BASE || it.type == AppFile.Type.SPLIT }
        if (apks.count { it.type == AppFile.Type.BASE } != 1) {
            throw IOException("Google Play has no complete $packageName: ${files.map { it.name }}")
        }
        return apks.sortedBy { it.type != AppFile.Type.BASE }
            .map { RemoteFile(it.url.toHttpUrl(), it.size, it.sha256.ifEmpty { null }) }
    }

    /** For an answer which gplayapi doesn't know: the message in the field [number], null if it isn't there. */
    private fun ByteArray.protobufField(number: Int): ByteArray? =
        findProtobuf(number, WireFormat.WIRETYPE_LENGTH_DELIMITED) { it.readByteArray() }

    private fun ByteArray.protobufNumber(number: Int): Long? =
        findProtobuf(number, WireFormat.WIRETYPE_VARINT) { it.readInt64() }

    private fun <T> ByteArray.findProtobuf(number: Int, type: Int, read: (CodedInputStream) -> T): T? {
        val input = CodedInputStream.newInstance(this)
        while (true) {
            val tag = input.readTag()
            if (tag == 0) return null
            if (WireFormat.getTagFieldNumber(tag) == number && WireFormat.getTagWireType(tag) == type) return read(input)
            input.skipField(tag)
        }
    }

    private fun findIconOnGooglePlay(packageName: String): RemoteFile = runBlocking {
        try {
            val url = play.client.apps.details(packageName).iconArtwork.url
            // The part after "=" is the size
            RemoteFile("${url.substringBefore('=')}=s$ICON_SIZE".toHttpUrl().newBuilder().scheme("https").build(), -1, null)
        } catch (e: PlayException) {
            throw IOException("Google Play: $e", e)
        }
    }

    /** The small API of F-Droid and IzzyOnDroid doesn't tell the icon, the website does. */
    private fun findIconOnPage(page: HttpUrl): RemoteFile {
        val icon = get(page).use { ICON_ON_PAGE.find(it.body.string()) } ?: throw IOException("$page has no icon")
        // IzzyOnDroid only has the path
        val url = page.resolve(icon.groupValues[1])
        if (url == null || !url.isHttps || url.host != page.host) {
            throw IOException("$page has a strange icon: ${icon.groupValues[1]}")
        }
        return RemoteFile(url, -1, null)
    }

    private fun findIconInMicrogRepository(packageName: String): RemoteFile {
        val icon =
            getMicrogApp(packageName)["metadata"]!!.jsonObject["icon"]?.jsonObject?.get("en-US")?.jsonObject
                ?: throw IOException("microG's repository has no icon for $packageName")
        return RemoteFile("$MICROG_REPOSITORY${icon["name"].text()}".toHttpUrl(), icon["size"].long(), icon["sha256"].text())
    }

    private fun getMicrogApp(packageName: String): JsonObject =
        getJson("$MICROG_REPOSITORY/index-v2.json".toHttpUrl())["packages"]!!.jsonObject[packageName]?.jsonObject
            ?: throw IOException("microG's repository doesn't have $packageName")

    /** One small request for each app: the complete index of F-Droid has 80 MB. IzzyOnDroid has the same API. */
    private fun findOnFdroid(server: String, packageName: String): RemoteApp {
        val app = getJson("$server/api/v1/packages".toHttpUrl().newBuilder().addPathSegment(packageName).build())
        val code = app["suggestedVersionCode"].long()
        val version = app["packages"]!!.jsonArray.map { it.jsonObject }.find { it["versionCode"].long() == code }
        val url = "$server/repo".toHttpUrl().newBuilder().addPathSegment("${packageName}_$code.apk").build()
        return RemoteApp(version?.get("versionName").text() ?: "$code", listOf(RemoteFile(url, getSize(url), null)))
    }

    /**
     * GitHub only answers 60 of these requests per hour for each address of the internet.
     *
     * @param where owner/repository@tag, for the newest release with a tag which starts like this
     */
    private fun findOnGithub(where: String): RemoteApp {
        val (repository, tag) = where.split('@')
        val url = "https://api.github.com/repos/$repository/releases?per_page=10".toHttpUrl()
        val releases = get(url).use { Json.parseToJsonElement(it.body.string()).jsonArray.map { it.jsonObject } }
        return releases.filter { it["tag_name"].text().orEmpty().startsWith(tag) }
            .sortedByDescending { it["published_at"].text() }
            .firstNotNullOfOrNull { release ->
                val apk =
                    release["assets"]!!.jsonArray.map { it.jsonObject }
                        .singleOrNull { it["name"].text().orEmpty().endsWith(".apk") }
                        ?: return@firstNotNullOfOrNull null
                val file =
                    RemoteFile(
                        apk["browser_download_url"].text()!!.toHttpUrl(),
                        apk["size"].long(),
                        // Old files have none
                        apk["digest"].text()?.takeIf { it.startsWith("sha256:") }?.removePrefix("sha256:"),
                    )
                RemoteApp(release["tag_name"].text()!!, listOf(file))
            } ?: throw IOException("$repository has no release $tag with one APK")
    }

    /** Releases have no icon, but the source code does. Projects sometimes convert their pictures, so this tries both formats. */
    private fun findIconOnGithub(packageName: String): RemoteFile {
        val icon = GITHUB_ICONS[packageName] ?: throw IOException("We don't know where $packageName has its icon")
        var error: IOException? = null
        for (format in listOf("png", "webp")) {
            val url = "$icon.$format".toHttpUrl()
            try {
                // Only asks if it exists
                execute(Request.Builder().url(url).head().build()).close()
                return RemoteFile(url, -1, null)
            } catch (e: IOException) {
                error?.let(e::addSuppressed)
                error = e
            }
        }
        throw error!!
    }

    private fun findInMicrogRepository(packageName: String): RemoteApp {
        val newest =
            getMicrogApp(packageName)["versions"]!!.jsonObject.values.map { it.jsonObject }
                .maxBy { it["manifest"]!!.jsonObject["versionCode"].long() }
        val file = newest["file"]!!.jsonObject
        return RemoteApp(
            newest["manifest"]!!.jsonObject["versionName"].text().orEmpty(),
            listOf(
                RemoteFile(
                    "$MICROG_REPOSITORY${file["name"].text()}".toHttpUrl(),
                    file["size"].long(),
                    file["sha256"].text(),
                )
            ),
        )
    }

    private fun findOnCleanApk(packageName: String): RemoteApp {
        val found = cleanApk("search", "keyword" to packageName, "by" to "package_name", "nres" to "5")
        val app =
            found["apps"]!!.jsonArray.map { it.jsonObject }.find { it["package_name"].text() == packageName }
                ?: throw IOException("CleanAPK doesn't have $packageName")
        val id = app["_id"].text()!!
        val version = cleanApk("app_detail", "id" to id)["app"]!!.jsonObject["latest_version_number"].text()
        val link = cleanApk("download", "app_id" to id)["download_data"]!!.jsonObject["download_link"].text()!!
        val url = link.toHttpUrl()
        if (!url.isHttps) throw IOException("CleanAPK wants an unsafe download: $url")
        return RemoteApp(version.orEmpty(), listOf(RemoteFile(url, getSize(url), null)))
    }

    private fun cleanApk(action: String, vararg parameters: Pair<String, String>): JsonObject {
        val url = "https://api.cleanapk.org/v2/apps".toHttpUrl().newBuilder().addQueryParameter("action", action)
        parameters.forEach { (name, value) -> url.addQueryParameter(name, value) }
        return getJson(url.build())
    }

    private fun getJson(url: HttpUrl): JsonObject =
        get(url).use { Json.parseToJsonElement(it.body.string()).jsonObject }

    private fun getSize(url: HttpUrl): Long =
        execute(Request.Builder().url(url).head().build()).use { it.header("Content-Length")?.toLongOrNull() ?: -1 }

    private fun get(url: HttpUrl): Response = execute(Request.Builder().url(url).build())

    private fun execute(request: Request): Response {
        val response = http.newCall(request).execute()
        if (!response.isSuccessful) {
            response.close()
            throw IOException("${request.url.host} answered ${response.code} for ${request.url.encodedPath}")
        }
        return response
    }

    private fun JsonElement?.text(): String? = this?.jsonPrimitive?.contentOrNull

    private fun JsonElement?.long(): Long = this!!.jsonPrimitive.long

    companion object {
        private const val PLAY_STORE = "com.android.vending"
        private const val PLAY_STORE_ICON = "https://www.gstatic.com/images/branding/product/2x/play_prism_96dp.png"
        private const val FDROID = "https://f-droid.org"
        private const val IZZYONDROID = "https://apt.izzysoft.de/fdroid"
        private const val LAWNCHAIR_FILES = "https://raw.githubusercontent.com/LawnchairLauncher/lawnchair/HEAD"
        /** Without .png or .webp, see [findIconOnGithub] */
        private val GITHUB_ICONS =
            mapOf(
                "app.lawnchair" to "$LAWNCHAIR_FILES/res/mipmap-xxxhdpi/ic_launcher_home_round",
                "app.lawnchair.nightly" to "$LAWNCHAIR_FILES/nightly/res/mipmap-xxxhdpi/ic_launcher_home_round",
            )
        private const val MICROG_REPOSITORY = "https://microg.org/fdroid/repo"
        private const val ICON_SIZE = 192
        private val ICON_ON_PAGE = Regex("""property="og:image" content="([^"]+)"""")
    }
}
