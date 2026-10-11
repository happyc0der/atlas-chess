# SPDX-License-Identifier: GPL-3.0-or-later
<#
.SYNOPSIS
Build the Atlas SDK at chess's pin and chess against it on a Windows machine with a GPU, run chess's
GPU cases there, and say plainly whether they passed.
.DESCRIPTION
A copy of atlas-engine's tools/ci/windows_gpu.ps1 (M32), which explains the two sessions: the
build runs from SSH in session 0, and the cases run in the logged-in user's desktop session through
a scheduled task, run once, waited on and deleted, because session 0's display has no scaling and
the bug the click case exists for lives in the scaling. The desktop must be unlocked.

Two trees: C:\src\atlas-chess at the commit asked for, and C:\src\atlas-chess-sdk at that commit's
atlas.ref, both checked out by tools/ci/windows_gpu.sh. The SDK is reconfigured every run, because
the engine records its commit when it is configured.

What fails the run, each said by name: a gpu case that fails or is skipped, or fewer than two of
them; a device that is not Vulkan; a Vulkan validation error; a missing screenshot; and a binary
whose --version does not name the pin, or says -dirty.
#>
param(
    [ValidateSet("windows-msvc-debug", "windows-msvc-release")]
    [string]$Preset = "windows-msvc-debug",
    [ValidateSet("All", "Desktop")]
    [string]$Phase = "All",
    [string]$Out = "C:\src\chess-gpu-out",
    [int]$TimeoutMinutes = 20
)
# Continue, not Stop: Windows PowerShell 5.1 turns a native command's stderr into a terminating
# error under Stop. Exit codes decide instead.
$ErrorActionPreference = "Continue"
$Repo = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$Sdk = "C:\src\atlas-chess-sdk"
$Task = "AtlasChessWindowsGpu"

function Enter-Toolchain {
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (-not $vs) { throw "no Visual Studio with the C++ toolset" }
    Import-Module (Join-Path $vs "Common7\Tools\Microsoft.VisualStudio.DevShell.dll")
    Enter-VsDevShell -VsInstallPath $vs -SkipAutomaticLocation -DevCmdArguments "-arch=x64 -host_arch=x64" | Out-Null
    $cmakeTools = Join-Path $vs "Common7\IDE\CommonExtensions\Microsoft\CMake"
    $env:Path = "$cmakeTools\CMake\bin;$cmakeTools\Ninja;" + $env:Path
    # Forward slashes, which CMake reads on every system.
    $env:ATLAS_PREFIX = "C:/src/atlas-chess-sdk/build/$Preset/install"
    $env:ATLAS_DEPS = "C:/src/atlas-chess-sdk/build/$Preset/vcpkg_installed/x64-windows"
}

function Invoke-DesktopPhase {
    Enter-Toolchain
    Set-Location $Repo
    "session $((Get-Process -Id $PID).SessionId), interactive $([Environment]::UserInteractive)" |
        Out-File (Join-Path $Out "desktop.txt")
    ctest --preset "$Preset-gpu" -L gpu -V --output-junit (Join-Path $Out "gpu.xml") *> (Join-Path $Out "gpu.log")
    "ctest exit $LASTEXITCODE" | Out-File (Join-Path $Out "desktop.txt") -Append
    & (Join-Path $Repo "build\$Preset\bin\atlas_chess.exe") --frames 20 --screenshot (Join-Path $Out "chess.ppm") *> (Join-Path $Out "chess.log")
    "chess exit $LASTEXITCODE" | Out-File (Join-Path $Out "desktop.txt") -Append
    "done" | Out-File (Join-Path $Out "desktop.txt") -Append
}

function Invoke-InDesktopSession {
    $user = (Get-CimInstance Win32_ComputerSystem).UserName
    if (-not $user) { return "nobody is logged in at the desktop" }
    $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Phase Desktop -Preset $Preset -Out `"$Out`""
    $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $arguments
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
    try {
        Register-ScheduledTask -TaskName $Task -Action $action -Principal $principal -Force -ErrorAction Stop | Out-Null
    } catch {
        return "could not register the task for ${user}: $($_.Exception.Message)"
    }
    try {
        Start-ScheduledTask -TaskName $Task -ErrorAction Stop
        Start-Sleep -Seconds 5
        $started = Get-Date
        while ((Get-ScheduledTask -TaskName $Task).State -in "Running", "Queued") {
            if (((Get-Date) - $started).TotalMinutes -gt $TimeoutMinutes) {
                Stop-ScheduledTask -TaskName $Task
                return "timed out after $TimeoutMinutes minutes"
            }
            Start-Sleep -Seconds 5
        }
        return "ran for $user, task result $((Get-ScheduledTaskInfo -TaskName $Task).LastTaskResult)"
    } catch {
        return "could not run the task: $($_.Exception.Message)"
    } finally {
        Unregister-ScheduledTask -TaskName $Task -Confirm:$false -ErrorAction SilentlyContinue
    }
}

if ($Phase -eq "Desktop") {
    Invoke-DesktopPhase
    exit 0
}

