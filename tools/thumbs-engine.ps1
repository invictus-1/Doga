# Makes the part of FFmpeg that reads videos for Explorer's pictures (thumbs/decoder.c), in vendor\thumbs.
#
#   .\tools\thumbs-engine.ps1 -Source <folder with FFmpeg 9.1's source>
#
# Only what is needed to take one picture out of the kinds of video in thumbs/src/kinds.rs: no network, no
# files (the program around it hands it the video piece by piece), no encoders, no filters, no scripts.
# No hand-written assembly either: a little slower, and one thing less that a made-up video could trip.
# Needs Visual Studio's C++ tools, Git for Windows (its bash) and the Android NDK, for its make.
param([Parameter(Mandatory)][string]$Source, [string]$Build = "$env:USERPROFILE\.doga-build\ffmpeg")
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$out = Join-Path $root 'vendor\thumbs'
$vs = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
$make = Get-ChildItem "$env:LOCALAPPDATA\Android\Sdk\ndk\*\prebuilt\windows-x86_64\bin\make.exe" | Select-Object -Last 1
$git = (Get-Command git).Source
do { $git = Split-Path -Parent $git } until (-not $git -or (Test-Path "$git\usr\bin\bash.exe"))
$bash = Join-Path $git 'usr\bin\bash.exe'
foreach ($p in $vs, $make, $bash) { if (-not $p -or -not (Test-Path $p)) { throw "missing: $p" } }
cmd /c "`"$vs\VC\Auxiliary\Build\vcvars64.bat`" >nul && set" | ForEach-Object { $k, $v = $_ -split '=', 2; if ($v) { Set-Item "env:$k" $v } }
New-Item -ItemType Directory -Force $Build, $out | Out-Null
# Built inside a copy: the NDK's make doesn't understand the paths Git's bash gives to a folder elsewhere.
robocopy $Source $Build /E /XF *.o *.d *.lib *.a config.h config_components.h go.sh /XD ffbuild\.config /NFL /NDL /NJH /NJS /NP | Out-Null
if ($LASTEXITCODE -ge 8) { throw 'could not copy the source' }
$env:MSYS2_PATH_TYPE = 'inherit'
$env:CHERE_INVOKING = '1'
# FFmpeg's checks name their own source file, and with it this PC's user. The compiler leaves the folder out.
$env:CL = "-d1trimfile:$Build\"
$sh = @'
set -e
export PATH="/usr/bin:$PATH"
export PATH="$(cygpath "$CL_DIR"):/usr/bin:$(cygpath "$MAKE_DIR"):$PATH"
cd "$(cygpath "$BUILD_DIR")"
./configure --toolchain=msvc --arch=x86_64 --disable-x86asm --disable-inline-asm \
  --extra-cflags="-MT -guard:cf -experimental:deterministic -Brepro" --enable-static --disable-shared \
  --disable-everything --disable-programs --disable-doc --disable-network --disable-autodetect --disable-debug \
  --disable-avdevice --disable-avfilter --disable-swresample --enable-swscale \
  --enable-demuxer=flv,live_flv,mov,avi,rm,mxf \
  --enable-decoder=h264,hevc,vp6,vp6a,vp6f,vp8,vp9,flv,h263,mpeg1video,mpeg2video,mpeg4,msmpeg4v1,msmpeg4v2,msmpeg4v3,mjpeg,rv10,rv20,rv30,rv40,rv60,dnxhd,prores,jpeg2000,dvvideo,vc1,ffv1,rawvideo,v210 \
  --enable-parser=h264,hevc,vp8,vp9,h263,mpegvideo,mpeg4video,mjpeg,dnxhd,jpeg2000,vc1,prores
make -j"$(nproc)"
'@ -replace "`r", ''
$env:CL_DIR = Split-Path -Parent (Get-Command cl).Source # before Git's own "link"
$env:MAKE_DIR = $make.DirectoryName; $env:BUILD_DIR = $Build
$script = Join-Path $Build 'go.sh'
[IO.File]::WriteAllText($script, $sh)
& $bash $script
if ($LASTEXITCODE -ne 0) { throw 'the build failed' }
foreach ($l in 'avformat', 'avcodec', 'avutil', 'swscale') {
    Copy-Item "$Build\lib$l\$l.lib" "$out\$l.lib" -Force
    New-Item -ItemType Directory -Force "$out\include\lib$l" | Out-Null
    Copy-Item "$Build\lib$l\*.h" "$out\include\lib$l" -Force
}
Copy-Item "$Build\COPYING.LGPLv2.1" "$out\LICENSE.txt" -Force
Get-ChildItem $out -File | Select-Object Name, @{ n = 'MB'; e = { [math]::Round($_.Length / 1MB, 1) } } | Format-Table -AutoSize
