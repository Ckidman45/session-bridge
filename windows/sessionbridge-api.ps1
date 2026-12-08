# sessionbridge-api.ps1 - the SessionBridge client API service (docs/api.md).
#
# A thin, authenticated HTTP surface over the bridge's file contract:
# submissions are written into inbox/, status and output are read from
# outbox/, and the runner remains the validator and executor of record.
# This service never runs jobs itself.
#
# Runs in the bridge user's interactive session (its own scheduled task,
# registered by install.ps1 -WithApi). Config lives in
# sessionbridge.config.json under "api": enabled (must be true), port,
# bind ('loopback' default, or 'tailnet'), fireOnSubmit, runnerTask.
# The bearer token lives in api.token beside this script.
$ErrorActionPreference = 'Stop'
$root    = Split-Path -Parent $MyInvocation.MyCommand.Path
$inbox   = Join-Path $root 'inbox'
$outbox  = Join-Path $root 'outbox'
$logFile = Join-Path $root 'api.log'
$utf8    = New-Object Text.UTF8Encoding($false)
$ID_PATTERN = '^[A-Za-z0-9._\-]+$'
$API_VERSION = 'v1'
$SERVICE_VERSION = '0.5.0'

function ApiLog($msg) {
    try {
        if ((Test-Path $logFile) -and (Get-Item $logFile).Length -gt 1048576) {
            Move-Item $logFile ($logFile + '.old') -Force -ErrorAction SilentlyContinue
        }
        Add-Content -Path $logFile -Value ("{0}Z {1}" -f (Get-Date).ToUniversalTime().ToString('s'), $msg) -Encoding UTF8
    } catch {}
}

function Fail-Start($msg) { ApiLog "START REFUSED: $msg"; exit 1 }

# ---- Config (fail closed, like the runner) ----
$configFile = Join-Path $root 'sessionbridge.config.json'
if (-not (Test-Path $configFile)) { Fail-Start 'sessionbridge.config.json is missing; refusing to start (install.ps1 seeds one)' }
$raw = $null
try { $raw = [IO.File]::ReadAllText($configFile, $utf8) | ConvertFrom-Json } catch { Fail-Start "config does not parse: $($_.Exception.Message)" }
$api = $raw.api
if ($null -eq $api -or $api.enabled -ne $true) { Fail-Start 'api.enabled is not true in sessionbridge.config.json; the API is opt-in and stays off' }
$port = 8734
if ($null -ne $api.port) {
    # Mirror the runner's numeric rule (audit m5): whole numbers only,
    # whether the JSON parser delivered an int or a double.
    $pv = $api.port
    if ($pv -isnot [int] -and $pv -isnot [long] -and -not ($pv -is [double] -and [double]$pv -eq [math]::Floor([double]$pv))) { Fail-Start 'api.port must be a whole number' }
    $port = [int]$pv
    if ($port -lt 1 -or $port -gt 65535) { Fail-Start 'api.port out of range' }
}
$bind = 'loopback'
if ($null -ne $api.bind) {
    if ($api.bind -isnot [string]) { Fail-Start 'api.bind must be a string' }
    $bind = $api.bind.Trim().ToLower()
    if ($bind -notin @('loopback', 'tailnet')) { Fail-Start "api.bind '$bind' is not supported (loopback or tailnet; there is no LAN/wildcard bind in v1)" }
}
$fireOnSubmit = $true
if ($null -ne $api.fireOnSubmit) {
    # Strict shape (audit m5): [bool]'false' is $true in PowerShell, so
    # a string in the config would silently ENABLE the fire step the
    # owner tried to disable. Booleans only; anything else refuses.
    if ($api.fireOnSubmit -isnot [bool]) { Fail-Start 'api.fireOnSubmit must be a JSON boolean (true/false, unquoted)' }
    $fireOnSubmit = [bool]$api.fireOnSubmit
}
$runnerTask = 'SessionBridge'
if ($null -ne $api.runnerTask -and $api.runnerTask -is [string] -and $api.runnerTask) { $runnerTask = [string]$api.runnerTask }

# ---- Token (fail closed) ----
$tokenFile = Join-Path $root 'api.token'
if (-not (Test-Path $tokenFile)) { Fail-Start 'api.token is missing; refusing to start (install.ps1 -WithApi generates one)' }
$token = ([IO.File]::ReadAllText($tokenFile, $utf8)).Trim()
if ($token.Length -lt 32) { Fail-Start 'api.token is too short to be a real token; refusing to start' }

