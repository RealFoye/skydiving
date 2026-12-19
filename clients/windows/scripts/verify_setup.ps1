# Build Skydiving for Windows from this checkout and run its offline self-check.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File clients\windows\scripts\verify_setup.ps1
#
# Run it from anywhere inside the repository. It only builds into
# clients\target and runs a test that drives its own hidden window and
# temporary files: no microphone, screen capture, model key, network
# besides Cargo's locked downloads, or system setting.
#
# Ends with "Windows build verified." (exit 0) or "FAIL: ..." with a fix
# (exit 1). Works in Windows PowerShell 5.1 and PowerShell 7.

$root = (Resolve-Path (Join-Path $PSScriptRoot "..\..\..")).Path
Set-Location $root
$manifest = "clients\Cargo.toml"

function Fail([string]$why, [string]$fix) {
    Write-Host "FAIL: $why"
    Write-Host "Fix:  $fix"
    exit 1
}

function Ok([string]$what) {
    Write-Host "ok    $what"
}

if (-not (Test-Path $manifest)) {
    Fail "clients\Cargo.toml is missing under $root" "Run this script from a full clone or ZIP of https://github.com/RealFoye/skydiving."
}

# 1. Windows 11 x64
if (-not [Environment]::Is64BitOperatingSystem) {
    Fail "64-bit Windows is required" "Use Windows 11 x64."
}
$build = [Environment]::OSVersion.Version.Build
if ($build -lt 22000) {
    Fail "Windows 11 is required (this is build $build)" "Use Windows 11 x64 (build 22000 or newer)."
}
Ok "Windows build $build, x64"

# 2. Rust with the MSVC toolchain
if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
    Fail "cargo is not on PATH" "Install Rust from https://rustup.rs (default x86_64-pc-windows-msvc toolchain), then open a new PowerShell window."
}
$hostLine = (& rustc -vV) | Where-Object { $_ -like "host:*" }
$triple = ($hostLine -replace "^host:\s*", "").Trim()
if ($triple -ne "x86_64-pc-windows-msvc") {
    Fail "Rust targets $triple" "Run: rustup default stable-x86_64-pc-windows-msvc"
}
Ok ((& rustc --version) + " ($triple)")

# 3. Release build of the app
Write-Host "....  building skydiving.exe (the first build downloads locked crates and takes a few minutes)"
& cargo build --release --locked --manifest-path $manifest -p freefall-windows --bin skydiving
if ($LASTEXITCODE -ne 0) {
    Fail "cargo build failed (exit $LASTEXITCODE)" "If the error mentions link.exe or a Windows SDK, install Visual Studio 2022 Build Tools with 'Desktop development with C++' (it includes the Windows SDK). If a download failed, check the network and run this script again. Otherwise report the last 30 lines without personal paths."
}
$exe = Join-Path $root "clients\target\release\skydiving.exe"
if (-not (Test-Path $exe)) {
    Fail "the build finished but $exe is missing" "Run this script again; report it if the file is still missing."
}
Ok "built $exe"

# 4. Offline self-check: hidden practice controls and temporary documents
Write-Host "....  running the offline self-check"
& cargo test --release --locked --manifest-path $manifest -p freefall-windows --test writer_preview
if ($LASTEXITCODE -ne 0) {
    Fail "the offline self-check failed (exit $LASTEXITCODE)" "Do not change the source to get past it. Report the failing test name and the last 30 lines without personal paths."
}
Ok "offline self-check passed"

Write-Host ""
Write-Host "App:   $exe"
Write-Host "Open:  double-click it, or run: Start-Process '$exe'"
Write-Host "Try:   press Ctrl+Alt+S, choose One window -> Practice, select the practice window, pick Local mode and enter: type Meeting tomorrow then check Mark important then click Search"
Write-Host "Windows build verified."
exit 0
