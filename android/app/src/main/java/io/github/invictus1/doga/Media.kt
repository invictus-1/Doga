// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 invictus-1. Additional terms under section 7: see ADDITIONAL-TERMS.md

package io.github.invictus1.doga

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Handler
import android.os.Looper

/**
 * Dōga among the phone's other sound: it takes the audio while it plays and pauses when
 * something else needs it (a call, another app starting to play), pauses when headphones are
 * unplugged, and answers headphone, Bluetooth and car buttons (play/pause, next, previous,
 * forward, back). The UI script says when playback starts and stops ("doga-playing").
 */
class Media(private val activity: Activity) {
    private val audio = activity.getSystemService(AudioManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private var playing = false
    private var title = ""

    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
        .setAudioAttributes(
            AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                .build()
        )
        // a short notification sound: Android lowers Dōga's volume for it by itself
        .setOnAudioFocusChangeListener({ change ->
            if (change == AudioManager.AUDIOFOCUS_LOSS || change == AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) pause()
        }, main)
        .build()

    // headphones unplugged (or Bluetooth gone): the sound would come out of the speaker
    private val noisy = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context, intent: Intent) {
            if (intent.action == AudioManager.ACTION_AUDIO_BECOMING_NOISY) pause()
        }
    }
    private var noisyOn = false

    private val session = MediaSession(activity, "Doga").apply {
        setCallback(object : MediaSession.Callback() {
            override fun onPlay() { Native.cmd("set", "pause", "no") }
            override fun onPause() { pause() }
            override fun onStop() { pause() }
            override fun onSkipToNext() { Native.cmd("playlist-next") }
            override fun onSkipToPrevious() { Native.cmd("playlist-prev") }
            override fun onFastForward() { Native.cmd("seek", "10") }
            override fun onRewind() { Native.cmd("seek", "-10") }
        }, main)
    }

    private fun pause() = Native.cmd("set", "pause", "yes")

    /** From the UI script: playing or not, and the title (for car and watch displays). */
    fun playing(yes: Boolean, name: String) {
        if (yes && !playing) {
            if (audio.requestAudioFocus(focus) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                pause() // a call is on: no sound over it
                return
            }
            if (!noisyOn) {
                activity.registerReceiver(noisy, IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY), Context.RECEIVER_NOT_EXPORTED)
                noisyOn = true
            }
        } else if (!yes && playing) {
            audio.abandonAudioFocusRequest(focus)
            unregisterNoisy()
        }
        playing = yes
        if (name != title) {
            title = name
            session.setMetadata(MediaMetadata.Builder().putString(MediaMetadata.METADATA_KEY_TITLE, name).build())
        }
        val actions = PlaybackState.ACTION_PLAY or PlaybackState.ACTION_PAUSE or PlaybackState.ACTION_PLAY_PAUSE or
            PlaybackState.ACTION_STOP or PlaybackState.ACTION_SKIP_TO_NEXT or PlaybackState.ACTION_SKIP_TO_PREVIOUS or
            PlaybackState.ACTION_FAST_FORWARD or PlaybackState.ACTION_REWIND
        session.setPlaybackState(
            PlaybackState.Builder()
                .setActions(actions)
                .setState(if (yes) PlaybackState.STATE_PLAYING else PlaybackState.STATE_PAUSED, PlaybackState.PLAYBACK_POSITION_UNKNOWN, if (yes) 1f else 0f)
                .build()
        )
    }

    /** Buttons reach Dōga only while it is on screen (it pauses when it leaves). */
    fun foreground(on: Boolean) { session.isActive = on }

    fun release() {
        if (playing) audio.abandonAudioFocusRequest(focus)
        unregisterNoisy()
        session.release()
    }

    private fun unregisterNoisy() {
        if (noisyOn) {
            try { activity.unregisterReceiver(noisy) } catch (_: Exception) {}
            noisyOn = false
        }
    }
}