function Test-Token($provided) {
    if ($null -eq $provided) { return $false }
    $expected = "Bearer $token"
    if ($provided.Length -ne $expected.Length) { return $false }
    $diff = 0
    for ($i = 0; $i -lt $expected.Length; $i++) { $diff = $diff -bor ([int]$provided[$i] -bxor [int]$expected[$i]) }
    return ($diff -eq 0)
}

# ---- Bind address ----
$prefix = $null
if ($bind -eq 'loopback') {
    $prefix = "http://127.0.0.1:$port/"
} else {
    # The address must sit on the TAILSCALE interface (audit M1):
    # 100.64.0.0/10 is RFC 6598 shared space - ISPs assign it as CGNAT
    # WAN addresses - so "first 100.64/10 address anywhere" can bind a
    # provider-side interface. Only an address on an adapter whose name
    # or description names Tailscale counts; anything else refuses.
    $tsIp = $null; $otherShared = $null
    foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        $isTs = ($nic.Name -match 'Tailscale' -or $nic.Description -match 'Tailscale')
        foreach ($ua in $nic.GetIPProperties().UnicastAddresses) {
            if ($ua.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                $b = $ua.Address.GetAddressBytes()
                if ($b[0] -eq 100 -and $b[1] -ge 64 -and $b[1] -le 127) {
                    if ($isTs) { $tsIp = $ua.Address.IPAddressToString; break }
                    elseif (-not $otherShared) { $otherShared = $ua.Address.IPAddressToString }
                }
            }
        }
        if ($tsIp) { break }
    }
    if (-not $tsIp) {
        if ($otherShared) { Fail-Start "api.bind is tailnet but the only 100.64.0.0/10 address ($otherShared) is not on a Tailscale interface (that range is also ISP CGNAT space); refusing to bind a non-tailnet interface" }
        Fail-Start 'api.bind is tailnet but no Tailscale interface with a 100.64.0.0/10 address exists on this machine; refusing to start rather than silently binding something else'
    }
    $prefix = "http://${tsIp}:$port/"
}

# ---- Helpers ----
function Send-Response($ctx, [int]$code, [string]$contentType, [byte[]]$bytes) {
    try {
        $ctx.Response.StatusCode = $code
        $ctx.Response.ContentType = $contentType
        $ctx.Response.ContentLength64 = $bytes.Length
        $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    } catch {}
    try { $ctx.Response.Close() } catch {}
}
function Send-Json($ctx, [int]$code, $obj) {
    # -InputObject, never the pipeline: piping unrolls arrays, so an
    # empty list serialized to NOTHING (a 500 on $utf8.GetBytes($null))
    # and a one-item list to a bare object. -InputObject preserves the
    # shape: [] stays [], one item stays a one-element array (audit B1).
    $json = ConvertTo-Json -InputObject $obj -Depth 8 -Compress
    if ($null -eq $json) { $json = 'null' }
    Send-Response $ctx $code 'application/json; charset=utf-8' ($utf8.GetBytes($json))
}
function Send-Error($ctx, [int]$code, [string]$msg) { Send-Json $ctx $code ([ordered]@{ error = $msg }) }

function Write-InboxAtomic([string]$id, [byte[]]$bytes) {
    # The temp file lives in the bridge ROOT, never in the inbox
    # (audit m1): its name matches the runner's job-id pattern and its
    # content is a complete job, so a drain that caught it mid-retry
    # could claim and run it under the temp name. A same-volume move
    # into the inbox is still an atomic rename - the job file becomes
    # visible only complete, and only under its real name.
    $tmp = Join-Path $root (".$id.api-tmp-$PID.json")
    $dst = Join-Path $inbox "$id.json"
    [IO.File]::WriteAllBytes($tmp, $bytes)
    $lastErr = $null
    for ($i = 0; $i -lt 10; $i++) {
        try { [IO.File]::Move($tmp, $dst); $lastErr = $null; break }
        catch { $lastErr = $_; Start-Sleep -Milliseconds ([Math]::Min(150 * ($i + 1), 1200)) }
    }
    if ($lastErr) { try { Remove-Item $tmp -Force -ErrorAction SilentlyContinue } catch {}; throw $lastErr.Exception.Message }
    # The runner skips inbox files younger than 5 seconds (a guard for
    # non-atomic transports still copying in). This write IS atomic -
    # the file arrived complete - so backdate it past the guard and let
    # a fired drain take it immediately. Sync-folder posters keep the
    # guard; API posters never needed it.
    try { (Get-Item $dst).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddSeconds(-10) } catch {}
}

