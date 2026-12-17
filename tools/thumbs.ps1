# Builds the two files behind Explorer's pictures, in target\thumbs:
#   doga-thumbs.dll   what Windows loads (thumbs\src, Rust)
#   doga-thumbs.exe   reads the video, without any rights (thumbs\decoder.c with vendor\thumbs)
# vendor\thumbs comes from tools\thumbs-engine.ps1, once. build-installer.ps1 runs this one by itself.
param([string]$Root = (Split-Path $PSScriptRoot -Parent))
$ErrorActionPreference = 'Stop'
$out = "$Root\target\thumbs"; $eng = "$Root\vendor\thumbs"
if (-not (Test-Path "$eng\avcodec.lib")) { throw 'vendor\thumbs is missing: run tools\thumbs-engine.ps1 first' }
New-Item -ItemType Directory -Force $out, "$out\obj" | Out-Null
$version = (Select-String -Path "$Root\Cargo.toml" -Pattern '^version\s*=\s*"([^"]+)"').Matches[0].Groups[1].Value
if ((Select-String -Path "$Root\thumbs\Cargo.toml" -Pattern '^version\s*=\s*"([^"]+)"').Matches[0].Groups[1].Value -ne $version) { throw "thumbs\Cargo.toml isn't at $version" }

$before = $env:CARGO_ENCODED_RUSTFLAGS
Push-Location "$Root\thumbs"
try {
  $env:CARGO_ENCODED_RUSTFLAGS = "--remap-path-prefix=$env:USERPROFILE=~", "--remap-path-prefix=$Root=.", '-Ctarget-feature=+crt-static', '-Ccontrol-flow-guard' -join [char]0x1f
  cargo build --release --target-dir "$out\cargo"
  if ($LASTEXITCODE -ne 0) { throw 'cargo build failed' }
  Copy-Item "$out\cargo\release\doga_thumbs.dll" "$out\doga-thumbs.dll" -Force
} finally { $env:CARGO_ENCODED_RUSTFLAGS = $before; Pop-Location }

$vs = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
$saved = @{}; Get-ChildItem env: | ForEach-Object { $saved[$_.Name] = $_.Value }
Push-Location "$Root\thumbs"
try {
  cmd /c "`"$vs\VC\Auxiliary\Build\vcvars64.bat`" >nul 2>nul && set" | ForEach-Object { $k, $v = $_ -split '=', 2; if ($v) { Set-Item "env:$k" $v } }
  # relative paths, so nothing of this PC's folders gets into the program
  $numbers = $version.Replace('.', ',') + ',0'; $o = '..\target\thumbs'; $e = '..\vendor\thumbs'
  # (the version as text goes in by a file: no quotes to get through)
  [IO.File]::WriteAllText("$Root\target\thumbs\obj\version.h", "#define DOGA_NUMBERS $numbers`n#define DOGA_VERSION `"$version`"`n")
  rc /nologo /I"$o\obj" /fo "$o\obj\decoder.res" decoder.rc
  if ($LASTEXITCODE -ne 0) { throw 'decoder.rc' }
  cl /nologo /c /O2 /W3 /wd4244 /wd4267 /MT /GS /guard:cf /std:c17 /utf-8 /experimental:deterministic /Brepro /D_CRT_SECURE_NO_WARNINGS /I"$e\include" /Fo"$o\obj\decoder.obj" decoder.c
  if ($LASTEXITCODE -ne 0) { throw 'decoder.c' }
  link /nologo /OUT:"$o\doga-thumbs.exe" /SUBSYSTEM:WINDOWS /ENTRY:mainCRTStartup /DYNAMICBASE /HIGHENTROPYVA /NXCOMPAT /GUARD:CF /CETCOMPAT /DEPENDENTLOADFLAG:0x800 /OPT:REF /OPT:ICF /Brepro /MANIFEST:NO "$o\obj\decoder.obj" "$o\obj\decoder.res" "$e\avformat.lib" "$e\avcodec.lib" "$e\swscale.lib" "$e\avutil.lib" bcrypt.lib
  if ($LASTEXITCODE -ne 0) { throw 'doga-thumbs.exe' }
} finally {
  Pop-Location
  Get-ChildItem env: | Where-Object { -not $saved.ContainsKey($_.Name) } | ForEach-Object { Remove-Item "env:$($_.Name)" }
  foreach ($k in $saved.Keys) { Set-Item "env:$k" $saved[$k] }
}
foreach ($f in 'doga-thumbs.dll', 'doga-thumbs.exe') {
  $text = [Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes("$out\$f"))
  if ($text -match '(?i)vcruntime140|api-ms-win-crt') { throw "$f needs the Visual C++ runtime" }
  if ($text -match [regex]::Escape($env:USERPROFILE) -or $text -match [regex]::Escape($env:USERPROFILE.Replace('\', '/'))) { throw "$f contains $env:USERPROFILE" }
  "$f  {0:N2} MB" -f ((Get-Item "$out\$f").Length / 1MB)
}
