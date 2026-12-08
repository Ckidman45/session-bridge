# fake-cli.ps1 - a stub "AI coding CLI" for the SessionBridge test harness.
# It records every invocation (argv + stdin) as a JSON line in $env:FAKECLI_LOG,
# and behaves according to $env:FAKECLI_MODE:
#   echo  (default) print FAKE OUTPUT, the argv, and the stdin it received
#   sleep           record 'sleep-start', sleep $env:FAKECLI_SLEEP seconds, exit 0
#   fail            write to stderr and exit 3
#   lock            spawn the holder script ($env:FAKECLI_HOLDER) to hold
#                   $env:FAKECLI_LOCK_PATH open with no sharing, then echo
# --version and fake-auth are answered without reading stdin (the runner's
# version/auth probes close stdin immediately).

function Record($obj) {
    if ($env:FAKECLI_LOG) {
        $line = ($obj | ConvertTo-Json -Depth 4 -Compress)
        # Parallel drains run several fake CLIs at once: retry the append
        # briefly on a sharing violation instead of losing the record.
        for ($i = 0; $i -lt 25; $i++) {
            try { [IO.File]::AppendAllText($env:FAKECLI_LOG, $line + "`n"); return }
            catch { Start-Sleep -Milliseconds 40 }
        }
    }
}

if ($args -contains '--version') { Write-Output 'fake-cli 1.2.3'; exit 0 }
if ($args -contains 'fake-auth-fail') { [Console]::Error.WriteLine('Please sign in'); exit 1 }
if ($args -contains 'fake-auth') { Write-Output 'fake auth ok'; exit 0 }

$stdin = [Console]::In.ReadToEnd()
# If the runner passed a bridge-owned --settings file (H1 isolation),
# record its content: the runner deletes the file after the run, so the
# test can only assert the deny enumeration from what the CLI received.
$settingsContent = $null
$settingsIx = [Array]::IndexOf($args, '--settings')
if ($settingsIx -ge 0 -and $settingsIx + 1 -lt $args.Count) {
    try { $settingsContent = [IO.File]::ReadAllText([string]$args[$settingsIx + 1]) } catch {}
}
# Same for a --mcp-config file (H1 strict/filtered MCP): the per-job
# filtered file is deleted after the run, so its content is asserted
# from what the CLI received.
$mcpContent = $null
$mcpIx = [Array]::IndexOf($args, '--mcp-config')
if ($mcpIx -ge 0 -and $mcpIx + 1 -lt $args.Count) {
    try { $mcpContent = [IO.File]::ReadAllText([string]$args[$mcpIx + 1]) } catch {}
}
Record @{ argv = @($args | ForEach-Object { [string]$_ }); stdin = $stdin; phase = 'invoked'; settingsContent = $settingsContent; mcpConfig = $mcpContent }

$mode = if ($env:FAKECLI_MODE) { $env:FAKECLI_MODE } else { 'echo' }
switch ($mode) {
    'sleep' {
        $secs = if ($env:FAKECLI_SLEEP) { [int]$env:FAKECLI_SLEEP } else { 30 }
        # Concurrency marker: while this invocation sleeps, a marker file
        # named by PID sits in $env:FAKECLI_MARKDIR, and the sleep-start
        # record reports how many markers coexisted - a direct overlap
        # measure for the parallel-drain test (wall-clock bounds are not
        # portable to throttled machines).
        $markFile = $null; $conc = $null
        if ($env:FAKECLI_MARKDIR) {
            if (-not (Test-Path $env:FAKECLI_MARKDIR)) { New-Item -ItemType Directory -Path $env:FAKECLI_MARKDIR -Force | Out-Null }
            $markFile = Join-Path $env:FAKECLI_MARKDIR "$PID.mark"
            [IO.File]::WriteAllText($markFile, "$PID")
            $conc = @(Get-ChildItem $env:FAKECLI_MARKDIR -Filter '*.mark' -ErrorAction SilentlyContinue).Count
        }
        # Spawn a marked child sleeper so the timeout test can prove the
        # runner kills the whole process TREE, not just the direct process.
        $selfExe = (Get-Process -Id $PID).Path
        $child = Start-Process -FilePath $selfExe -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 300') -PassThru -NoNewWindow
        if ($env:FAKECLI_LOG) {
            [IO.File]::WriteAllText((Join-Path (Split-Path -Parent $env:FAKECLI_LOG) 'fake-child.pid'), "$($child.Id)")
        }
        Record @{ phase = 'sleep-start'; seconds = $secs; childPid = $child.Id; concurrent = $conc }
        Start-Sleep -Seconds $secs
        if ($markFile) { Remove-Item $markFile -Force -ErrorAction SilentlyContinue }
        Record @{ phase = 'sleep-end' }
        Write-Output 'slept'
        exit 0
    }
    'fail' {
        [Console]::Error.WriteLine('fake failure')
        Record @{ phase = 'failed' }
        exit 3
    }
    'lock' {
        # Only the invocation whose stdin carries the LOCKPROBE marker
        # locks; any other invocation in the same drain behaves as echo
        # (the mode env var is drain-global, the marker is per-job).
        if ($stdin -notmatch 'LOCKPROBE') {
            Write-Output 'FAKE OUTPUT'
            Write-Output ("argv: " + ($args -join ' '))
            Write-Output '--- stdin ---'
            Write-Output $stdin
            exit 0
        }
        # Spawn a detached holder that keeps $env:FAKECLI_LOCK_PATH open
        # with FileShare.None past this process's exit, so the runner's
        # completion writes meet a genuinely locked destination (the H7
        # reader-lock scenario). The holder's pid is recorded so the
        # test can clean it up.
        $selfExe = (Get-Process -Id $PID).Path
        # NOTE: Start-Process joins -ArgumentList with spaces and does
        # NOT quote the values - a path under a spaced directory (e.g.
        # 'C:\Users\<name with space>\...') would reach the holder as
        # several arguments and the holder would never run (observed on
        # Windows rounds 4-5: the lock never engaged, T54's writeFailed
        # leg failed while every behavior leg passed). Quote both paths.
        $holder = Start-Process -FilePath $selfExe -ArgumentList @('-NoProfile', '-File', ('"' + $env:FAKECLI_HOLDER + '"'), ('"' + $env:FAKECLI_LOCK_PATH + '"')) -PassThru -NoNewWindow
        # Synchronize on the holder actually holding the file (it writes
        # a .ready marker after its Open): without this, the runner's
        # completion write can win the race against the holder process's
        # startup and the lock scenario never happens. (Windows rounds
        # 4-5 failed this leg for a different reason - the unquoted
        # Start-Process paths below meant the holder never started on a
        # spaced path; the wait stays as the synchronization either way.)
        $readyPath = $env:FAKECLI_LOCK_PATH + '.ready'
        for ($rw = 0; $rw -lt 200 -and -not (Test-Path $readyPath); $rw++) { Start-Sleep -Milliseconds 100 }
        if ($env:FAKECLI_LOG) {
            [IO.File]::WriteAllText((Join-Path (Split-Path -Parent $env:FAKECLI_LOG) 'fake-holder.pid'), "$($holder.Id)")
        }
        Record @{ phase = 'lock-spawned'; holderPid = $holder.Id }
        Write-Output 'FAKE OUTPUT'
        exit 0
    }
    default {
        Write-Output 'FAKE OUTPUT'
        Write-Output ("argv: " + ($args -join ' '))
        Write-Output '--- stdin ---'
        Write-Output $stdin
        exit 0
    }
}
