package io.github.invictus1.doga

import android.content.Context
import android.view.Surface

/** The native half (android/core, Rust): the engine and everything the Windows host does. */
object Native {
    init {
        // FFmpeg and mpv first, so libdoga finds them already loaded
        for (lib in arrayOf("c++_shared", "avutil", "swresample", "swscale", "avcodec", "avformat", "avfilter", "mpv", "doga")) {
            try {
                System.loadLibrary(lib)
            } catch (e: UnsatisfiedLinkError) {
                if (lib == "mpv" || lib == "doga") throw e
            }
        }
    }

    /** Starts the engine; null when it is running, otherwise why it could not start. */
    @JvmStatic external fun start(ctx: Context, ui: String, data: String, scale: Float, files: Array<String>): String?
    @JvmStatic external fun attach(surface: Surface)
    @JvmStatic external fun resize(w: Int, h: Int)
    @JvmStatic external fun detach()
    @JvmStatic external fun command(args: Array<String>)
    /** Blocks until the core wants something from Android ("open", "url …", "quit"); null when done. */
    @JvmStatic external fun nextEvent(): String?

    fun cmd(vararg args: String) = command(arrayOf(*args))
}