function Get-StatusPath([string]$id) { Join-Path $outbox "$id.status.json" }
function Get-ClaimsPath([string]$id) { Join-Path (Join-Path $outbox 'archive') "$id.claims.json" }
function Test-JobExists([string]$id) {
    return (Test-Path (Join-Path $inbox "$id.json")) -or (Test-Path (Get-StatusPath $id)) -or (Test-Path (Get-ClaimsPath $id))
}
function Read-StatusJson([string]$id) {
    $p = Get-StatusPath $id
    if (-not (Test-Path $p)) { return $null }
    try { return ([IO.File]::ReadAllText($p, $utf8) | ConvertFrom-Json) } catch { return $null }
}

function Invoke-RunnerFire {
    if (-not $fireOnSubmit) { return }
    try {
        if (Get-Command Start-ScheduledTask -ErrorAction SilentlyContinue) {
            Start-ScheduledTask -TaskName $runnerTask -ErrorAction Stop
        }
    } catch { ApiLog "fire step failed (jobs still drain on the tick): $($_.Exception.Message)" }
}

# ---- Listener ----
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($prefix)
try {
    $listener.Start()
} catch {
    Fail-Start "could not listen on $prefix : $($_.Exception.Message) - on Windows, a first listen on a new prefix may need a one-time URL reservation: netsh http add urlacl url=$prefix user=<the bridge user>"
}
ApiLog "api listening on $prefix (bind=$bind, runnerTask=$runnerTask, serviceVersion=$SERVICE_VERSION, apiVersion=$API_VERSION)"

