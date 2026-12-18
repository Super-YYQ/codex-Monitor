# Only the official CLI handles authentication. Never persist its raw streams.
function Resolve-AgyCommand {
    $exe = Get-Command 'agy.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($exe) { return $exe.Source }
    return (Find-CommandInExpandedPath -Name 'agy.exe')
}

function Invoke-AgyCli {
    param([hashtable]$Config, [string]$KeeperRoot, [switch]$Send)
    $proxy = Get-AgyProxy $Config
    if (-not $Config.agy.enabled -or -not $proxy -or ($Send -and -not (Test-AgyArmed $Config))) {
        return @{ ok = $false; errorKind = 'BLOCKED' }
    }
    $exe = Resolve-AgyCommand
    if (-not $exe) { return @{ ok = $false; errorKind = 'CLI_NOT_FOUND' } }
    $envs = @{
        HTTP_PROXY = $proxy; HTTPS_PROXY = $proxy; ALL_PROXY = $proxy
        NO_PROXY = 'localhost,127.0.0.1,::1'
    }
    $work = Join-Path (Get-RuntimeDir $KeeperRoot) 'agy-work'
    Ensure-Directory $work | Out-Null
    $arguments = @('usage', '--json')
    $timeout = 30
    if ($Send) {
        $task = $Config.agy.autoAnchor
        $settings = @{
            useG1Credits = $false
            toolPermission = 'strict'
            permissions = @{ deny = @('command(*)','read_file(*)','write_file(*)','read_url(*)','execute_url(*)','mcp(*)') }
        } | ConvertTo-Json -Depth 4 -Compress
        $arguments = @('-p', $task.prompt, '--output-format', 'json', '--disable-slash-commands',
            '--settings', $settings, '--print-timeout', '50s')
        if ($task.model) { $arguments += @('--model', $task.model) }
        $timeout = 60
    }
    $result = Invoke-External -FilePath $exe -ArgumentList $arguments -TimeoutSeconds $timeout -Environment $envs -WorkingDirectory $work -StdinText ''
    $data = ConvertFrom-JsonSafe $result.stdout
    if (-not $result.ok -or $data.status -cne 'SUCCESS') {
        $failure = "$($result.stderr) $($result.stdout)"
        $kind = if ($result.timedOut) { 'TIMEOUT' }
            elseif ($failure -match '\b429\b|rate.limit|resource.exhausted') { 'RATE_LIMITED' }
            elseif ($failure -match '\b40[13]\b|unauthenticated|sign.in|login|authentication') { 'AUTH_ERROR' }
            elseif ($failure -match 'proxyconnect|proxy error|connectex') { 'PROXY_ERROR' }
            else { 'CLI_ERROR' }
        return @{ ok = $false; errorKind = $kind }
    }
    if ($Send) { return @{ ok = $true } }
    return ConvertFrom-AgyUsage $data
}

function ConvertFrom-AgyUsage {
    param($Data)
    $invalid = @{ ok = $false; errorKind = 'UNKNOWN_QUOTA' }
    if ($Data.command.name -ne 'usage' -or $Data.command.data.groups -isnot [array]) { return $invalid }
    $windows = @()
    foreach ($group in $Data.command.data.groups) {
        if ($group.name -notmatch '^[\w .&()+/-]{1,100}$' -or $group.buckets -isnot [array] -or !$group.buckets.Count) { return $invalid }
        foreach ($bucket in $group.buckets) {
            $fraction = $bucket.remaining_fraction
            if ($bucket.window -notmatch '^[a-z0-9_-]{1,32}$' -or $fraction -isnot [ValueType] -or
                $fraction -is [bool] -or $fraction -lt 0 -or $fraction -gt 1) { return $invalid }
            $reset = [DateTimeOffset]::MinValue
            # Unused limits may omit reset_time or report the Unix epoch.
            if ($bucket.reset_time -and -not [DateTimeOffset]::TryParse((ConvertTo-IsoString $bucket.reset_time), [ref]$reset)) { return $invalid }
            if ($fraction -lt 1 -and $reset.ToUnixTimeSeconds() -le 0) { return $invalid }
            $windows += @{
                group = $group.name; window = $bucket.window; remaining = [double]$fraction
                resetsAt = if ($reset.ToUnixTimeSeconds() -gt 0) { $reset.LocalDateTime.ToString('yyyy-MM-ddTHH:mm:sszzz') } else { $null }
            }
        }
    }
    if (!$windows.Count) { return $invalid }
    return @{ ok = $true; windows = $windows }
}

function Get-AgyStatus {
    param([hashtable]$Config, [string]$KeeperRoot, [switch]$Live)
    $cachePath = Join-Path (Get-RuntimeDir $KeeperRoot) 'agy.json'
    $state = Read-JsonFile $cachePath
    if ($state -isnot [hashtable]) {
        $state = @{}
        if (Test-Path -LiteralPath $cachePath) { $state.errorKind = 'STATE_INVALID' }
    }
    # Resolve locally even before the first scheduled poll. Never infer live
    # connectivity from an old quota snapshot or expose the proxy URL.
    $state.path = Resolve-AgyCommand
    $state.found = [bool]$state.path
    $state.liveOk = $null
    $state.liveError = $null
    $state.proxySource = if ($Config.agy.proxy) { 'agy.proxy' } else { 'codex.proxy' }
    $state.armed = Test-AgyArmed $Config
    $state.schedule = $Config.agy.autoAnchor.schedule
    $state.model = $Config.agy.autoAnchor.model
    $state.maxCallsPerDay = $Config.agy.autoAnchor.maxCallsPerDay
    if ($Live -and $Config.agy.enabled) {
        if (!$state.found -or $state.errorKind -eq 'STATE_INVALID') {
            $state.liveError = if (!$state.found) { 'CLI_NOT_FOUND' } else { 'STATE_INVALID' }
            return $state
        }
        $global = Get-GlobalBackoff -Config $Config -KeeperRoot $KeeperRoot -Agy
        if ($global.active -or !$global.reachable -or (Convert-BackoffUntilToTime (ConvertTo-IsoString $state.until)) -gt (Get-Date)) {
            $state.liveError = 'BACKOFF_OR_UNREACHABLE'
        } else {
            $read = Invoke-AgyCli -Config $Config -KeeperRoot $KeeperRoot
            $state.liveOk = [bool]$read.ok
            if ($read.ok) {
                $state.windows = $read.windows
                $state.lastReadAt = Get-IsoTimestamp
                $state.errorKind = $null
            } else { $state.liveError = $read.errorKind }
        }
    }
    return $state
}

