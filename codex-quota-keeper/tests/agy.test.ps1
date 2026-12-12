$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/test-helper.ps1"
foreach ($module in 'common','leader-lease','global-backoff','anchor-claim','agy','status-display') {
    . "$PSScriptRoot/../scripts/$module.ps1"
}

# Replace only the executable boundary. No installed CLI or external account needed.
function Resolve-AgyCommand { return 'mock-agy.exe' }
function Invoke-External {
    param($FilePath, $ArgumentList, $TimeoutSeconds, $WorkingDirectory, $Environment, $StdinText)
    Assert-Equal 'mock-agy.exe' $FilePath
    foreach ($key in 'HTTP_PROXY','HTTPS_PROXY','ALL_PROXY') { Assert-Equal $script:proxy $Environment[$key] $key }
    Assert-False ($Environment.NO_PROXY -match '\*') 'wildcard bypass must not be inherited'
    Assert-True ($WorkingDirectory -like '*agy-work') 'isolated CLI directory'
    $script:calls += $ArgumentList[0]
    if ($ArgumentList[0] -eq '-p') {
        Assert-Equal $script:task.prompt $ArgumentList[1] 'one literal prompt argument'
        Assert-Contains $ArgumentList '--disable-slash-commands'
        Assert-Contains $ArgumentList '--print-timeout'
        Assert-Contains $ArgumentList $script:task.model
        $settings = $ArgumentList[([array]::IndexOf($ArgumentList,'--settings') + 1)] | ConvertFrom-Json
        Assert-Equal 'strict' $settings.toolPermission
        Assert-Equal $false $settings.useG1Credits
        Assert-Contains $settings.permissions.deny 'command(*)'
        if ($script:timeoutSend) { return @{ ok=$false; timedOut=$true; stderr='private diagnostic' } }
        return @{ok=$true; stdout='{"status":"SUCCESS","response":"private response"}'}
    }
    Assert-Equal 'usage --json' ($ArgumentList -join ' ')
    if ($script:failRead) { return @{ok=$false; stderr=$script:failRead} }
    return @{ok=$true; stdout=$script:usage}
}

