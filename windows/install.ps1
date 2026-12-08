# install.ps1 - installs SessionBridge for the current user and registers the
# scheduled task that runs jobs inside this user's interactive session.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 [-TargetRoot <path>] [-TaskName SessionBridge] [-TickMinutes 15]
#
# Default target root: %USERPROFILE%\session-bridge
# The install copies the runner + adapters, creates inbox/outbox/done, seeds the
# config from sessionbridge.config.example.json (never overwriting an existing
# config), and records a SHA-256 manifest in sessionbridge.expected.sha256
# covering the runner, the config, and every installed adapter - the runner
# verifies the whole manifest on every start and refuses on any mismatch.
param(
    [string]$TargetRoot = (Join-Path $env:USERPROFILE 'session-bridge'),
    [string]$TaskName = 'SessionBridge',
    [int]$TickMinutes = 15,
    # -WithApi also installs the client API service (docs/api.md): its
    # script joins the integrity manifest, a bearer token is generated
    # into api.token (never overwritten), and a second scheduled task
    # runs the listener in the same interactive session.
    [switch]$WithApi,
    [string]$ApiTaskName = 'SessionBridgeApi'
)
$ErrorActionPreference = 'Stop'
$repoWindows = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Split-Path -Parent $repoWindows
$utf8 = New-Object Text.UTF8Encoding($false)

foreach ($d in @($TargetRoot, (Join-Path $TargetRoot 'inbox'), (Join-Path $TargetRoot 'outbox'), (Join-Path $TargetRoot 'done'), (Join-Path $TargetRoot 'adapters'))) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d | Out-Null }
}