function Get-AgyDueSlot {
    param([hashtable]$Config, [datetime]$Now)
    if (-not (Test-AgyArmed $Config)) { return }
    # After sleep only the latest slot within one polling interval is eligible.
    foreach ($slot in ($Config.agy.autoAnchor.schedule | Sort-Object -Descending)) {
        $due = $Now.Date.Add([TimeSpan]::ParseExact($slot, 'hh\:mm', [cultureinfo]::InvariantCulture))
        if ($Now -ge $due -and ($Now - $due).TotalMinutes -le (Get-PollConfig $Config).intervalMinutes) { return $slot }
    }
}

function Invoke-AgyTick {
    param([hashtable]$Config, [string]$KeeperRoot, [hashtable]$Machine, [hashtable]$Election, [datetime]$Now = (Get-Date))
    if (!$Config.agy.enabled -or $Election.role -ne 'LEADER') { return }
    $context = @{ Config = $Config; KeeperRoot = $KeeperRoot }
    $path = Join-Path (Get-RuntimeDir $KeeperRoot) 'agy.json'
    $state = Read-JsonFile $path
    if ($state -isnot [hashtable]) {
        if (Test-Path -LiteralPath $path) { return 'STATE_INVALID' }
        $state = @{}
    }
    $null = Sync-PendingGlobalBackoff @context -Machine $Machine -Agy
    if ((Convert-BackoffUntilToTime (ConvertTo-IsoString $state.until)) -gt $Now) { return 'BACKOFF' }
    $global = Get-GlobalBackoff @context -Agy
    if (!$global.reachable -or $global.active) {
        $state.until = ConvertTo-IsoString $global.until
        $state.errorKind = if ($global.active) { 'GLOBAL_BACKOFF' } else { 'COORDINATION_UNAVAILABLE' }
        Write-JsonFileAtomic $path $state
        return $state.errorKind
    }
    $state.until = $null
    $state.errorKind = $null
    $outcome = 'READ'
    $read = Invoke-AgyCli @context
    $slot = Get-AgyDueSlot $Config $Now
    if ($read.ok -and $slot) {
        $day = $Now.ToString('yyyy-MM-dd')
        if ($state.day -ne $day) { $state.day = $day; $state.attempts = 0 }
        $eventId = Get-Sha256Hex "agy|$day|$slot"
        if ($state.lastEventId -eq $eventId) { $outcome = 'ALREADY_CLAIMED' }
        elseif ($state.attempts -ge $Config.agy.autoAnchor.maxCallsPerDay) { $outcome = 'DAILY_LIMIT' }
        elseif (@($read.windows | Where-Object { $_.remaining -le 0 }).Count) { $outcome = 'QUOTA_EMPTY' }
        elseif (!$Election.localOnly -and !(Test-LeaseActive $Election.lease (Get-Date).AddSeconds(60) 0)) { $outcome = 'LEASE_EXPIRED' }
        else {
            $claimParams = $context + @{ Machine = $Machine; EventId = $eventId; LocalOnly = [bool]$Election.localOnly }
            $claim = Claim-AnchorClaim @claimParams -ClaimMinutes 5
            if (!$claim.ok) {
                $outcome = if ($claim.exists) { 'ALREADY_CLAIMED' } else { 'CLAIM_FAILED' }
            } else {
                # Persist the attempt before starting the CLI. A crash or a timeout must never cause a replay.
                $state.lastEventId = $eventId
                $state.attempts++
                $state.lastAttemptAt = Get-IsoTimestamp
                $state.lastResult = 'UNCONFIRMED'
                Write-JsonFileAtomic $path $state
                $sent = Invoke-AgyCli @context -Send
                if ($sent.ok) {
                    $state.lastResult = 'SENT'
                    $outcome = 'SENT'
                    $final = Complete-AnchorClaim @claimParams
                    $read = Invoke-AgyCli @context
                } else {
                    $state.lastResult = $sent.errorKind
                    $final = Fail-AnchorClaim @claimParams -Result $sent.errorKind
                    $read = $sent
                }
                if (!$final.ok) { $outcome = 'FINALIZE_FAILED' }
            }
        }
    }
    if ($read.ok) {
        $state.windows = $read.windows
        $state.lastReadAt = Get-IsoTimestamp
    } else {
        $outcome = $read.errorKind
        $state.errorKind = $outcome
        $minutes = switch ($outcome) { 'RATE_LIMITED' { 60 } 'AUTH_ERROR' { 120 } default { 10 } }
        $state.until = $Now.AddMinutes($minutes).ToString('yyyy-MM-ddTHH:mm:sszzz')
        if ($outcome -in @('RATE_LIMITED','AUTH_ERROR')) {
            $null = Set-GlobalBackoff @context -Machine $Machine -Agy -Minutes $minutes -Reason $outcome -UntilIso $state.until
        }
    }
    $state.outcome = $outcome
    Write-JsonFileAtomic $path $state
    return $outcome
}
