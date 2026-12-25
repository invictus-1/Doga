// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

package io.github.invictus1.doga

import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.os.Build
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.net.HttpURLConnection
import java.net.URL

/**
 * Quiet daily update check, as on Windows (src/update.rs): a few seconds after launch, at most
 * once every 24 hours, ask GitHub for the latest release. If it is newer and has an APK, the UI
 * shows "Update to x.y.z". Nothing is downloaded until the user taps it. Then: download the APK,
 * make sure it is Dōga signed with the same key as this install, and hand it to Android's
 * installer, which asks the user to confirm.
 *
 * The only network traffic is these HTTPS requests to GitHub. "Updates: Never" in Settings
 * ("updates": false in settings.json) turns the daily check off; "Check now" still works.
 */
/** Why an update stopped: words for the screen, and the word (and GitHub's answer) the problem log takes. */
private class Stop(text: String, val problem: String, val answer: Int? = null) : Exception(text)

class Updater(private val activity: Activity, private val data: File) {
    private val feed = "https://api.github.com/repos/invictus-1/Doga/releases?per_page=10"
    private val downloads = "https://github.com/invictus-1/Doga/releases/download/"
    private val debug = activity.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0
    private val state = File(data, "update.json")
    // the random part keeps other apps from sending it: before Android 13 any app could, and Dōga
    // opens the screen that comes with it
    private val action = "${activity.packageName}.UPDATE_STATUS.${java.util.UUID.randomUUID()}"
    private var resumed = false
    private var confirm: Intent? = null

    /** Android only lets an app on screen open the installer's question, so it waits for that. */
    fun resumed(yes: Boolean) {
        resumed = yes
        if (yes) confirm?.let { confirm = null; ask(it) }
    }

    private fun ask(i: Intent) = try { activity.startActivity(i) } catch (e: Exception) {
        busy = false
        problem("update-install")
        notify("error", e.message ?: tr("not installed"))
    }

    @Volatile private var busy = false

    // Debug builds only: `am start ... --es doga-update-feed http://127.0.0.1:8765/latest.json`
    // (with `adb reverse`) tests the whole flow against a local copy of a release.
    private var testFeed: String? = null
    fun testIntent(intent: Intent?) {
        if (debug) intent?.getStringExtra("doga-update-feed")?.let { testFeed = it }
    }

    private val current: String = packageInfo(activity.packageName, 0)?.versionName ?: "0"

    /** At launch: say what is already known at once, ask GitHub if the last answer is a day old. */
    fun daily() {
        if (settings().contains("\"updates\":false")) return
        // debug builds are signed with another key: no update could install over them anyway
        if (debug && testFeed == null) return
        thread {
            Thread.sleep(2500) // the UI script is up by then
            val saved = saved()
            val known = saved.optString("latest")
            if (newer(known, current) && saved.optString("apk").isNotEmpty()) notify("available", known)
            if (kotlin.math.abs(System.currentTimeMillis() / 1000 - saved.optLong("checked")) < 24 * 3600 && testFeed == null) return@thread
            check(quiet = true)
        }
    }

    /** "Check now" in Settings. */
    fun now() = thread { check(quiet = false) }

    private fun check(quiet: Boolean) {
        try {
            val text = get(testFeed ?: feed).decodeToString().trim()
            val list = if (text.startsWith("[")) JSONArray(text) else JSONArray().put(JSONObject(text))
            // the newest release with an APK: one without is for Windows only
            var version = ""
            var apk = ""
            for (n in 0 until list.length()) {
                val release = list.getJSONObject(n)
                if (release.optBoolean("draft") || release.optBoolean("prerelease")) continue
                val tag = release.getString("tag_name").removePrefix("v")
                val assets = release.optJSONArray("assets")
                for (i in 0 until (assets?.length() ?: 0)) {
                    val a = assets!!.getJSONObject(i)
                    val name = a.optString("name")
                    val url = a.optString("browser_download_url")
                    if (name.startsWith("Doga") && name.endsWith(".apk") && allowed(url) && newer(tag, version.ifEmpty { "0" })) {
                        version = tag
                        apk = url
                    }
                }
            }
            val save = JSONObject().put("checked", System.currentTimeMillis() / 1000).put("latest", version).put("apk", apk)
            try {
                data.mkdirs()
                state.writeText(save.toString())
            } catch (_: java.io.IOException) {
                problem("save") // it asks again next time
            }
            when {
                newer(version, current) && apk.isNotEmpty() -> notify("available", version)
                !quiet -> notify("current", current)
            }
        } catch (e: Exception) {
            problem(e, if (e is org.json.JSONException) "update-answer" else "update-reach")
            if (!quiet) notify("error", e.message ?: e.javaClass.simpleName)
        }
    }

