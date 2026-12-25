// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

package io.github.invictus1.doga

import android.Manifest
import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.storage.StorageManager
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.view.Choreographer
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.VelocityTracker
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.widget.OverScroller
import android.window.OnBackInvokedDispatcher
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.concurrent.Executors
import kotlin.math.abs

/**
 * The whole app is one SurfaceView: mpv draws the video and Dōga's UI (the same UI script as
 * on Windows) into it. This activity only does what needs Android: the Surface, touch, the
 * file picker, permissions and the activity lifecycle.
 */
class MainActivity : Activity(), SurfaceHolder.Callback {
    private lateinit var view: SurfaceView
    private val main = Handler(Looper.getMainLooper())
    private var started = false
    private var updater: Updater? = null
    private var media: Media? = null
    // asking another app for a file can take as long as its download: never on the main thread
    private val files = Executors.newSingleThreadExecutor()

    companion object {
        /** The engine outlives an activity, so its messages go to whichever one is there now. */
        @Volatile private var current: MainActivity? = null
        private var running = false
    }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        testOrientation(intent)
        view = SurfaceView(this)
        setContentView(view)
        immersive()
        view.holder.addCallback(this)
        view.setOnTouchListener { _, e -> touch(e); true }

        val ui = unpackUi()
        val data = File(filesDir, "data")
        val err = Native.start(applicationContext, ui.path, data.path, resources.displayMetrics.density, state == null && intent?.action == Intent.ACTION_VIEW, language())
        if (err != null) {
            android.widget.Toast.makeText(this, fill("Dōga could not start: {why}", "why" to err), android.widget.Toast.LENGTH_LONG).show()
            finish()
            return
        }
        started = true
        phoneLanguage = language()
        current = this
        // Back goes to the UI script first: it closes what is open, or says "back" to leave.
        // (Android 16+ no longer calls onBackPressed for apps that target it; before 13 there is
        // nothing else.)
        if (Build.VERSION.SDK_INT >= 33) {
            onBackInvokedDispatcher.registerOnBackInvokedCallback(OnBackInvokedDispatcher.PRIORITY_DEFAULT) { back() }
        }
        updater = Updater(this, data).also { it.testIntent(intent); it.register(); it.daily() }
        media = Media(this).also { it.foreground(true) }
        // an activity Android made anew (another font size, say) finds its video still playing; and if Android
        // had ended Dōga, that video may not be the last one any more (the start screen offers that)
        if (state == null) openIntent(intent)
        if (running) tellLanguage() // it may have changed while no screen was there
        else {
            running = true
            val ui = main
            Thread({
                while (true) {
                    val ev = Native.nextEvent() ?: break
                    ui.post { current?.onCoreEvent(ev) }
                }
                running = false
            }, "doga-java-events").start()
        }
    }

    /** The phone's language ("de"); the UI script speaks it unless another is chosen in Settings. */
    private fun language(): String = resources.configuration.locales[0].language
    private fun tellLanguage() = Native.cmd("script-message-to", "doga", "doga-syslang", language())
    private var phoneLanguage = ""

    override fun onConfigurationChanged(newConfig: android.content.res.Configuration) {
        super.onConfigurationChanged(newConfig)
        if (started && language() != phoneLanguage) tellLanguage()
        phoneLanguage = language()
    }

    private fun back() = Native.cmd("script-message-to", "doga", "doga-back")

    @android.annotation.SuppressLint("GestureBackNavigation") // 13 and newer: registered in onCreate
    @Deprecated("Android 12 and older")
    override fun onBackPressed() = back()

    /** Start another app's screen, if the phone has one for this. */
    private fun launch(i: Intent, request: Int? = null) {
        try {
            @Suppress("DEPRECATION")
            if (request == null) startActivity(i) else startActivityForResult(i, request)
        } catch (_: Exception) {
            android.widget.Toast.makeText(this, tr("This phone has no app for that"), android.widget.Toast.LENGTH_LONG).show()
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        testOrientation(intent)
        updater?.testIntent(intent)
        // "Open with Dōga" while it is already open: play it in this window
        openIntent(intent)
    }

    // Debug builds only: `am start ... --es doga-orientation portrait|landscape|auto` turns the
    // app without touching the phone's own rotation settings (for testing both layouts).
    private fun testOrientation(intent: Intent?) {
        if (applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE == 0) return
        requestedOrientation = when (intent?.getStringExtra("doga-orientation") ?: return) {
            "portrait" -> ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
            "landscape" -> ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE
            else -> ActivityInfo.SCREEN_ORIENTATION_FULL_USER
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) immersive()
    }

    override fun onDestroy() {
        updater?.unregister()
        media?.release()
        files.shutdown()
        if (current === this) current = null
        super.onDestroy()
    }

    override fun onStart() {
        super.onStart()
        media?.foreground(true)
    }

    override fun onResume() {
        super.onResume()
        updater?.resumed(true)
        if (started) { // back from Android's settings: file access may have changed
            tellFiles()
            tellVideos()
        }
    }

    override fun onPause() {
        super.onPause()
        updater?.resumed(false)
    }

    override fun onStop() {
        super.onStop()
        // nobody is watching: pause. Android may end the app any time from here on, so
        // "doga-away" also saves the position.
        if (started) {
            Native.cmd("set", "pause", "yes")
            Native.cmd("script-message-to", "doga", "doga-away")
        }
        media?.foreground(false)
    }

    private fun onCoreEvent(ev: String) {
        when {
            ev == "open" -> pickFiles()
            ev == "back" -> moveTaskToBack(true)
            ev == "quit" -> finishAndRemoveTask()
            ev == "update-check" -> updater?.now()
            ev == "update-install" -> updater?.install()
            ev == "files-query" -> tellFiles()
            ev == "lib-query" -> tellVideos()
            ev == "lib-ask" -> askVideos()
            ev == "scroll-end" -> fling.forceFinished(true)
            ev == "files-access" -> openFilesAccess()
            ev.startsWith("playing ") -> ev.split(" ", limit = 3).let {
                // the screen stays on while a video plays, not on the start screen or on pause
                val on = WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
                if (it[1] == "yes") window.addFlags(on) else window.clearFlags(on)
                media?.playing(it[1] == "yes", it.getOrElse(2) { "" })
            }
            // the report of the Problems page: fixed words and numbers
            ev.startsWith("copy ") -> getSystemService(ClipboardManager::class.java)
                .setPrimaryClip(ClipData.newPlainText("Dōga", ev.substring(5)))
            ev.startsWith("url ") -> launch(Intent(Intent.ACTION_VIEW, Uri.parse(ev.substring(4))))
        }
    }

    // Fullscreen: the bars come back with a swipe from the edge and leave again by themselves.
    private fun immersive() {
        if (Build.VERSION.SDK_INT < 30) {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY or View.SYSTEM_UI_FLAG_FULLSCREEN or
                View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
                View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
            return
        }
        window.insetsController?.let {
            it.hide(WindowInsets.Type.systemBars())
            it.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        }
    }

    // ---------------------------------------------------------------- Surface

    override fun surfaceCreated(holder: SurfaceHolder) = Native.attach(holder.surface)
    override fun surfaceChanged(holder: SurfaceHolder, format: Int, w: Int, h: Int) = Native.resize(w, h)
    override fun surfaceDestroyed(holder: SurfaceHolder) = Native.detach()

    // ---------------------------------------------------------------- Touch
    // The UI script works with a mouse. A touch only becomes one once it is clear what it is:
    // a tap is a click where the finger lifted, a sideways drag holds the button down from where
    // it started (the seek bar, the volume), an up-and-down swipe scrolls the list under it
    // (settings, playlist). A long press buzzes: lifted there it is a right click (the menu),
    // moved on it is a drag from where it was held (moving a playlist entry).

    private enum class T { NONE, PENDING, DRAG, SCROLL, LONG }
    private var t = T.NONE
    private var x0 = 0f
    private var y0 = 0f
    private var lastY = 0f
    private val slop by lazy { ViewConfiguration.get(this).scaledTouchSlop.toFloat() }
    private val longPress = Runnable {
        if (t == T.PENDING && !caught) {
            t = T.LONG
            view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
        }
    }

    private fun mouse(x: Float, y: Float) = Native.cmd("mouse", x.toInt().toString(), y.toInt().toString())

    // A finger is not a pointer that stays: once it lifts (and the click is in), nothing is hovered.
    private val pointerAway = Runnable { Native.cmd("mouse", "-1", "-1") }

    // A flicked list runs on and slows down. The pointer stays over it until it stops; touching it
    // stops it, and that touch opens nothing.
    private val fling by lazy { OverScroller(this) }
    private var flingY = 0
    private var caught = false
    private var speed: VelocityTracker? = null
    private val flingStep = object : Choreographer.FrameCallback {
        override fun doFrame(now: Long) {
            if (t != T.NONE) return
            if (!fling.computeScrollOffset()) {
                main.post(pointerAway)
                return
            }
            val dy = fling.currY - flingY
            flingY = fling.currY
            if (dy != 0) Native.cmd("script-message-to", "doga", "doga-scroll", dy.toString(), "flick")
            Choreographer.getInstance().postFrameCallback(this)
        }
    }

    /** True when the list was going fast enough to run on. */
    private fun startFling(): Boolean {
        val v = speed ?: return false
        val c = ViewConfiguration.get(this)
        v.computeCurrentVelocity(1000, c.scaledMaximumFlingVelocity.toFloat())
        if (abs(v.yVelocity) < c.scaledMinimumFlingVelocity) return false
        flingY = 0
        fling.fling(0, 0, 0, v.yVelocity.toInt(), 0, 0, Int.MIN_VALUE, Int.MAX_VALUE)
        Choreographer.getInstance().removeFrameCallback(flingStep)
        Choreographer.getInstance().postFrameCallback(flingStep)
        return true
    }

    private fun scroll(y: Float) {
        val dy = (y - lastY).toInt()
        if (dy == 0) return
        lastY += dy
        Native.cmd("script-message-to", "doga", "doga-scroll", dy.toString())
    }

    private fun touch(e: MotionEvent) {
        if (e.actionMasked == MotionEvent.ACTION_DOWN) {
            speed?.recycle()
            speed = VelocityTracker.obtain()
            caught = !fling.isFinished
            fling.forceFinished(true)
        }
        speed?.addMovement(e)
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                main.removeCallbacks(pointerAway)
                t = T.PENDING
                x0 = e.x; y0 = e.y
                mouse(e.x, e.y)
                main.postDelayed(longPress, ViewConfiguration.getLongPressTimeout().toLong())
            }
            MotionEvent.ACTION_MOVE -> when (t) {
                T.PENDING -> if (abs(e.x - x0) > slop || abs(e.y - y0) > slop) {
                    main.removeCallbacks(longPress)
                    if (abs(e.y - y0) > abs(e.x - x0)) {
                        t = T.SCROLL
                        mouse(x0, y0) // what is under the finger decides what scrolls
                        lastY = y0
                        scroll(e.y)
                    } else {
                        t = T.DRAG
                        mouse(x0, y0)
                        Native.cmd("keydown", "MBTN_LEFT")
                        mouse(e.x, e.y)
                    }
                }
                T.DRAG -> mouse(e.x, e.y)
                T.SCROLL -> scroll(e.y)
                T.LONG -> if (abs(e.x - x0) > slop || abs(e.y - y0) > slop) {
                    t = T.DRAG
                    mouse(x0, y0)
                    Native.cmd("keydown", "MBTN_LEFT")
                    mouse(e.x, e.y)
                }
                else -> {}
            }
            MotionEvent.ACTION_UP -> {
                main.removeCallbacks(longPress)
                val running = t == T.SCROLL && startFling()
                when (t) {
                    T.PENDING -> if (!caught) {
                        mouse(e.x, e.y)
                        Native.cmd("keydown", "MBTN_LEFT")
                        Native.cmd("keyup", "MBTN_LEFT")
                    }
                    T.DRAG -> {
                        mouse(e.x, e.y)
                        Native.cmd("keyup", "MBTN_LEFT")
                    }
                    T.LONG -> Native.cmd("keypress", "MBTN_RIGHT")
                    else -> {}
                }
                t = T.NONE
                if (!running) main.postDelayed(pointerAway, 150)
            }
            MotionEvent.ACTION_CANCEL -> {
                main.removeCallbacks(longPress)
                if (t == T.DRAG) Native.cmd("keyup", "MBTN_LEFT")
                t = T.NONE
                main.postDelayed(pointerAway, 150)
            }
        }
    }

    // ---------------------------------------------------------------- Files

    // Android 11+ lets Dōga read the videos other apps saved, and their .srt files, but no other
    // subtitle files (.ass, .vtt, .sub…) unless the user allows "All files access". The UI script
    // offers it (subtitle menu, Settings); it is never asked for on its own.
    private fun tellFiles() {
        if (Build.VERSION.SDK_INT < 30) return
        Native.cmd("script-message-to", "doga", "doga-files", if (Environment.isExternalStorageManager()) "yes" else "no")
    }

    private fun openFilesAccess() {
        if (Build.VERSION.SDK_INT < 30) return
        try {
            startActivity(Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, Uri.parse("package:$packageName")))
        } catch (_: Exception) {
            launch(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
        }
    }

    private val pickRequest = 1
    private val permRequest = 2
    private val videosRequest = 3

    // ---- Library: may Dōga see the phone's videos, and where its storage is

    private val videosPermission =
        if (Build.VERSION.SDK_INT >= 33) Manifest.permission.READ_MEDIA_VIDEO else Manifest.permission.READ_EXTERNAL_STORAGE

    private fun seesVideos() = checkSelfPermission(videosPermission) == PackageManager.PERMISSION_GRANTED ||
        (Build.VERSION.SDK_INT >= 30 && Environment.isExternalStorageManager())

    private fun tellVideos() {
        val list = JSONArray()
        fun add(dir: File?, name: String) {
            val path = dir?.let { runCatching { it.canonicalPath }.getOrNull() } ?: return
            list.put(JSONObject().put("path", path).put("name", name))
        }
        if (Build.VERSION.SDK_INT >= 30) {
            for (v in getSystemService(StorageManager::class.java).storageVolumes) {
                if (v.state == Environment.MEDIA_MOUNTED || v.state == Environment.MEDIA_MOUNTED_READ_ONLY) {
                    add(v.directory, if (v.isPrimary) tr("Internal storage") else v.getDescription(this))
                }
            }
        } else {
            // each volume's app folder is <volume>/Android/data/…
            getExternalFilesDirs(null).filterNotNull().forEachIndexed { i, d ->
                add(File(d.path.substringBefore("/Android/data/")), if (i == 0) tr("Internal storage") else tr("SD card"))
            }
        }
        Native.cmd("script-message-to", "doga", "doga-lib-access", if (seesVideos()) "yes" else "no", list.toString())
    }

    private fun askVideos() {
        if (seesVideos()) tellVideos() else requestPermissions(arrayOf(videosPermission), videosRequest)
    }

    private fun pickFiles() {
        // open by path where Android allows it (resume, series and subtitles need the real file)
        if (checkSelfPermission(videosPermission) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(videosPermission), permRequest)
        } else showPicker()
    }

    private fun showPicker() {
        val i = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "video/*"
            putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("video/*", "application/x-matroska", "application/octet-stream"))
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        }
        launch(i, pickRequest)
    }

    override fun onRequestPermissionsResult(code: Int, perms: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(code, perms, results)
        if (code == videosRequest) {
            tellVideos()
            // refused for good: Android no longer shows the question, only its settings page can allow it
            if (results.isNotEmpty() && !seesVideos() && !shouldShowRequestPermissionRationale(videosPermission)) {
                launch(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
            }
        }
        // either way: without it, files still open (by handle, without the folder around them)
        if (code == permRequest) showPicker()
    }

    @Deprecated("Activity without AndroidX")
    override fun onActivityResult(code: Int, result: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(code, result, data)
        if (code != pickRequest || result != RESULT_OK || data == null) return
        val uris = mutableListOf<Uri>()
        data.clipData?.let { c -> for (i in 0 until c.itemCount) uris += c.getItemAt(i).uri }
        if (uris.isEmpty()) data.data?.let { uris += it }
        openAll(uris)
    }

    private fun openIntent(intent: Intent?) {
        if (intent?.action == Intent.ACTION_VIEW) intent.data?.let { openAll(listOf(it)) }
    }

    /** Find out what mpv can open for these, in the background, and play them. */
    private fun openAll(uris: List<Uri>) = files.execute {
        val found = uris.mapNotNull { u -> open(u)?.let { it to if (it.startsWith("fdclose:")) nameOf(u) else "" } }
        if (found.isNotEmpty()) Native.open(found.map { it.first }.toTypedArray(), found.map { it.second }.toTypedArray())
        else if (uris.isNotEmpty()) main.post {
            Native.cmd("script-message-to", "main", "doga-problem", "open")
            android.widget.Toast.makeText(this, tr("That video couldn't be opened"), android.widget.Toast.LENGTH_LONG).show()
        }
    }

    /** The file name its app gives for a video that only comes as a handle. */
    private fun nameOf(uri: Uri): String = try {
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst()) c.getString(0) else null
        }
    } catch (_: Exception) { null } ?: tr("Video")

    /** What mpv opens for this URI: the file's path when it is readable, otherwise a handle. */
    private fun open(uri: Uri): String? {
        // one name per file (/sdcard/… is /storage/emulated/0/…), so Recent and resume see one file
        pathOf(uri)?.let { val f = File(it); if (f.canRead()) return runCatching { f.canonicalPath }.getOrDefault(it) }
        return try {
            contentResolver.openFileDescriptor(uri, "r")?.let { "fdclose://${it.detachFd()}" }
        } catch (e: Exception) {
            null
        }
    }

    private fun pathOf(uri: Uri): String? {
        if (uri.scheme == "file") return uri.path
        try {
            // read from the link itself: DocumentsContract.isDocumentUri asks the package manager
            // about the provider, which Android 11+ hides from apps, so it always says no
            if (uri.scheme == "content" && uri.pathSegments.size == 2 && uri.pathSegments[0] == "document") {
                val id = DocumentsContract.getDocumentId(uri)
                when (uri.authority) {
                    "com.android.externalstorage.documents" -> {
                        val parts = id.split(":", limit = 2)
                        if (parts.size == 2) {
                            val root = if (parts[0] == "primary") Environment.getExternalStorageDirectory().path else "/storage/${parts[0]}"
                            return "$root/${parts[1]}"
                        }
                    }
                    // Downloads: "raw:/path" on older Android, "msf:<MediaStore id>" on newer
                    "com.android.providers.downloads.documents" -> when {
                        id.startsWith("raw:") -> return id.removePrefix("raw:")
                        id.startsWith("msf:") -> return mediaPath(id.removePrefix("msf:"))
                    }
                    "com.android.providers.media.documents" -> {
                        val parts = id.split(":", limit = 2)
                        if (parts.size == 2) return mediaPath(parts[1])
                    }
                }
            }
            if (uri.authority == "media" || uri.authority == MediaStore.AUTHORITY) return dataColumn(uri, null)
        } catch (e: Exception) {
        }
        return null
    }

    // a MediaStore id: the video collection first (what READ_MEDIA_VIDEO lets Dōga read), then
    // the general one
    private fun mediaPath(id: String) =
        dataColumn(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, id) ?: dataColumn(MediaStore.Files.getContentUri("external"), id)

    @Suppress("DEPRECATION")
    private fun dataColumn(uri: Uri, id: String?): String? {
        val sel = if (id != null) "${MediaStore.MediaColumns._ID}=?" else null
        val args = if (id != null) arrayOf(id) else null
        contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.DATA), sel, args, null)?.use { c ->
            if (c.moveToFirst()) return c.getString(0)
        }
        return null
    }

    // ---------------------------------------------------------------- UI files

    /** The UI script and fonts live in the APK; mpv reads them from disk, so copy them out once per version. */
    private fun unpackUi(): File {
        val dir = File(filesDir, "ui")
        val stamp = File(dir, ".version")
        val version = packageManager.getPackageInfo(packageName, 0).let { "${it.longVersionCode}-${it.lastUpdateTime}" }
        if (stamp.isFile && stamp.readText() == version) return dir
        fun copy(asset: String, to: File) {
            val list = assets.list(asset) ?: emptyArray()
            if (list.isEmpty()) {
                to.parentFile?.mkdirs()
                assets.open(asset).use { i -> to.outputStream().use { o -> i.copyTo(o) } }
            } else {
                to.mkdirs()
                for (n in list) copy("$asset/$n", File(to, n))
            }
        }
        copy("ui", dir)
        stamp.writeText(version)
        return dir
    }
}
