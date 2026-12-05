# Copies the Android engine (libmpv + FFmpeg, built in WSL with mpv-android's build scripts)
# into vendor\android\arm64-v8a, stripped. Run after building the engine:
#
#   (in WSL) cd <build>/mpv-android/buildscripts && ./download.sh && ./buildall.sh --arch arm64 mpv
#   .\android\engine.ps1 [-Build '~/doga-android']
#
# The build needs Meson 1.11 or newer (newer than Ubuntu 24.04's).
param([string]$Build = '~/doga-android', [string]$Distro = 'Ubuntu')
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$out = Join-Path $root 'vendor\android\arm64-v8a'
New-Item -ItemType Directory -Force $out | Out-Null
$to = (wsl -d $Distro --exec wslpath -a ($out -replace '\\', '/')).Trim()
$bs = "$Build/mpv-android/buildscripts"
$strip = "$bs/sdk/android-ndk-r30/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip"
$libs = 'libavcodec.so libavdevice.so libavfilter.so libavformat.so libavutil.so libswresample.so libswscale.so libmpv.so'
$sh = "set -e; cd $bs; for f in $libs; do $strip --strip-unneeded -o '$to'/`$f prefix/arm64/lib/`$f; done; " +
      "cp sdk/android-ndk-r30/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/lib/aarch64-linux-android/libc++_shared.so '$to'/; " +
      "git -C deps/mpv describe --tags --always > '$to'/mpv-version.txt; git -C deps/ffmpeg describe --tags --always > '$to'/ffmpeg-version.txt"
wsl -d $Distro --exec bash -c $sh
if ($LASTEXITCODE -ne 0) { throw "copying the engine failed" }
# FFmpeg and mpv keep their configure lines (and libplacebo a header path) as text, and those name
# the WSL user's home. These libraries ship in the APK, so the name is overwritten with x's of the
# same length: only those strings change, nothing in the files moves.
$user = (wsl -d $Distro --exec whoami).Trim()
$latin1 = [Text.Encoding]::GetEncoding(28591) # Latin-1 (works in Windows PowerShell 5.1 too)
$find, $put = "/home/$user/", ("/home/" + ('x' * $user.Length) + "/")
foreach ($f in Get-ChildItem $out -Filter '*.so') {
    $text = $latin1.GetString([IO.File]::ReadAllBytes($f.FullName))
    if ($text.Contains($find)) { [IO.File]::WriteAllBytes($f.FullName, $latin1.GetBytes($text.Replace($find, $put))) }
}
Get-ChildItem $out | Select-Object Name, @{ n = 'MB'; e = { [math]::Round($_.Length / 1MB, 1) } } | Format-Table -AutoSize