$profileRoot = [IO.Path]::GetFullPath($env:USERPROFILE).TrimEnd('\')
if (-not ([IO.Path]::GetFullPath($TargetRoot).TrimEnd('\').StartsWith($profileRoot + '\', [StringComparison]::OrdinalIgnoreCase))) {
    Write-Warning "TargetRoot is outside your user profile. Remember: anyone who can write to the bridge root - especially its inbox - can run code as you. Only install into a folder whose permissions you control."
}

Copy-Item (Join-Path $repoWindows 'sessionbridge.ps1') (Join-Path $TargetRoot 'sessionbridge.ps1') -Force
# The API script is copied UNCONDITIONALLY, like the runner and the
# adapters (audit M2): the manifest pins whatever file sits in the
# target, so install must refresh its bytes in the same run that pins
# them - copying only under -WithApi blessed stale or tampered bytes
# on the next plain re-install. The script alone exposes nothing: it
# never runs without its task (-WithApi) and refuses to start unless
# api.enabled is true in the config.
Copy-Item (Join-Path $repoWindows 'sessionbridge-api.ps1') (Join-Path $TargetRoot 'sessionbridge-api.ps1') -Force
Get-ChildItem (Join-Path $repoRoot 'adapters') -Filter *.json | Where-Object { $_.Name -notlike '*.example.json' } | ForEach-Object {
    Copy-Item $_.FullName (Join-Path $TargetRoot (Join-Path 'adapters' $_.Name)) -Force
}

$configPath = Join-Path $TargetRoot 'sessionbridge.config.json'
if (-not (Test-Path $configPath)) {
    Copy-Item (Join-Path $repoRoot 'sessionbridge.config.example.json') $configPath
    Write-Output "seeded default config at $configPath (mode ceiling: readonly - edit it deliberately to allow more)"
} else {
    Write-Output "existing config kept at $configPath"
}

# Record the integrity manifest: one SHA-256 per covered file (runner,
# config, every installed adapter). Re-run this installer after editing any
# of them - the runner refuses to run while the manifest is stale.
$covered = @('sessionbridge.ps1', 'sessionbridge.config.json')
if (Test-Path (Join-Path $TargetRoot 'sessionbridge-api.ps1')) { $covered += 'sessionbridge-api.ps1' }
$covered += @(
    Get-ChildItem (Join-Path $TargetRoot 'adapters') -Filter *.json | Sort-Object Name | ForEach-Object { 'adapters/' + $_.Name })
$manifestLines = foreach ($rel in $covered) {
    $full = Join-Path $TargetRoot ($rel -replace '/', '\')
    "{0}  {1}" -f $rel, (Get-FileHash $full -Algorithm SHA256).Hash
}
[IO.File]::WriteAllText((Join-Path $TargetRoot 'sessionbridge.expected.sha256'), ($manifestLines -join "`n") + "`n", $utf8)
Write-Output "recorded integrity manifest ($($covered.Count) files) in sessionbridge.expected.sha256"

$identity  = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$runnerPath = Join-Path $TargetRoot 'sessionbridge.ps1'
# Console suppression, task-action half (0.4.0, H3 - fleet v4.5): a plain
# powershell.exe action with -WindowStyle Hidden does NOT suppress Windows
# Terminal windows under terminal delegation. Running the action through
# conhost.exe --headless gives the whole job tree a headless console host -
# no window exists to delegate. Fall back (with a warning) where conhost is
# absent.
$conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
if (Test-Path $conhost) {
    $action = New-ScheduledTaskAction -Execute $conhost -Argument "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$runnerPath`""
} else {
    Write-Warning "conhost.exe not found; registering a plain powershell.exe task action - console windows may appear when jobs run (see SECURITY.md)"
    $action    = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$runnerPath`""
}
$logon     = New-ScheduledTaskTrigger -AtLogOn -User $identity
$tick      = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes $TickMinutes) -RepetitionDuration (New-TimeSpan -Days 3650)
$principal = New-ScheduledTaskPrincipal -UserId $identity -LogonType Interactive -RunLevel Limited
$settings  = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Hours 2) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($logon, $tick) -Principal $principal -Settings $settings -Force | Out-Null

if ($WithApi) {
    # Bearer token: generated once, never overwritten by a re-install
    # (rotating it is a deliberate act - replace the file, restart the
    # API task). The value is NOT printed here; it lives in api.token
    # and the owner reads it from there.
    $tokenPath = Join-Path $TargetRoot 'api.token'
    if (-not (Test-Path $tokenPath)) {
        $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
        $buf = New-Object byte[] 32
        $rng.GetBytes($buf)
        $tokenHex = -join ($buf | ForEach-Object { $_.ToString('x2') })
        [IO.File]::WriteAllText($tokenPath, $tokenHex, $utf8)
        Write-Output "generated API bearer token at $tokenPath (read it from that file; it is not printed here)"
    } else {
        Write-Output "existing API token kept at $tokenPath"
    }
    $apiPath = Join-Path $TargetRoot 'sessionbridge-api.ps1'
    if (Test-Path $conhost) {
        $apiAction = New-ScheduledTaskAction -Execute $conhost -Argument "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$apiPath`""
    } else {
        $apiAction = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$apiPath`""
    }
    $apiSettings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
        -ExecutionTimeLimit (New-TimeSpan -Days 3650) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    # Logon trigger ONLY (audit m4): the service is long-running, so it
    # needs no tick - and with the shared 15-minute tick, an installed-
    # but-not-yet-enabled API (the documented install order) would exit
    # 1 at every tick forever, churning api.log. RestartCount covers an
    # in-session crash; the next logon covers the rest.
    Register-ScheduledTask -TaskName $ApiTaskName -Action $apiAction -Trigger @($logon) -Principal $principal -Settings $apiSettings -Force | Out-Null
    Write-Output "  api task    : $ApiTaskName (same session; enable it in sessionbridge.config.json under `"api`": { `"enabled`": true, ... })"
    Write-Output "                if api.log reports a listen failure, run the netsh urlacl command it names once from an elevated prompt"
}

Write-Output ""
Write-Output "SessionBridge installed:"
Write-Output "  bridge root : $TargetRoot"
Write-Output "  task        : $TaskName (runs as $identity, interactive session only)"
Write-Output "  next steps  : sign in to your coding CLI interactively, drop a job JSON into the inbox,"
Write-Output "                run Start-ScheduledTask -TaskName $TaskName, and read outbox\<id>.status.json"