    /** The user tapped "Update to x.y.z". */
    fun install() {
        if (busy) return
        val saved = saved()
        val version = saved.optString("latest")
        val url = saved.optString("apk")
        if (url.isEmpty() || !allowed(url)) { notify("error", tr("no update to install")); return }
        busy = true
        thread {
            val apk = File(activity.cacheDir, "Doga.apk")
            try {
                download(url, apk) { pct -> notify("downloading", version, pct.toString()) }
                notify("verifying", version)
                verify(apk, version)
                // the installer replaces this process: what is playing is saved first
                Native.cmd("script-message-to", "doga", "doga-save")
                Thread.sleep(300)
                commit(apk)
            } catch (e: Exception) {
                problem(e, "update-reach")
                busy = false
                notify("error", e.message ?: e.javaClass.simpleName)
            } finally {
                apk.delete() // Android's installer has its own copy
                File(apk.path + ".part").delete()
            }
        }
    }

    // Only Dōga's own release downloads (and a local test feed in debug builds).
    private fun allowed(url: String) = url.startsWith(downloads) || (debug && testFeed != null && url.startsWith("http://127.0.0.1:"))

    /** Dōga, the version GitHub named, signed by the key this install was signed with. */
    private fun verify(apk: File, version: String) {
        val flags = PackageManager.GET_SIGNING_CERTIFICATES
        val theirs = archiveInfo(apk.path, flags) ?: throw Stop(tr("the download is not an APK"), "update-refused")
        if (theirs.packageName != activity.packageName) throw Stop(tr("the download is not Dōga"), "update-refused")
        if (theirs.versionName != version) throw Stop(fill("the download is version {version}, not {wanted}", "version" to theirs.versionName, "wanted" to version), "update-refused")
        val mine = packageInfo(activity.packageName, flags)?.signingInfo ?: throw Stop(tr("can't read this install's signature"), "update-refused")
        val got = theirs.signingInfo ?: throw Stop(tr("the download is not signed"), "update-refused")
        fun certs(s: android.content.pm.SigningInfo) = s.apkContentsSigners.map { it.toByteArray().toList() }.toSet()
        if (certs(got) != certs(mine)) throw Stop(tr("the download is not signed with Dōga's key"), "update-refused")
    }

    private fun commit(apk: File) {
        val installer = activity.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
        params.setAppPackageName(activity.packageName)
        val id = try { installer.createSession(params) } catch (e: Exception) { throw Stop(e.message ?: e.javaClass.simpleName, "update-install") }
        try {
            installer.openSession(id).use { s ->
                s.openWrite("doga.apk", 0, apk.length()).use { out ->
                    apk.inputStream().use { it.copyTo(out) }
                    s.fsync(out)
                }
                val status = Intent(action).setPackage(activity.packageName)
                val mutable = if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0
                val pending = PendingIntent.getBroadcast(activity, id, status, PendingIntent.FLAG_UPDATE_CURRENT or mutable)
                s.commit(pending.intentSender)
            }
        } catch (e: Exception) {
            try { installer.abandonSession(id) } catch (_: Exception) {}
            throw Stop(e.message ?: e.javaClass.simpleName, "update-install")
        }
    }

