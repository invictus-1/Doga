# Builds Dōga for Android (arm64) and, with -Install, puts it on the phone over adb.
#
#   .\android\build.ps1 [-Release] [-Install] [-Run]
#
# Needs: the engine in vendor\android\arm64-v8a (android\engine.ps1), the Android SDK with
# NDK 28.2 in %LOCALAPPDATA%\Android\Sdk, JDK 21 (Adoptium), Rust's aarch64-linux-android target.
param([switch]$Release, [switch]$Install, [switch]$Run)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$here = $PSScriptRoot
$sdk = Join-Path $env:LOCALAPPDATA 'Android\Sdk'
$ndk = Join-Path $sdk 'ndk\28.2.13676358'
$env:ANDROID_HOME = $sdk
$jdk = Get-ChildItem 'C:\Program Files\Eclipse Adoptium' -Directory -Filter 'jdk-21*' | Select-Object -First 1
if ($jdk) { $env:JAVA_HOME = $jdk.FullName }
$adb = Join-Path $sdk 'platform-tools\adb.exe'
$engine = Join-Path $root 'vendor\android\arm64-v8a'
if (-not (Test-Path (Join-Path $engine 'libmpv.so'))) { throw "no engine in ${engine}: run android\engine.ps1 first" }
if ($Release) {
    # the release key stays outside the repo (see app\build.gradle.kts)
    $key = if ($env:DOGA_ANDROID_KEYSTORE) { $env:DOGA_ANDROID_KEYSTORE } else { Join-Path $env:USERPROFILE '.doga-release\android-release.jks' }
    if (-not (Test-Path $key) -or -not (Test-Path ($key -replace '\.jks$', '.pass'))) { throw "no release key at ${key} (and its .pass beside it)" }
}

# 1. native half (Rust)
$env:CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER = Join-Path $ndk 'toolchains\llvm\prebuilt\windows-x86_64\bin\aarch64-linux-android28-clang.cmd'
cargo build --release --target aarch64-linux-android --manifest-path (Join-Path $here 'core\Cargo.toml')
if ($LASTEXITCODE -ne 0) { throw "cargo failed" }

# 2. libraries and the UI into the app
$jni = Join-Path $here 'app\src\main\jniLibs\arm64-v8a'
New-Item -ItemType Directory -Force $jni | Out-Null
Copy-Item (Join-Path $engine '*.so') $jni -Force
Copy-Item (Join-Path $here 'core\target\aarch64-linux-android\release\libdoga.so') $jni -Force
$assets = Join-Path $here 'app\src\main\assets\ui'
New-Item -ItemType Directory -Force $assets | Out-Null
foreach ($f in 'doga.lua', 'kit.lua', 'words.lua', 'input.conf') { Copy-Item (Join-Path $root "ui\$f") $assets -Force }
foreach ($d in 'fonts', 'lang', 'licenses') { Copy-Item (Join-Path $root "ui\$d") $assets -Recurse -Force }
foreach ($f in 'LICENSE', 'ADDITIONAL-TERMS.md', 'THIRD_PARTY.md') { Copy-Item (Join-Path $root $f) (Join-Path $assets 'licenses') -Force }
if ($Release) {
    # a release is published: no user names from this PC or from WSL in what ships
    $names = @("\$env:USERNAME\", "/$env:USERNAME/")
    $wslUser = try { (wsl --exec whoami 2>$null) } catch { $null }
    if ($wslUser) { $names += "/home/$($wslUser.Trim())/" }
    foreach ($f in Get-ChildItem $jni -Filter '*.so') {
        $text = [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($f.FullName))
        foreach ($n in $names) { if ($text.IndexOf($n, [StringComparison]::OrdinalIgnoreCase) -ge 0) { throw "$($f.Name) holds a user name: rerun android\engine.ps1" } }
    }
}

# 3. the APK
Push-Location $here
try {
    $task = if ($Release) { 'assembleRelease' } else { 'assembleDebug' }
    & .\gradlew.bat $task --console=plain -q
    if ($LASTEXITCODE -ne 0) { throw "gradle failed" }
} finally { Pop-Location }
$kind = if ($Release) { 'release' } else { 'debug' }
$apk = Join-Path $here "app\build\outputs\apk\$kind\app-$kind.apk"
"{0}  {1:N1} MB" -f $apk, ((Get-Item $apk).Length / 1MB)
if ($Release) {
    # the name phones look for in a GitHub release (Updater.kt): Doga-<version>.apk, beside the Windows files
    $version = (Select-String -Path (Join-Path $root 'Cargo.toml') -Pattern '^version = "(.+)"' | Select-Object -First 1).Matches[0].Groups[1].Value
    $dist = Join-Path $root 'dist'
    New-Item -ItemType Directory -Force $dist | Out-Null
    $out = Join-Path $dist "Doga-$version.apk"
    Copy-Item $apk $out -Force
    "release: $out"
}

if ($Install -or $Run) {
    & $adb install -r $apk
    if ($LASTEXITCODE -ne 0) { throw "adb install failed" }
}
if ($Run) {
    & $adb shell am start -n io.github.invictus1.doga/.MainActivity | Out-Null
}
