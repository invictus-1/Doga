# Third-party components

Dōga's own code (`src/`, `thumbs/`, `ui/*.lua`, `build.rs`, `tools/`, `assets/`) is under the GPLv3 with additional terms (see `LICENSE` and `ADDITIONAL-TERMS.md`). The installer also ships:

| Component | Where | License |
| --- | --- | --- |
| **libmpv** (mpv, with FFmpeg, libplacebo, libass and friends), Windows build from [shinchiro/mpv-winbuild-cmake](https://github.com/shinchiro/mpv-winbuild-cmake) | `libmpv-2.dll` | GPL-2.0-or-later. Sources: [mpv](https://github.com/mpv-player/mpv), build scripts: [mpv-winbuild-cmake](https://github.com/shinchiro/mpv-winbuild-cmake) |
| **FFmpeg** 9.1, only its video readers, built by `tools/thumbs-engine.ps1` from the [unchanged source](https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz). It makes the pictures in Explorer | inside `doga-thumbs.exe` | LGPL-2.1-or-later (`ui/licenses/LGPL-FFmpeg.txt`) |
| **windows** and **windows-core** 0.62.2 with their parts, Microsoft's [names for Windows' interfaces](https://github.com/microsoft/windows-rs), for screen readers | inside `doga.exe` and the installer | MIT or Apache-2.0, © Microsoft Corporation (`ui/licenses/MIT-windows-rs.txt`) |
| Chakra Petch | `ui/fonts/ChakraPetch-*.ttf` | SIL OFL 1.1 (`ui/licenses/OFL-ChakraPetch.txt`) |
| JetBrains Mono | `ui/fonts/JetBrainsMono-*.ttf` | SIL OFL 1.1 (`ui/licenses/OFL-JetBrainsMono.txt`) |
| Noto Sans | `ui/fonts/NotoSans-SemiBold.ttf` | SIL OFL 1.1 (`ui/licenses/OFL-NotoSans.txt`) |

`libmpv-2.dll` isn't in this repository. Put it in `vendor/mpv/` to build (see README). The bundled libmpv is GPL too, so the installer as a whole is under the GPL's terms. Dōga's full source is here.
