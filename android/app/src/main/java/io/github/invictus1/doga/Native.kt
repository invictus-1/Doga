// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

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

    /** Starts the engine; null when it is running, otherwise why it could not start. `hasFile`: a video follows.
     *  `lang`: the language the phone is in ("de"). */
    @JvmStatic external fun start(ctx: Context, ui: String, data: String, scale: Float, hasFile: Boolean, lang: String): String?
    /** A text in the language Dōga speaks; `tr` and `fill` ask it. */
    @JvmStatic external fun say(key: String): String
    /** Plays these, now or once there is a Surface. `titles`: the name to show, "" for the file's own. */
    @JvmStatic external fun open(files: Array<String>, titles: Array<String>)
    @JvmStatic external fun attach(surface: Surface)
    @JvmStatic external fun resize(w: Int, h: Int)
    @JvmStatic external fun detach()
    @JvmStatic external fun command(args: Array<String>)
    /** Blocks until the core wants something from Android ("open", "url …", "quit"); null when done. */
    @JvmStatic external fun nextEvent(): String?

    fun cmd(vararg args: String) = command(arrayOf(*args))
}

/** What Dōga says, in its language: the English text is the key (ui/lang, src/words.rs). */
fun tr(key: String): String = Native.say(key)

/** The same with its places filled. What is put in is never looked at again. */
fun fill(key: String, vararg with: Pair<String, Any?>): String {
    val all = with.toMap()
    return Regex("\\{(\\w+)\\}").replace(tr(key)) { m -> if (m.groupValues[1] in all) all[m.groupValues[1]].toString() else m.value }
}
