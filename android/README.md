# Dōga for Android

The same player as on Windows: the same engine (mpv + FFmpeg), the same UI script
(`ui/doga.lua`) and the same host code (`src/*.rs`, shared through `core/`). Android only adds
what needs Android: the Surface the picture is drawn on, touch, the file picker, permissions
and the activity lifecycle (`app/src/main/java/.../MainActivity.kt`).

Work in progress: the core player is there (playback with MediaCodec hardware decoding,
audio and subtitle tracks, seeking, the folder playlist and series, Continue watching,
settings), upright or sideways. Touch: tap shows or hides the controls, swipe up or down
scrolls lists, long press opens the menu, hold a playlist row and drag it to reorder, tap a row
to play it, Back closes what is open.

## Building

Needs the Android SDK with NDK 28.2, JDK 21, Rust with the `aarch64-linux-android` target,
and WSL (Ubuntu) for the engine.

1. **Engine** (libmpv + FFmpeg, once): build it in WSL with
   [mpv-android](https://github.com/mpv-android/mpv-android)'s build scripts, then copy it in:

   ```sh
   # in WSL, inside mpv-android/buildscripts (needs Meson 1.11 or newer)
   IN_CI=1 ./download.sh
   ./buildall.sh --arch arm64 mpv
   ```

   ```powershell
   .\android\engine.ps1 -Build '~/the-folder-that-holds-mpv-android'
   ```

2. **App**:

   ```powershell
   .\android\build.ps1            # app-debug.apk
   .\android\build.ps1 -Install   # and install it on the connected phone (adb)
   ```

The app version comes from the root `Cargo.toml`, so Windows and Android releases share it.