# ---------------------------------------------------------------------------- from SSH
# Both scripts use the desktop session; two at once would close each other's windows.
if (Get-ScheduledTask -TaskName "AtlasWindowsGpu" -ErrorAction SilentlyContinue) {
    "atlas-engine's GPU run is registered on this machine; not starting until it has finished"
    exit 2
}
$problems = New-Object System.Collections.Generic.List[string]
if (Test-Path $Out) { Remove-Item -Recurse -Force $Out }
New-Item -ItemType Directory -Force $Out | Out-Null
Enter-Toolchain

Set-Location $Repo
$commit = (git rev-parse --short=12 HEAD)
$pin = (Get-Content (Join-Path $Repo "atlas.ref") -Raw).Trim()
"atlas-chess $commit, pin $($pin.Substring(0, 12)), preset $Preset, on $env:COMPUTERNAME"

Set-Location $Sdk
cmake --preset $Preset -DATLAS_BUILD_TESTS=OFF *> (Join-Path $Out "sdk-configure.log")
if ($LASTEXITCODE -ne 0) { "SDK configure failed; see $Out\sdk-configure.log"; exit 1 }
cmake --build --preset $Preset *> (Join-Path $Out "sdk-build.log")
if ($LASTEXITCODE -ne 0) { "SDK build failed; see $Out\sdk-build.log"; exit 1 }
python tools\sdk.py $Preset *> (Join-Path $Out "sdk-install.log")
if ($LASTEXITCODE -ne 0) { "SDK install failed; see $Out\sdk-install.log"; exit 1 }
"SDK installed at $(git rev-parse --short=12 HEAD)"

Set-Location $Repo
cmake --preset $Preset --fresh *> (Join-Path $Out "configure.log")
if ($LASTEXITCODE -ne 0) { "configure failed; see $Out\configure.log"; exit 1 }
cmake --build --preset $Preset *> (Join-Path $Out "build.log")
if ($LASTEXITCODE -ne 0) { "build failed; see $Out\build.log"; exit 1 }
$version = (& (Join-Path $Repo "build\$Preset\bin\atlas_chess.exe") --version)
"built: $version"
if ($version -notlike "*($($pin.Substring(0, 12)))*") { $problems.Add("--version does not name the pin: $version") }
if ($version -like "*-dirty*") { $problems.Add("--version says the SDK tree was dirty: $version") }

"desktop session: " + (Invoke-InDesktopSession)
$desktop = Join-Path $Out "desktop.txt"
if (-not (Test-Path $desktop) -or -not (Select-String -Path $desktop -Pattern "^done" -Quiet)) {
    $problems.Add("the desktop phase did not finish: is the user logged in and the desktop unlocked?")
} else {
    Get-Content $desktop | Where-Object { $_ -ne "done" } | ForEach-Object { "  $_" }
}

# CTest's own report rather than its summary line, which counts a skip as a pass.
$report = Join-Path $Out "gpu.xml"
if (Test-Path $report) {
    [xml]$junit = Get-Content $report
    $cases = @($junit.SelectNodes("//testcase"))
    $failed = @($cases | Where-Object { $_.SelectSingleNode("failure") -or $_.SelectSingleNode("error") })
    $skipped = @($cases | Where-Object { $_.SelectSingleNode("skipped") })
    "gpu cases: $($cases.Count) run, $($failed.Count) failed, $($skipped.Count) skipped"
    if ($cases.Count -lt 2) { $problems.Add("$($cases.Count) gpu case(s) ran; chess has two") }
    foreach ($case in $failed) { $problems.Add("failed: $($case.name)") }
    foreach ($case in $skipped) { $problems.Add("skipped, which here means no device: $($case.name)") }
} else {
    $problems.Add("no test report at $report")
}

$logs = Get-ChildItem $Out -Filter *.log | ForEach-Object FullName
$backends = @(Select-String -Path $logs -Pattern "graphics device ready: backend=(\w+)" |
    ForEach-Object { $_.Matches[0].Groups[1].Value } | Sort-Object -Unique)
"backends seen: " + ($(if ($backends) { $backends -join ", " } else { "none" }))
if (-not $backends) { $problems.Add("no graphics device came up") }
foreach ($backend in $backends) {
    if ($backend -ne "vulkan") { $problems.Add("a device came up on $backend, not vulkan") }
}
$validationErrors = @(Select-String -Path $logs -Pattern "Validation Error|VUID-")
"validation errors: $($validationErrors.Count)"
foreach ($line in ($validationErrors | Select-Object -First 5)) {
    $problems.Add("validation: $($line.Line.Trim())")
}
$shot = Join-Path $Out "chess.ppm"
if (-not (Test-Path $shot) -or (Get-Item $shot).Length -eq 0) {
    $problems.Add("no screenshot: chess.ppm")
} else {
    "screenshot: $shot ($((Get-Item $shot).Length) bytes)"
}

if ($problems.Count -gt 0) {
    "FAILED:"
    foreach ($problem in $problems) { "  $problem" }
    exit 1
}
"windows gpu: passed on $commit"
exit 0
