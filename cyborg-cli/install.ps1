# Cyborg CLI installer for Windows: downloads the self-contained bundle and writes a launcher.
#
#   irm https://raw.githubusercontent.com/Cyborg7-com/cyborg7-releases/main/cyborg-cli/install.ps1 | iex
#   & ([scriptblock]::Create((irm <same url>))) -Code CYB-XXXX-XXXX     # a workspace machine
#
# Layout (-Scope User, the default): %LOCALAPPDATA%\Programs\cyborg-cli\{app,bin\cyborg.cmd}.
# -Scope Machine (elevated): %ProgramFiles%\Cyborg CLI. The bundle ships its own node.exe, so
# no system Node is needed. Elevated, it also registers the \Cyborg\cyborg7-daemon boot task.
#
# Mirrors install.sh (same release repo, SHA256SUMS gate, staged swap, smoke test, install report).
# Source of truth: packages/cli/scripts/install/install.ps1. Errors throw, never `exit`: under
# `irm | iex` an exit would close the caller's PowerShell window.
[CmdletBinding()]
param(
  [string]$Version = 'latest',
  [string]$Code = '',
  [ValidateSet('User', 'Machine')][string]$Scope = 'User',
  [switch]$SkipService,
  [switch]$SkipPathUpdate,
  # `cyborg daemon update` hands off to this script and exits: its node.exe locks app\ until then.
  [int]$WaitForPid = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 downloads an order of magnitude slower while drawing a progress bar.
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$Repo = 'Cyborg7-com/cyborg7-releases'
# The same folder and name worker-service.ts and service-health-doctor.ts read.
$TaskFolder = '\Cyborg\'
$TaskName = 'cyborg7-daemon'
# cli-origin.ts HEADLESS_WINDOWS_LAUNCHER_MARKER: how `cyborg doctor` recognises this launcher.
$LauncherMarker = 'rem cyborg-headless-launcher v1'

function Step([string]$Message) { Write-Host "==> $Message" }
function Fail([string]$Message) { throw "error: $Message" }
# A directory just extracted (or a node.exe just run from it) can stay locked for a few seconds
# by antivirus scanning; a rename retries before it counts as failed.
function Rename-Retrying([string]$Path, [string]$NewName) {
  for ($i = 1; ; $i++) {
    try { Rename-Item -LiteralPath $Path -NewName $NewName -ErrorAction Stop; return }
    catch { if ($i -ge 15) { throw } ; Start-Sleep -Seconds 2 }
  }
}

function Test-Admin {
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# A native command with its exit code; stderr folded into the output. Local 'Continue': under
# 'Stop', Windows PowerShell 5.1 turns any stderr line of a native command into a terminating error.
function Invoke-Native([string]$Exe, [string[]]$Arguments, [switch]$StdoutOnly) {
  $ErrorActionPreference = 'Continue'
  $lines = if ($StdoutOnly) { & $Exe @Arguments 2>$null } else { & $Exe @Arguments 2>&1 | ForEach-Object { "$_" } }
  [pscustomobject]@{ Code = $LASTEXITCODE; Output = ($lines -join "`n").Trim() }
}

# https:// through Invoke-WebRequest; file:// or a plain path (CI mirrors) through Copy-Item.
function Get-Remote([string]$Url, [string]$OutFile) {
  if ($Url -match '^file://') { Copy-Item -LiteralPath ([Uri]$Url).LocalPath -Destination $OutFile; return }
  if ($Url -notmatch '^https?://') { Copy-Item -LiteralPath $Url -Destination $OutFile; return }
  Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $OutFile
}

if ($env:OS -ne 'Windows_NT') { Fail 'install.ps1 is for Windows; on Linux and macOS use install.sh' }
$archRaw = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
switch ($archRaw) {
  'AMD64' { $arch = 'x64' }
  'ARM64' { $arch = 'arm64' }
  default { Fail "unsupported arch: $archRaw" }
}
$platform = 'win32'

# A worker setup code (-Code, or env CYBORG_SETUP_CODE; legacy alias CYBORG_WORKER_CODE) makes
# the installer finish with `cyborg daemon join`: no account, no interactive claim.
$WorkerCode = $Code
if (-not $WorkerCode) { $WorkerCode = if ($env:CYBORG_SETUP_CODE) { $env:CYBORG_SETUP_CODE } else { "$env:CYBORG_WORKER_CODE" } }

$elevated = Test-Admin
if ($Scope -eq 'Machine') {
  if (-not $elevated) { Fail '-Scope Machine installs under Program Files: run it from an elevated PowerShell (Run as administrator)' }
  $defaultAppDir = Join-Path $env:ProgramFiles 'Cyborg CLI'
} else {
  $defaultAppDir = Join-Path $env:LOCALAPPDATA 'Programs\cyborg-cli'
}
$AppDir = if ($env:CYBORG_INSTALL_APP_DIR) { $env:CYBORG_INSTALL_APP_DIR } else { $defaultAppDir }
$BinDir = if ($env:CYBORG_INSTALL_BIN_DIR) { $env:CYBORG_INSTALL_BIN_DIR } else { Join-Path $AppDir 'bin' }
$SkipPath = $SkipPathUpdate -or $env:CYBORG_INSTALL_SKIP_PATH_UPDATE -eq '1'
$SkipTask = $SkipService -or $env:CYBORG_SKIP_SERVICE -eq '1'
# cmd.exe expands %VAR% inside the launcher, and Task Scheduler inside the command it runs.
foreach ($dir in @($AppDir, $BinDir)) {
  if ($dir -match '["%]') { Fail "install path must not contain % or a double quote: $dir" }
}
$Launcher = Join-Path $BinDir 'cyborg.cmd'

# What this install verified, left for the daemon's next boot (install-report.ts), as install.sh does.
$script:checksumVerified = $false
function Write-InstallReport([bool]$SmokeOk, [string]$Failure = '') {
  $reportDir = if ($env:PASEO_HOME) { $env:PASEO_HOME } else { Join-Path $env:USERPROFILE '.cyborg7' }
  $report = [ordered]@{ checksum_verified = $script:checksumVerified; smoke_ok = $SmokeOk; os = $platform; arch = $arch }
  if ($Failure) { $report.failure = $Failure }
  try {
    New-Item -ItemType Directory -Force -Path $reportDir | Out-Null
    [IO.File]::WriteAllText((Join-Path $reportDir 'install-report.json'), ($report | ConvertTo-Json -Compress) + "`n")
  } catch {
    Write-Warning "could not write $reportDir\install-report.json: $_"
  }
}
function Fail-Checksum([string]$Message) { Write-InstallReport $false 'checksum'; Fail $Message }

# Resolve the latest cyborg-cli-v* release from version.txt (the release repo also hosts
# desktop and mobile releases). Pin an exact version with -Version.
function Resolve-Version {
  if ($Version -in @('latest', 'stable', '')) {
    $raw = if ($env:CYBORG_RELEASES_RAW) { $env:CYBORG_RELEASES_RAW } else { "https://raw.githubusercontent.com/$Repo/main/cyborg-cli" }
    $file = Join-Path $tmp 'version.txt'
    try { Get-Remote "$raw/version.txt" $file } catch { Fail 'could not resolve the latest cyborg-cli release' }
    $resolvedVersion = (Get-Content -LiteralPath $file -Raw).Trim()
    if (-not $resolvedVersion) { Fail 'could not resolve the latest cyborg-cli release' }
    return $resolvedVersion
  }
  return $Version.TrimStart('v')
}

# The daemon tasks of this machine that run now: their node.exe locks app\, so they stop for the swap.
function Get-RunningTasks {
  Get-ScheduledTask -TaskPath $TaskFolder -ErrorAction SilentlyContinue | Where-Object { $_.State -eq 'Running' }
}

function Test-DaemonRunning {
  if (-not (Test-Path -LiteralPath $Launcher)) { return $false }
  $status = Invoke-Native $Launcher @('daemon', 'status', '--json') -StdoutOnly
  return $status.Output -match '"localDaemon": *"running"'
}

# The boot task for the default home (install.sh's systemd unit). S4U runs it at boot with nobody
# signed in and stores no password; registering one needs an administrator. True when registered.
function Register-DaemonTask {
  if ($SkipTask) { return $false }
  $existing = Get-ScheduledTask -TaskPath $TaskFolder -TaskName $TaskName -ErrorAction SilentlyContinue
  # An update (`cyborg daemon update` sets CYBORG_SKIP_RESTART=1) never creates a task that was not there.
  if ($env:CYBORG_SKIP_RESTART -eq '1' -and -not $existing) {
    Step "Update: no existing $TaskFolder$TaskName task, not creating one."
    return $false
  }
  if (-not $elevated) {
    Step 'Not elevated: skipping the boot task (the daemon will not start at boot).'
    Step 'Re-run this installer from an elevated PowerShell, or start it with:  cyborg daemon start'
    return $false
  }
  $account = if ($env:USERDOMAIN) { "$env:USERDOMAIN\$env:USERNAME" } else { $env:USERNAME }
  $action = New-ScheduledTaskAction -Execute $Launcher -Argument 'daemon start --replace --foreground'
  $trigger = New-ScheduledTaskTrigger -AtStartup
  $principal = New-ScheduledTaskPrincipal -UserId $account -LogonType S4U -RunLevel Limited
  $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
    -MultipleInstances IgnoreNew -Priority 5
  try {
    Register-ScheduledTask -TaskPath $TaskFolder -TaskName $TaskName -Action $action -Trigger $trigger `
      -Principal $principal -Settings $settings -Description 'Cyborg headless daemon' -Force | Out-Null
  } catch {
    Step "Could not register the boot task: $_"
    Step 'Start the daemon with:  cyborg daemon start'
    return $false
  }
  Step "Registered boot task $TaskFolder$TaskName (runs as $account, starts at boot without a login)"
  return $true
}

# PATH through the registry, so the %VARIABLE% entries already there stay unexpanded.
function Add-ToPath {
  if ($SkipPath) { return }
  if ($Scope -eq 'Machine') {
    $key = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
    $target = 'Machine'
  } else {
    $key = 'HKCU:\Environment'
    $target = 'User'
  }
  $current = (Get-Item -LiteralPath $key).GetValue('Path', '', 'DoNotExpandEnvironmentNames')
  $entries = @("$current" -split ';' | Where-Object { $_ })
  if ($entries -notcontains $BinDir) {
    Set-ItemProperty -LiteralPath $key -Name Path -Type ExpandString -Value ((@($entries) + $BinDir) -join ';')
    # Setting any variable through .NET broadcasts WM_SETTINGCHANGE, so new windows see the PATH.
    [Environment]::SetEnvironmentVariable('CYBORG_INSTALL_PATH_REFRESH', '1', $target)
    [Environment]::SetEnvironmentVariable('CYBORG_INSTALL_PATH_REFRESH', $null, $target)
    Step "Added $BinDir to the $target PATH"
  }
  if (($env:Path -split ';') -notcontains $BinDir) { $env:Path = "$env:Path;$BinDir" }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("cyborg-install-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
# Staged on the same volume as app\ so the final swap is a rename, not a copy.
$stage = Join-Path $AppDir '.staging'
$appNew = Join-Path $AppDir 'app.new'
$app = Join-Path $AppDir 'app'
$appPrev = Join-Path $AppDir 'app.prev'
$stoppedTasks = @()
$daemonWasRunning = $false

try {
  $resolved = Resolve-Version
  $archive = "cyborg-cli-$resolved-$platform-$arch.zip"
  $baseUrl = if ($env:CYBORG_INSTALL_BASE_URL) { $env:CYBORG_INSTALL_BASE_URL } else { "https://github.com/$Repo/releases/download/cyborg-cli-v$resolved" }

  Step "Installing Cyborg CLI $resolved ($platform-$arch)"
  Step "Downloading $archive"
  $zip = Join-Path $tmp $archive
  try { Get-Remote "$baseUrl/$archive" $zip } catch { Fail "could not download $archive (does cyborg-cli $resolved publish a Windows bundle?) - the current install is unchanged" }

  # No Windows bundle predates SHA256SUMS, so a missing, unlisted or mismatching sum never installs.
  $sums = Join-Path $tmp 'SHA256SUMS'
  try { Get-Remote "$baseUrl/SHA256SUMS" $sums } catch { Fail-Checksum "could not download SHA256SUMS for cyborg-cli $resolved - the current install is unchanged" }
  $expected = $null
  foreach ($line in Get-Content -LiteralPath $sums) {
    $parts = $line.Trim() -split '\s+', 2
    if ($parts.Count -eq 2 -and ($parts[1] -eq $archive -or $parts[1] -eq "*$archive")) { $expected = $parts[0].ToLowerInvariant(); break }
  }
  if (-not $expected) { Fail-Checksum "SHA256SUMS has no entry for $archive - the current install is unchanged" }
  $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $zip).Hash.ToLowerInvariant()
  if ($actual -ne $expected) { Fail-Checksum "checksum mismatch for $archive (expected $expected, got $actual) - the current install is unchanged" }
  Step "Verified sha256 $actual"
  $script:checksumVerified = $true

  # Extract and prove the new bundle runs BEFORE touching the installed app.
  Step "Extracting to $AppDir"
  New-Item -ItemType Directory -Force -Path $AppDir | Out-Null
  foreach ($dir in @($stage, $appNew)) { if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force } }
  try { Expand-Archive -LiteralPath $zip -DestinationPath $stage -Force } catch { Fail "could not extract $archive - the current install is unchanged" }
  if (-not (Test-Path -LiteralPath (Join-Path $stage 'app\dist\cyborg.js'))) { Fail 'bundle missing app\dist\cyborg.js - the current install is unchanged' }
  if (-not (Test-Path -LiteralPath (Join-Path $stage 'app\node\node.exe'))) { Fail 'bundle missing app\node\node.exe - the current install is unchanged' }
  Move-Item -LiteralPath (Join-Path $stage 'app') -Destination $appNew
  $probe = Invoke-Native (Join-Path $appNew 'node\node.exe') @((Join-Path $appNew 'dist\cyborg.js'), '--version')
  if ($probe.Code -ne 0) { Fail 'the new bundle failed to run --version - the current install is unchanged' }

  if ($WaitForPid -gt 0) {
    $updater = Get-Process -Id $WaitForPid -ErrorAction SilentlyContinue
    if ($updater) {
      Step "Waiting for the updating cyborg process ($WaitForPid) to exit"
      if (-not $updater.WaitForExit(120000)) { Fail "process $WaitForPid still runs after 2 minutes - the current install is unchanged" }
    }
  }

  # A running daemon's node.exe locks app\: stop it (and every running \Cyborg\ task) for the swap.
  # They come back in `finally`, on the new build when the swap worked, on the old one otherwise.
  if (Test-Path -LiteralPath $app) {
    $stoppedTasks = @(Get-RunningTasks)
    foreach ($task in $stoppedTasks) { Stop-ScheduledTask -InputObject $task }
    $daemonWasRunning = Test-DaemonRunning
    if ($daemonWasRunning) { Invoke-Native $Launcher @('daemon', 'stop') | Out-Null }
  }

  # Swap: the previous app is kept as app.prev (what `cyborg daemon update` rolls back to).
  if (Test-Path -LiteralPath $appPrev) { Remove-Item -LiteralPath $appPrev -Recurse -Force }
  if (Test-Path -LiteralPath $app) {
    try { Rename-Retrying $app 'app.prev' } catch { Fail "could not move the installed app aside (a cyborg process still runs from it?) - the current install is unchanged: $($_.Exception.Message)" }
  }
  try {
    Rename-Retrying $appNew 'app'
  } catch {
    $why = $_.Exception.Message
    if (Test-Path -LiteralPath $appPrev) { Rename-Retrying $appPrev 'app' }
    Fail "could not move the new bundle into place - restored the previous install: $why"
  }

  Step "Writing launcher to $Launcher"
  New-Item -ItemType Directory -Force -Path $BinDir | Out-Null
  # cmd.exe reads a batch file in the OEM code page, so a non-ASCII profile path must be written in it.
  $oem = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
  $launcherLines = @(
    '@echo off',
    $LauncherMarker,
    "if not defined CYBORG7_DOCS_DIR set ""CYBORG7_DOCS_DIR=$app\packages\docs\src\content\docs""",
    """$app\node\node.exe"" ""$app\dist\cyborg.js"" %*",
    'exit /b %errorlevel%'
  )
  [IO.File]::WriteAllText($Launcher, (($launcherLines -join "`r`n") + "`r`n"), $oem)

  # Smoke test through the launcher users run: it must print the version just installed.
  $smoke = (Invoke-Native $Launcher @('--version') -StdoutOnly).Output
  if ($smoke -ne $resolved) {
    Write-InstallReport $false 'smoke'
    if (Test-Path -LiteralPath $appPrev) {
      Rename-Item -LiteralPath $app -NewName 'app.new'
      Rename-Item -LiteralPath $appPrev -NewName 'app'
      Fail "smoke test failed: '$Launcher --version' printed '$smoke', expected '$resolved' - restored the previous install"
    }
    Fail "smoke test failed: '$Launcher --version' printed '$smoke', expected '$resolved'"
  }
  Step "Smoke test passed: cyborg --version = $smoke"
  Write-InstallReport $true

  Add-ToPath

  # With a setup code the machine joins BEFORE its daemon starts, so it boots with the new login
  # (install.sh starts first and asks for a restart). The code goes by environment, never argv.
  $joined = $null
  if ($WorkerCode) {
    Step 'Joining the workspace with the provided setup code...'
    $env:CYBORG_SETUP_CODE = $WorkerCode
    try { $join = Invoke-Native $Launcher @('daemon', 'join') } finally { Remove-Item Env:CYBORG_SETUP_CODE -ErrorAction SilentlyContinue }
    $joined = $join.Code -eq 0
    if ($join.Output) { Write-Host $join.Output }
  }

  $taskRegistered = Register-DaemonTask
  if ($taskRegistered) {
    # --replace in the task's command takes over any daemon started by hand.
    Start-ScheduledTask -TaskPath $TaskFolder -TaskName $TaskName
    $stoppedTasks = @($stoppedTasks | Where-Object { -not ($_.TaskPath -eq $TaskFolder -and $_.TaskName -eq $TaskName) })
    Step "Started $TaskFolder$TaskName"
  } elseif ($daemonWasRunning -and $env:CYBORG_SKIP_RESTART -ne '1') {
    $restart = Invoke-Native $Launcher @('daemon', 'start')
    if ($restart.Code -ne 0) { Step 'Could not restart the daemon - run: cyborg daemon start' }
  }
  $daemonWasRunning = $false # handled above; `finally` restarts it only when the install stopped short

  Step "Done. Open a new terminal so PATH picks up $BinDir"
  if ($taskRegistered) {
    Step "The headless daemon is the boot task $TaskFolder$TaskName - it starts at boot without a login."
    Step 'Check it with:  cyborg daemon doctor'
  } else {
    Step 'Then run a headless agent host with:  cyborg daemon start --foreground'
  }

  if ($null -ne $joined) {
    if ($joined) {
      Step 'Joined. Verify with:  cyborg daemon doctor'
    } else {
      Step 'Join FAILED. Codes are single-use and expire after 24 hours -'
      Step 'ask your workspace admin for a new code, then run:'
      Step '  cyborg daemon join --code CYB-XXXX-XXXX'
    }
    return
  }

  # An installed daemon is invisible to every workspace until it is CLAIMED.
  Write-Host ''
  Step 'Next - connect this machine to your workspace:'
  Step '  1. cyborg login --email you@example.com'
  Step '  2. cyborg daemon claim        # attaches this daemon to your account'
  Step '  3. cyborg daemon restart      # the relay is resolved at boot'
  Step '  4. cyborg daemon doctor       # verify: online + claimed'
  Write-Host ''
  Step 'Until it is claimed the daemon runs, but does NOT appear in any workspace.'
  Step 'Full guide: https://cyborg7.com/docs/how-to/add-a-daemon/'
} finally {
  # A daemon started by hand and stopped for the swap comes back on whatever build is in place.
  if ($daemonWasRunning -and $env:CYBORG_SKIP_RESTART -ne '1') {
    try { Invoke-Native $Launcher @('daemon', 'start') | Out-Null } catch { Write-Warning "could not restart the daemon - run: cyborg daemon start" }
  }
  foreach ($task in $stoppedTasks) {
    try { Start-ScheduledTask -InputObject $task } catch { Write-Warning "could not restart $($task.TaskPath)$($task.TaskName): $_" }
  }
  foreach ($dir in @($tmp, $stage, $appNew)) {
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
  }
}