    /** Android's answer: ask the user to confirm, or say why it did not install. */
    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context, intent: Intent) {
            when (intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
                PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                    @Suppress("DEPRECATION")
                    val question = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                        else intent.getParcelableExtra(Intent.EXTRA_INTENT)
                    if (question != null) { if (resumed) ask(question) else confirm = question }
                }
                PackageInstaller.STATUS_SUCCESS -> busy = false
                else -> {
                    busy = false
                    val why = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)
                    val cancelled = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, 0) == PackageInstaller.STATUS_FAILURE_ABORTED
                    if (!cancelled) problem("update-install")
                    notify("error", if (cancelled) tr("cancelled||the update, by the user") else (why ?: tr("not installed")))
                }
            }
        }
    }

    fun register() = activity.registerReceiver(receiver, IntentFilter(action), Context.RECEIVER_NOT_EXPORTED)
    fun unregister() = try { activity.unregisterReceiver(receiver) } catch (_: Exception) {}

    private fun notify(vararg args: String) = Native.cmd("script-message-to", "doga", "doga-update", *args)

    /** For the problem log (src/trouble.rs): one of its fixed words, never an error's text. */
    private fun problem(word: String, answer: Int? = null) =
        Native.cmd(*listOfNotNull("script-message-to", "main", "doga-problem", word, answer?.toString()).toTypedArray())
    private fun problem(e: Exception, other: String) = if (e is Stop) problem(e.problem, e.answer) else problem(other)

    private fun settings(): String = try {
        File(data, "settings.json").readText().replace(" ", "")
    } catch (_: Exception) { "" }

    private fun saved(): JSONObject = try { JSONObject(state.readText()) } catch (_: Exception) { JSONObject() }

    private fun connect(url: String): HttpURLConnection = (URL(url).openConnection() as HttpURLConnection).apply {
        connectTimeout = 10_000
        readTimeout = 20_000
        setRequestProperty("User-Agent", "Doga-Android")
        setRequestProperty("Accept", "application/vnd.github+json")
        instanceFollowRedirects = true
    }

    private fun get(url: String): ByteArray {
        val c = connect(url)
        try {
            if (c.responseCode != 200) throw Stop(fill("GitHub answered {code}", "code" to c.responseCode), "update-answer", c.responseCode)
            return c.inputStream.use { it.readBytes() }
        } finally { c.disconnect() }
    }

    private fun download(url: String, to: File, progress: (Int) -> Unit) {
        val c = connect(url)
        try {
            if (c.responseCode != 200) throw Stop(fill("download failed ({why})", "why" to c.responseCode), "update-answer", c.responseCode)
            val total = c.contentLengthLong
            var got = 0L
            var shown = -1
            val part = File(to.path + ".part")
            c.inputStream.use { input ->
                val file = try { part.outputStream() } catch (e: java.io.IOException) { throw Stop(tr("can't save the download"), "update-disk") }
                file.use { out ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        try { out.write(buf, 0, n) } catch (e: java.io.IOException) { throw Stop(tr("can't save the download"), "update-disk") }
                        got += n
                        val pct = if (total > 0) (got * 100 / total).toInt() else 0
                        if (pct != shown) { shown = pct; progress(pct) }
                    }
                }
            }
            if (total > 0 && got != total) throw Exception(tr("download interrupted"))
            if (!part.renameTo(to)) throw Stop(tr("can't save the download"), "update-disk")
        } finally { c.disconnect() }
    }

    private fun packageInfo(name: String, flags: Int): PackageInfo? = try {
        if (Build.VERSION.SDK_INT >= 33) activity.packageManager.getPackageInfo(name, PackageManager.PackageInfoFlags.of(flags.toLong()))
        else @Suppress("DEPRECATION") activity.packageManager.getPackageInfo(name, flags)
    } catch (_: Exception) { null }

    private fun archiveInfo(path: String, flags: Int): PackageInfo? =
        if (Build.VERSION.SDK_INT >= 33) activity.packageManager.getPackageArchiveInfo(path, PackageManager.PackageInfoFlags.of(flags.toLong()))
        else @Suppress("DEPRECATION") activity.packageManager.getPackageArchiveInfo(path, flags)

    private fun thread(body: () -> Unit) = Thread(body, "doga-update").apply { isDaemon = true }.start()

    companion object {
        /** "0.7.10" > "0.7.9": compared number by number. */
        fun newer(a: String, b: String): Boolean {
            if (a.isEmpty()) return false
            val x = a.split('.').map { it.toIntOrNull() ?: 0 }
            val y = b.split('.').map { it.toIntOrNull() ?: 0 }
            for (i in 0 until maxOf(x.size, y.size)) {
                val d = x.getOrElse(i) { 0 } - y.getOrElse(i) { 0 }
                if (d != 0) return d > 0
            }
            return false
        }
    }
}
