![Dōga for Windows and Android](docs/banner.svg)

# Dōga

A video player for Windows and Android that plays the file exactly as it was made: no colour "enhancement", no gain tricks, no feature bloat.

[Install](#install) · [Build and run](#build-and-run)

![Dōga playing an episode in the Nightshade theme, with the controls and the playlist panel open](docs/screenshots/player.png)

**Want the whole suite?** [Get Seikatsu](https://github.com/invictus-1/Seikatsu/releases/latest): one installer for every app, and it keeps them up to date.

- **Engine:** libmpv (`gpu-next` / libplacebo on D3D11), the same engine as mpv.
- **Host:** a small Rust program (`src/`). Its only dependency is Microsoft's `windows` crate, for screen readers. It loads libmpv, applies the fidelity settings, fills the playlist with the opened file's series, and owns the Open dialog.
- **Scrub thumbnails:** `src/thumbs.rs`. A second, hidden libmpv instance (no window, no audio, created on first hover) decodes only the nearest keyframe, scales it to preview size and hands the UI a memory pointer. The hovered position goes first, and neighbouring slots fill in while idle. The main video never waits on it.
- **Chrome:** `ui/doga.lua`, drawn inside mpv's OSD layer so controls never lag or tear against the video.
- **Screen readers:** `src/access.rs` and `ui/access.lua`. The page says in words what it draws, and a press is a click at that place. Tab goes through the controls, the arrows through a list or a choice, and Enter presses; a ring shows where it is; Esc, a click or eight quiet seconds give the keys back to the video. Until a screen reader asks, none of it runs.
- **Look:** four dark themes and the drawing kit live in `ui/kit.lua`; the app icon is `assets/icon.svg`.

## Screenshots

Hovering the seek bar shows the frame, chapter and time at that spot. The badge at the top left (**I**) says the picture is shown exactly as stored.

![Glacier theme: a thumbnail preview above the seek bar, and the info badge reading Exact](docs/screenshots/seek.png)

Right-click for everything else: tracks, subtitle delay, speed, theme. The "Skip opening" button appears when an opening chapter starts.

![Carbon theme: the right-click menu with the Subtitles submenu open, and the Skip opening button](docs/screenshots/menu.png)

The Library shows every video from the folders you added.

![Glacier theme: the Library, with a picture for each episode, watched ticks and how far a started one got](docs/screenshots/library.png)

Settings open over the video (**Ctrl+,**).

![Redline theme: the General page of Settings with the four theme cards](docs/screenshots/settings.png)

The video in these pictures is a set of test clips drawn for this page.

## Keys

| Key | Does |
| --- | --- |
| **B** / Shift+B | next / previous audio track |
| **V** / Shift+V | next / previous subtitle track (Off is part of the cycle) |
| Space, double-click, the play button, media keys | play / pause (a video that has ended plays again from the start) |
| Right-click | menu: open, library, directories, audio, subtitles (+ delay), video (aspect, rotate, deinterlace, screenshot, copy frame), speed, theme, playlist, info, fullscreen, always on top |
| ← / → | 5 seconds back / forward |
| Shift+← / → or , / . | one frame |
| ↑ / ↓, wheel | volume |
| M | mute |
| Enter, F | fullscreen |
| P | playlist panel |
| Page Down / Page Up | next / previous in playlist |
| I | info (Exact / Passthrough / Tone-mapped) |
| O | open files |
| Z / X | subtitle delay −/+ 50 ms |
| Ctrl+Z / Ctrl+X | audio delay −/+ 50 ms (remembered; for Bluetooth headphones) |
| Home | back to the start |
| S / Shift+S | screenshot of the exact frame / with subtitles, PNG in Pictures\Dōga |
| Ctrl+C | copy the exact frame to the clipboard (picture only), ready to paste into a chat or an editor |
| T | always on top, on / off (remembered) |
| Ctrl+T | next theme (Nightshade, Glacier, Redline, Carbon) |
| Ctrl+, | Settings |
| Esc | close menu / leave fullscreen |
| Media keys | play/pause, next/previous, stop (keyboards, headphones, the Windows media overlay) |

## Settings

Open with right-click › Settings… or **Ctrl+,**. The video keeps playing dimmed behind it.

- **General:** theme; language (English, Deutsch, Español, Русский, 中文, 日本語 and 한국어, or the same as Windows); resume where you stopped; build the playlist from the folder; the Skip opening/ending button; recent files on the start screen; whether Clear in Continue watching keeps a backup; always on top; the screenshots folder.
- **Playback:** seek step for ← → (3–30 s); hardware decoding (the picture is identical either way); your preferred audio and subtitle languages, with Clear; the same tracks for a whole series.
- **Subtitles:** size (80–130%); whether dialogue moves above the controls.
- **Audio:** volume on launch (remember or always 100%); audio delay; output device.
- **Mouse:** what one click, a double-click and a middle click on the picture do: nothing, play / pause or fullscreen.
- **Hotkeys:** click a key, press the new one, Esc cancels. A key that's already taken moves over, and the old action shows "—". Reset all brings back the defaults.
- **Problems:** what went wrong in the last 30 days, see [Problems](#problems).
- **About:** version and engine versions; update status with Check now and Daily/Never; the settings folder; GitHub and licenses.

Everything is saved in `%APPDATA%\Doga\settings.json`. Each save is written to a temporary file and swapped in, and the previous version is kept as `settings.json.bak`, so a crash or power cut mid-save can't leave you with empty settings.

## Themes

Four dark themes, switched with **Ctrl+T**, the right-click menu or Settings. A theme only changes the chrome: the picture and the black bars around it are identical in all four.

| Theme | Colour | Details |
| --- | --- | --- |
| **Nightshade** 夜 | violet on black-purple | dot grid, round seek thumb, neon corner brackets on panels |
| **Glacier** 氷 | ice cyan | cut-crystal facets, diamond seek thumb, double bevel on panels |
| **Redline** 紅 | hot pink-red | slanted speed stripes, blade seek thumb, stripe tab on panels |
| **Carbon** 炭 | pure-black OLED, white accent | twill weave, square seek thumb, registration ticks on panels |

| Nightshade 夜 | Glacier 氷 |
| --- | --- |
| ![Start screen in the Nightshade theme](docs/screenshots/theme-nightshade.png) | ![Start screen in the Glacier theme](docs/screenshots/theme-glacier.png) |
| **Redline 紅** | **Carbon 炭** |
| ![Start screen in the Redline theme](docs/screenshots/theme-redline.png) | ![Start screen in the Carbon theme](docs/screenshots/theme-carbon.png) |

Each theme also has its own start-screen cover, shown above. The installer and updater open in the theme you use.

## Little things that just work

- **Same place:** Dōga opens where you closed it, at the size it had, and maximized if it was. If that screen is gone, it opens in the middle of the main one. Fullscreen covers the screen the window is on, so drag it to another monitor and it goes fullscreen there.
- **Resume:** files pick up where you stopped, with a short "Resumed at 12:34 · Start over" chip, also after switching to another video or a crash. One you finished starts from the beginning. Home goes back to the start.
- **Continue:** the start screen's first row is the file you stopped in, or, when you finished it, the next episode you haven't watched. One click and you're back in.
- **A clean start screen when you want one:** "Clear" beside the list empties Continue and Recent, and Settings › General › Recent files turns the list off for good (it is on by default). Clear only shows while there is something to clear. Watched marks and resume positions are kept either way.
- **Pictures in Explorer (Windows):** folders show a picture from inside the video for the kinds Windows itself shows none for: `.flv`, `.f4v`, `.rmvb`, `.mxf` and `.divx`. All the others stay as Windows does them. Setup offers it, and Settings › General switches it on and off. [How it works, and how it's kept safe](#pictures-in-explorer).
- **Same tracks for a whole series:** pick the dub, or the "Signs & Songs" subtitles, or subtitles off, in one episode and the rest of the series opens the same way. The pick is matched by language and track name, so it still lands on the right track when an episode orders its tracks differently. It only ever applies to that series. Settings › Playback turns it off.
- **Watched marks:** the playlist shows a tick on episodes you finished, which stays when you open one again, and a thin line for how far you got in the ones you started.
- **The playlist follows along:** the panel opens with the playing episode in the middle and scrolls to keep it in view as the series goes on. Scrolling by hand is left alone until the next episode starts.
- **Continue watching:** the playlist panel has a second tab, Continue watching, with every video you stopped partway: a frame from where you left off, how far you got and how much is left. Click one to pick up there. Sort by last watched, name or time left. **Clear** empties it after asking first, and keeps a copy you can bring back from **Previous** (the ten newest copies are kept). Settings › General › Back up Continue watching before Clear turns the copy off (it is on by default); Clear is then for good. Resume positions and watched marks stay either way, and a video you open again is listed again.
- **Library:** every video from the folders you added, as big pictures over the whole window. Rest the pointer on one and it plays there, silent (on a phone, hold it); click to play it. Sort by folder, name, newest or last watched, and narrow it down to certain directories, file types, or videos you haven't started, have started or have watched. Click a folder's heading to close or open it. Dōga remembers all of that. Open it from the start screen or the right-click menu.
- **Directories:** the second tab of that page. Add the folders you keep videos in, look through them folder by folder, or take one off the list (the files stay). Dōga looks through them when you first open the page after a launch, and whenever you press Scan. Nothing is scanned until you add a folder, and only file names and dates are kept (`library.json` in the settings folder).
- **Remove from the playlist:** right-click an entry in the playlist panel and choose "Remove from playlist", for example an episode you've finished. Only the list changes; the file stays where it is. If it was the one playing, the next one starts. Opening the series again lists it again.
- **When something can't play:** a broken or unsupported file gets a plain message saying which file and why, and the playlist carries on.
- **Track names** wrap in the audio and subtitle lists. In a scrolling list, any line of a title selects that track.
- **One window:** opening a video while Dōga is already open plays it in that window. Several files opened together from Explorer become one playlist.
- **Preferred languages:** right-click › Audio or Subtitles › "For every file" › "Prefer Japanese" (or whichever language is playing). New files then pick that track automatically. Files you've already watched keep the tracks you chose for them.
- **Play all tracks together:** right-click › Audio › "Play all tracks together" plays every audio track of the file at once, for a commentary track over the show, or game and mic recorded on separate tracks. Each track then gets its own volume (− / +, or the mouse wheel over its row, 0–200%); click a track's name to silence it and again to bring it back. At 100% a track is played as it is, and nothing is turned down to make room for the others, so two loud tracks at full volume can clip. It applies to that file only and is remembered with its resume position. Picking a single track, or pressing B, goes back to one track.
- **Skip opening / ending:** when a file has chapters named like an opening or ending (OP, Opening, Intro, ED, Ending, Credits…), a "Skip" button appears when that chapter starts. A bar along its bottom fills for 8 seconds, then the button leaves the picture; for the rest of that chapter it comes back whenever the controls are showing. Files without chapters never show it.
- **Drops:** drop videos on the playlist panel to insert them at that row. Drop them anywhere else to play them, or drop subtitle files to add them to the current video.

## Install

Run `Doga-Setup-<version>.exe` from the [latest release](https://github.com/invictus-1/Doga/releases/latest). It installs just for you, with no admin rights, into `%LOCALAPPDATA%\Programs\Doga`. Dōga, its setup and its uninstaller don't start with "Run as administrator": they ask you to open them normally. You can add:
- a Start menu shortcut (always) and a desktop shortcut,
- "Open with" registration for video files (Windows then asks you to confirm Dōga in Default apps),
- pictures of videos in Explorer, for the kinds Windows shows none for,
- an entry in Settings › Apps. Uninstalling there removes what setup created and the list of problems, and keeps your settings in `%APPDATA%\Doga`.

The installer is not code-signed, so Windows SmartScreen may warn the first time: choose "More info", then "Run anyway".

**Portable:** each release also has `Doga-<version>-portable.zip`. Unzip it anywhere (a USB stick is fine) and run `doga.exe`: nothing is installed. The `portable.txt` beside the exe makes Dōga keep its settings, resume positions and recent files in a `data` folder there instead of `%APPDATA%`. A portable copy doesn't update itself; "Check now" opens the download page, and you replace `doga.exe`, `libmpv-2.dll` and the `ui` folder.

### Android

Each release also has `Doga-<version>.apk`. Open it on the phone (your browser or file manager asks once to allow installing apps from it). Android 9 or newer, 64-bit ARM. The same player: the Library and Directories, the folder playlist and series, Continue watching, resume, the themes and settings. It works upright or sideways, by touch. Dōga asks for one permission, Videos, so it can open files by their place on the phone. Subtitle files other apps saved, apart from `.srt` (`.ass`, `.vtt`…), need "All files access", which Dōga offers in its subtitle menu and Settings and never asks for on its own. It updates itself like the Windows app. How it's built: [android/README.md](android/README.md).

Build the installer yourself:

```bash
powershell -File tools/thumbs-engine.ps1 -Source <FFmpeg 9.1's source>   # once: the engine for the pictures in Explorer
powershell -File tools/build-installer.ps1
```

The installer is `doga.exe` with a compressed payload appended (`src/pack.rs`; Windows' built-in XPRESS-Huffman compression). On launch it shows a native placeholder window at once, unpacks the engine to a temp folder, and draws its UI with the same engine and kit as the player (`ui/installer.lua`, `ui/kit.lua`). Run with `DOGA_SETUP_DRYRUN=1` (and optionally `DOGA_SETUP_DIR=<folder>`) to test without touching shortcuts or the registry.

## Problems

When something goes wrong, Dōga writes down what, in which part of Dōga, and when. You see the list in Settings › Problems, where you can copy it as a report, delete it or turn it off.

- Only fixed sentences and numbers are kept. The name of a video, a folder or a subtitle file never gets in, nor anything you type.
- The list stays on your PC or phone, for 30 days, and is never sent anywhere. On Android it's left out of backups and of a move to a new phone.
- Except for crashes, the same problem is written down only once in a few days.
- It's the `Problems` folder in the settings folder. Uninstalling deletes it.
- On Windows, Dōga says once, at the next start, when it didn't close properly.

On Android, 0.12.1 and older had the engine write a log of its own, `mpv.log`, which held the names of videos. Dōga no longer does that, and deletes the old file when it starts. If that fails, Settings › Problems says so, and it tries again at every start.

### Pictures in Explorer

A video from the internet can be made to attack whatever opens it, and Explorer opens files just by showing a folder. So the work is split in two:

- `doga-thumbs.dll` (`thumbs/src`, Rust) is what Windows asks for a picture. Windows runs it in a process of its own, not inside Explorer. It never looks into the video; it only hands pieces of it on and checks the answer.
- `doga-thumbs.exe` (`thumbs/decoder.c`) reads the video, with a small FFmpeg that has the video readers and nothing else: no network, no scripts, no settings. A new one is started for every video, in a box of Windows' own (an AppContainer without any rights). It can't open the video or any of your files, go online or start a program. It gets at most 1 GB of memory and 15 seconds, and then it's ended.

A video that is broken or has no picture keeps Windows' usual icon. If the picture a tenth of the way in is black, Dōga looks further on.

- It's registered for you only, without administrator rights. With Windows' administrator prompts (UAC) switched off completely, Windows ignores such registrations, and no pictures appear.
- If another program already makes the pictures for one of these kinds, it keeps it.
- Switching it off, or uninstalling, removes all of it. Windows keeps pictures it has already made until it clears its own cache.
- The portable version doesn't have it, because it leaves nothing in Windows.

### Playlists and network access on Windows

When you open a playlist (`.m3u`, `.m3u8`, `.pls`), Dōga asks before the first shared file on another computer. Windows can send sign-in information to a file server. On public Wi-Fi, leave that access off. A folder, a zip or a playlist on your NAS plays the videos on that same NAS without asking, as before.

Web streams are off by default in Settings › Playback. If you enable them, Dōga asks separately before the first web stream. Sites can see your IP address and may redirect the player to devices on your home network. Each answer applies to that kind of access until you reopen the playlist.

## Updates

A few seconds after launch, at most once a day, Dōga asks GitHub whether there's a newer release. If a newer release exists, "Update to x.y.z" appears on the start screen and at the top of the right-click menu, and nothing interrupts what you're watching. Clicking it:
1. downloads the installer and its signature,
2. checks the signature against the key built into Dōga, and refuses anything that doesn't match,
3. updates in place, keeping your settings and choices, and reopens Dōga.

To switch the check off, go to Settings › About › Updates › Never. "Check now" still works whenever you click it.

### Releasing (maintainers)

- One time: `doga.exe --gen-update-key`. This writes the private key to `%USERPROFILE%\.doga-release\update.key` and the public key to `assets/update.pub`. Back up the private key and never commit it. Losing it means a new key, and everyone has to update by hand once.
- Each release: bump `version` in `Cargo.toml`, `thumbs/Cargo.toml` and `android/core/Cargo.toml`, then run `tools/build-installer.ps1`. It builds, packs and signs `dist/Doga-Setup-<version>.exe(.sig)` and zips `dist/Doga-<version>-portable.zip`. Run `android\build.ps1 -Release` for `dist/Doga-<version>.apk` (signed with the Android release key, see [android/README.md](android/README.md)). Upload the four files to a GitHub release tagged `v<version>`.

## Startup animation

- **No file:** the start screen assembles itself in about 1.3 s, and a click skips it:
  - a scanline sweep,
  - HUD corner brackets drawing in, with labels typing beside them,
  - the theme's cover sliding in (each theme has its own) and the seek-bar line filling,
  - the name glitching in, with a divider drawing under it.

  It's laid out on a proportional canvas, so a small window, a maximized one and fullscreen 4K all look the same.
- **Opening a file:** the video starts immediately, and a neon frame traces the window edge over the first ~0.6 s.

Nothing waits on either.

`doga.exe --settings` opens the Settings page.

## Build and run

```bash
cargo build --release
```

At runtime Dōga needs `libmpv-2.dll`. Put it next to `doga.exe`, or in `vendor/mpv/` while developing. Get it from the `mpv-dev-x86_64-*.7z` archive of [shinchiro/mpv-winbuild-cmake](https://github.com/shinchiro/mpv-winbuild-cmake/releases). Optional fonts go in `ui/fonts/`: Chakra Petch, JetBrains Mono and Noto Sans (all OFL). Without them the UI falls back to Segoe UI and Consolas.

```bash
cargo run -- "D:\Anime\Show - 01.mkv"
```

Every push and pull request is built and tested by GitHub Actions (`.github/workflows/ci.yml`: `cargo build`, then `cargo test`, on Windows). Where `vendor/mpv/libmpv-2.dll` is present, `cargo test` also runs the tests of the interface (`tools/test-*.lua`) and of what the engine does with Dōga's settings, without a window or sound (`src/lua_test.rs`).

Settings, resume positions, recent files, the tracks picked per series (`series.json`), the Continue watching backups (`continue-backups.json`) and the list of problems (`Problems`) are stored in `%APPDATA%\Doga`, or in `data\` beside `doga.exe` when a `portable.txt` sits there. A `cache` folder beside them holds compiled shaders, which is why the second launch onward opens faster; deleting it is harmless. On Windows, Dōga remembers the size and position of the window and whether you maximized it. It never opens minimized: if you quit it while minimized, it opens normally next time, or maximized if it was maximized before. If the screen or position is no longer available, it uses the main screen. Fullscreen is always manual.

## Series detection

When you open one file, Dōga lists the other videos in its folder that are the same series: same name, with only the episode number or letter changing. `Anime 1`, `Anime 2`, `Anime 3` join; `Car 5` doesn't. Bracket tags like `[SubsPlease]`, `(1080p)` and `[A1B2C3D4]` are ignored, and when a name has several numbers, the one that changes across the folder is the episode. Tests are in `src/folder.rs` (`cargo test`).

## Part of the 生活 Suite

<a href="https://github.com/invictus-1/Seikatsu/releases/latest"><img src="https://raw.githubusercontent.com/invictus-1/Seikatsu/main/docs/banner.svg" width="100%" alt="Seikatsu: one home for the whole suite"></a>

Dōga is one of the apps in the 生活 Suite. [**Seikatsu**](https://github.com/invictus-1/Seikatsu/releases/latest) is the hub: pick the apps you want, install them together, and update them all from one window. [See the whole suite](https://github.com/invictus-1/Seikatsu).

## Licence

Dōga is free software under the [GPLv3](LICENSE) with [additional terms](ADDITIONAL-TERMS.md). Use it, change it and share it. If you share it, include the source code, keep the credits, and don't pass it off as your own. What it includes from others is in [THIRD_PARTY.md](THIRD_PARTY.md).

**Dōga is free, and this page is its only home.** If you paid someone for it, the money didn't go to the people who made it.