while ($listener.IsListening) {
    $ctx = $null
    try { $ctx = $listener.GetContext() } catch { break }
    try {
        $req = $ctx.Request
        # Auth first, for every path - no unauthenticated surface exists.
        if (-not (Test-Token $req.Headers['Authorization'])) { Send-Error $ctx 401 'missing or invalid bearer token'; continue }

        $path = $req.Url.AbsolutePath
        if ($path.Length -gt 1 -and $path.EndsWith('/')) { $path = $path.TrimEnd('/') }
        $seg = @($path -split '/' | Where-Object { $_ -ne '' })

        if ($seg.Count -ge 1 -and $seg[0] -match '^v\d+$' -and $seg[0] -ne $API_VERSION) {
            Send-Error $ctx 404 "unsupported API version '$($seg[0])'; supported: $API_VERSION"; continue
        }
        if ($seg.Count -lt 1 -or $seg[0] -ne $API_VERSION) { Send-Error $ctx 404 "not found; the API is served under /$API_VERSION"; continue }
        $rest = @($seg | Select-Object -Skip 1)

        # GET /v1/health
        if ($req.HttpMethod -eq 'GET' -and $rest.Count -eq 1 -and $rest[0] -eq 'health') {
            $healthFile = Join-Path $outbox '_bridge-health.json'
            if (Test-Path $healthFile) {
                try { Send-Json $ctx 200 ([IO.File]::ReadAllText($healthFile, $utf8) | ConvertFrom-Json) }
                catch { Send-Json $ctx 200 ([ordered]@{ detail = 'health record unreadable' }) }
            } else {
                Send-Json $ctx 200 ([ordered]@{ detail = 'no health record yet (the runner has not completed a drain)' })
            }
            continue
        }

        if ($rest.Count -ge 1 -and $rest[0] -eq 'jobs') {
            # POST /v1/jobs
            if ($req.HttpMethod -eq 'POST' -and $rest.Count -eq 1) {
                if ($req.ContentLength64 -gt 2097152) { Send-Error $ctx 413 'job body too large (2 MiB cap)'; continue }
                $ms = New-Object IO.MemoryStream
                $req.InputStream.CopyTo($ms)
                $bodyBytes = $ms.ToArray()
                if ($bodyBytes.Length -gt 2097152) { Send-Error $ctx 413 'job body too large (2 MiB cap)'; continue }
                $job = $null
                try { $job = $utf8.GetString($bodyBytes) | ConvertFrom-Json } catch { Send-Error $ctx 400 'body is not valid JSON'; continue }
                if ($null -eq $job -or $job -isnot [PSCustomObject]) { Send-Error $ctx 400 'body must be a JSON object'; continue }
                $id = $job.id
                if ($id -isnot [string] -or $id -notmatch $ID_PATTERN -or $id -eq '.' -or $id -eq '..') { Send-Error $ctx 400 'job.id must be a safe id string (letters, digits, dot, dash, underscore)'; continue }
                if ($job.adapter -isnot [string] -or -not $job.adapter) { Send-Error $ctx 400 'job.adapter is required'; continue }
                if ($job.mode -isnot [string] -or -not $job.mode) { Send-Error $ctx 400 'job.mode is required (there is no default mode)'; continue }
                if (Test-JobExists $id) { Send-Error $ctx 409 "a job with id '$id' already exists; ids are single-use through the API - GET /$API_VERSION/jobs/$id for its state"; continue }
                try { Write-InboxAtomic $id $bodyBytes }
                catch {
                    # A file-contract poster can win the race to the same
                    # id between the existence check and the move; that
                    # is a conflict, not a server error.
                    if (Test-JobExists $id) { Send-Error $ctx 409 "a job with id '$id' already exists; ids are single-use through the API" }
                    else { Send-Error $ctx 500 "could not write the job file: $($_.Exception.Message)" }
                    continue
                }
                ApiLog "job $id accepted via API (adapter=$($job.adapter) mode=$($job.mode))"
                Invoke-RunnerFire
                Send-Json $ctx 202 ([ordered]@{ id = $id; state = 'queued' })
                continue
            }
            # GET /v1/jobs
            if ($req.HttpMethod -eq 'GET' -and $rest.Count -eq 1) {
                $list = @()
                $seen = @{}
                Get-ChildItem $outbox -Filter *.status.json -ErrorAction SilentlyContinue | ForEach-Object {
                    $jid = $_.BaseName -replace '\.status$', ''
                    $st = Read-StatusJson $jid
                    if ($st) { $list += $st; $seen[$jid] = $true }
                }
                Get-ChildItem $inbox -Filter *.json -ErrorAction SilentlyContinue | ForEach-Object {
                    $jid = $_.BaseName
                    if (-not $seen.ContainsKey($jid)) { $list += [ordered]@{ id = $jid; state = 'queued' } }
                }
                Send-Json $ctx 200 @($list | Sort-Object { $_.id })
                continue
            }
            # /v1/jobs/{id}...
            if ($rest.Count -ge 2) {
                $id = [System.Uri]::UnescapeDataString($rest[1])
                if ($id -notmatch $ID_PATTERN -or $id -eq '.' -or $id -eq '..') { Send-Error $ctx 400 'job id must be a safe id'; continue }
                # GET /v1/jobs/{id}/output
                if ($req.HttpMethod -eq 'GET' -and $rest.Count -eq 3 -and $rest[2] -eq 'output') {
                    $outFile = Join-Path $outbox "$id.out.txt"
                    if (Test-Path $outFile) { Send-Response $ctx 200 'text/plain; charset=utf-8' ([IO.File]::ReadAllBytes($outFile)) }
                    else { Send-Error $ctx 404 "no output for job '$id'" }
                    continue
                }
                # GET /v1/jobs/{id}
                if ($req.HttpMethod -eq 'GET' -and $rest.Count -eq 2) {
                    $st = Read-StatusJson $id
                    if ($st) { Send-Json $ctx 200 $st }
                    elseif (Test-Path (Join-Path $inbox "$id.json")) { Send-Json $ctx 200 ([ordered]@{ id = $id; state = 'queued' }) }
                    elseif (Test-Path (Get-StatusPath $id)) {
                        # The record exists but does not parse - say so
                        # instead of claiming the job never existed
                        # (audit m8).
                        Send-Json $ctx 200 ([ordered]@{ id = $id; state = 'unknown'; detail = 'the status record exists but is unreadable' })
                    }
                    elseif (Test-Path (Get-ClaimsPath $id)) {
                        Send-Json $ctx 200 ([ordered]@{ id = $id; state = 'unknown'; detail = 'the status record is gone (pruned); this id has been used and cannot be resubmitted' })
                    }
                    else { Send-Error $ctx 404 "unknown job '$id'" }
                    continue
                }
                # DELETE /v1/jobs/{id}
                if ($req.HttpMethod -eq 'DELETE' -and $rest.Count -eq 2) {
                    $inboxFile = Join-Path $inbox "$id.json"
                    if (-not (Test-Path $inboxFile)) {
                        if ((Test-JobExists $id)) { Send-Error $ctx 409 "job '$id' has already been picked up; v1 does not cancel running or finished jobs" }
                        else { Send-Error $ctx 404 "unknown job '$id'" }
                        continue
                    }
                    if ((Test-Path (Get-StatusPath $id)) -or (Test-Path (Get-ClaimsPath $id))) { Send-Error $ctx 409 "job '$id' has already been picked up; v1 does not cancel running or finished jobs"; continue }
                    Remove-Item $inboxFile -Force
                    ApiLog "job $id deleted via API while queued"
                    Send-Json $ctx 200 ([ordered]@{ id = $id; state = 'deleted' })
                    continue
                }
            }
        }
        Send-Error $ctx 404 "not found; the API is served under /$API_VERSION"
    } catch {
        ApiLog "request error: $($_.Exception.Message)"
        if ($ctx) { Send-Error $ctx 500 'internal error (see api.log)' }
    }
}