$root = New-TestWorkspace
try {
    $usage = '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Demo Models","buckets":[{"window":"weekly","remaining_fraction":0.51,"reset_time":"2027-01-02T00:00:00Z"},{"window":"5h","remaining_fraction":1}]},{"name":"Other models","buckets":[{"window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}'
    $cfg = Get-DefaultConfig
    $calls = @()
    $now = [datetime]'2026-06-03T08:15:00'
    $tick = @{Config=$cfg; KeeperRoot=$root; Machine=@{machineId='tester'}; Election=@{role='LEADER';localOnly=$true}; Now=$now}
    $task = $cfg.agy.autoAnchor
    Assert-Null (Invoke-AgyTick @tick) 'AGY disabled by default'
    $cfg.agy.enabled = $true
    Assert-True (@(Test-ConfigShape $cfg).Count -gt 0) 'proxy required'
    Assert-Equal 'BLOCKED' (Invoke-AgyCli $cfg $root).errorKind
    Assert-Equal 0 $calls.Count
    $proxy = $cfg.codex.proxy = 'http://proxy.invalid:8080'
    Assert-Equal 'READ' (Invoke-AgyTick @tick)
    Assert-Equal 'usage' ($calls -join ',') 'monitor never sends'
    $cache = Get-AgyStatus $cfg $root
    Assert-Equal 3 $cache.windows.Count 'read every group'
    Assert-Null $cache.windows[1].resetsAt 'missing reset for full quota'
    Assert-Null $cache.windows[2].resetsAt 'epoch for inactive window'
    $lines = New-Object 'System.Collections.Generic.List[object]'
    Write-AgyStatusLines $lines $cache
    Assert-True (($lines.text -join ' ') -match 'Demo Models.*weekly.*51') 'cached quota appears in status'
    Assert-Equal 1 $calls.Count 'status stays offline'
    $task.enabled = $true
    $task.prompt = 'private task'
    $task.model = 'mock-model'
    $task.schedule = @('08:00')
    $cfg.agy.enabled = $false
    Assert-Equal 0 @(Test-ConfigShape $cfg).Count 'master switch can disable AGY while preserving schedule'
    Assert-Null (Invoke-AgyTick @tick)
    $cfg.agy.enabled = $true
    Assert-False (Test-AgyArmed $cfg) 'global monitor wins'
    Assert-True (@(Test-ConfigShape $cfg).Count -gt 0)
    $cfg.mode = 'AutoAnchor'
    $task.enabled = 'false'
    Assert-False (Test-AgyArmed $cfg) 'strings cannot activate model calls'
    $task.enabled = $true
    foreach ($slot in '8:00','24:00','12:60') {
        $task.schedule = @($slot)
        Assert-True (@(Test-ConfigShape $cfg).Count -gt 0) "reject $slot"
    }
    $task.schedule = @('08:00')
    $proxy = $cfg.agy.proxy = 'http://other.invalid:8080'
    Assert-Equal 0 @(Test-ConfigShape $cfg).Count
    Assert-Null (Get-AgyDueSlot $cfg $now.AddHours(1)) 'late slots expire'
    $calls = @()
    $tick.Election.role = 'PASSIVE'
    Assert-Null (Invoke-AgyTick @tick)
    $tick.Election.role = 'DEGRADED'
    Assert-Null (Invoke-AgyTick @tick)
    Assert-Equal 0 $calls.Count
    $tick.Election.role = 'LEADER'
    Set-Backoff $root 60 'Codex only'
    Assert-Equal 'SENT' (Invoke-AgyTick @tick) 'Codex backoff does not stop AGY'
    Assert-Equal 'usage,-p,usage' ($calls -join ',') 'preflight, model call, verification'
    Assert-Equal 'ALREADY_CLAIMED' (Invoke-AgyTick @tick)
    $task.schedule = @('08:10')
    Assert-Equal 'DAILY_LIMIT' (Invoke-AgyTick @tick) 'schedule edit cannot reset daily budget'
    $task.schedule = @('08:00')
    $statePath = Join-Path $root 'runtime/agy.json'
    Write-JsonFileAtomic $statePath @{}
    Assert-Equal 'ALREADY_CLAIMED' (Invoke-AgyTick @tick) 'durable claim survives cache loss'
    $tick.Now = $now.AddDays(1)
    $timeoutSend = $true
    Assert-Equal 'TIMEOUT' (Invoke-AgyTick @tick)
    Assert-Equal 'BACKOFF' (Invoke-AgyTick @tick)
    $tick.Now = $tick.Now.AddMinutes(12)
    Assert-Equal 'ALREADY_CLAIMED' (Invoke-AgyTick @tick) 'do not repeat uncertain sends'
    $tick.Now = $now.AddDays(2)
    $failRead = 'proxyconnect refused'
    $calls = @()
    Assert-Equal 'PROXY_ERROR' (Invoke-AgyTick @tick)
    Assert-Equal 'usage' ($calls -join ',') 'no direct fallback'
    $failRead = '429'
    $tick.Now = $tick.Now.AddMinutes(12)
    Assert-Equal 'RATE_LIMITED' (Invoke-AgyTick @tick)
    Assert-Equal 'Codex only' (Get-BackoffState $root).reason
    $failRead = ''
    $tick.Now = $now.AddDays(3)
    $usage = $usage.Replace('0.51','0')
    Assert-Equal 'QUOTA_EMPTY' (Invoke-AgyTick @tick)
    $usage = $usage.Replace('remaining_fraction','changed')
    Assert-Equal 'UNKNOWN_QUOTA' (Invoke-AgyTick @tick)
    Assert-False ($calls -contains '-p') 'errors and exhausted quotas block sending'
    Assert-False ((Get-Content $statePath -Raw) -match 'private|proxy.invalid|other.invalid') 'no raw diagnostics, response, task or proxy'
    Set-PendingGlobalBackoff $root 60 'codex'
    Set-PendingGlobalBackoff $root 120 'agy' -Agy
    Assert-Equal 'codex' (Get-PendingGlobalBackoff $root).reason
    Assert-Equal 'agy' (Get-PendingGlobalBackoff $root -Agy).reason
    $cache.errorKind = 'PROXY_ERROR'
    $assessment = Get-StatusAssessment -Status @{ agy=$cache; configOk=$true } -KeeperRoot $root -Config $cfg
    Assert-Contains $assessment.findings.code 'AGY_UNAVAILABLE' 'AGY errors are visible in the overall status'
} finally { Remove-TestWorkspace $root }

$result = Get-TestResult
Write-Host "AGY $($result.checks) checks, $($result.failures) failures"
if ($result.failures) { exit 1 }
