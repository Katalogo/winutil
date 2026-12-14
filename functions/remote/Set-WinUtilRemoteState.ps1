function Initialize-WinUtilRemoteState {
    <#
        .SYNOPSIS
            Ensures $sync.Remote is initialized with all thread-safe structures required by the remote host.
    #>
    param(
        [int]$Port = 48720,
        [switch]$DryRun,
        [switch]$Enabled
    )

    if ($null -eq $sync) {
        throw "WinUtil shared `$sync hashtable is not initialized."
    }

    if ($null -eq $sync.Remote) {
        $sync.Remote = [Hashtable]::Synchronized(@{
            Enabled             = [bool]$Enabled
            Port                = $Port
            DryRun              = [bool]$DryRun
            Running             = $false
            Listener            = $null
            ServerPowerShell    = $null
            ServerHandle        = $null
            ServerRunspace      = $null
            WorkerPowerShell    = $null
            WorkerHandle        = $null
            WorkerRunspace      = $null
            BatcherPowerShell   = $null
            BatcherHandle       = $null
            BatcherRunspace     = $null
            SseRunspacePool     = $null
            StopRequested       = $false
            FirewallRuleName    = "WinUtil-Remote-Temp"
            BaseUrls            = @()
            PairToken           = $null
            PairTokenExpiresAt  = $null
            PairTokenConsumed   = $false
            FailedPairAttempts  = [System.Collections.Generic.List[datetime]]::new()
            SessionId           = $null
            SessionToken        = $null
            PairedDeviceName    = $null
            PairedClientVersion = $null
            PairedAt            = $null
            JobSeq              = 0
            Jobs                = [System.Collections.Generic.List[object]]::new()
            JobQueue            = [System.Collections.Generic.List[string]]::new()
            QueueSignal         = [System.Threading.AutoResetEvent]::new($false)
            ActiveJobId         = $null
            ActiveJobSource     = $null
            EventSeq            = 0
            EventBuffer         = [System.Collections.Generic.List[object]]::new()
            EventMaxSize        = 500
            SseClients          = [System.Collections.Generic.List[object]]::new()
            LogBatch            = [System.Collections.Generic.List[object]]::new()
            ModalWindow         = $null
            Lock                = [object]::new()
            EventLock           = [object]::new()
            LogBatchLock        = [object]::new()
        })
    }

    return $sync.Remote
}

function New-WinUtilRemoteRandomHex {
    <#
        .SYNOPSIS
            Generates cryptographically random lowercase hex bytes compatible with PS 5.1 and PS 7+.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    param(
        [int]$ByteCount = 16
    )

    $bytes = [byte[]]::new($ByteCount)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }

    $sb = [System.Text.StringBuilder]::new($ByteCount * 2)
    foreach ($b in $bytes) {
        [void]$sb.Append($b.ToString("x2"))
    }
    return $sb.ToString()
}

function Test-WinUtilRemoteConstantTimeEqual {
    <#
        .SYNOPSIS
            Constant-time UTF-8 string comparison for Bearer and pairing tokens.
    #>
    param(
        [string]$Expected,
        [string]$Provided
    )

    if ([string]::IsNullOrEmpty($Expected) -or [string]::IsNullOrEmpty($Provided)) {
        return $false
    }

    $a = [System.Text.Encoding]::UTF8.GetBytes($Expected)
    $b = [System.Text.Encoding]::UTF8.GetBytes($Provided)
    if ($a.Length -ne $b.Length) {
        return $false
    }

    $diff = 0
    for ($i = 0; $i -lt $a.Length; $i++) {
        $diff = $diff -bor ($a[$i] -bxor $b[$i])
    }
    return ($diff -eq 0)
}

function New-WinUtilRemotePairToken {
    <#
        .SYNOPSIS
            Generates a fresh single-use pairing token valid for 300 seconds (5 minutes).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    param(
        [int]$TtlSeconds = 300
    )

    $remote = Initialize-WinUtilRemoteState
    $token = "pt_" + (New-WinUtilRemoteRandomHex -ByteCount 16)
    $expiresAt = [DateTime]::UtcNow.AddSeconds($TtlSeconds)

    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        $remote.PairToken = $token
        $remote.PairTokenExpiresAt = $expiresAt
        $remote.PairTokenConsumed = $false
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    return [pscustomobject]@{
        PairToken = $token
        ExpiresAt = $expiresAt
    }
}

function Get-WinUtilRemoteQrPayload {
    <#
        .SYNOPSIS
            Builds the compact JSON payload string encoded in the desktop QR code per API_SPEC.md.
    #>
    $remote = Initialize-WinUtilRemoteState
    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        if (-not $remote.PairToken -or $remote.PairTokenConsumed -or [DateTime]::UtcNow -ge $remote.PairTokenExpiresAt) {
            $tokenInfo = New-WinUtilRemotePairToken
            $pairToken = $tokenInfo.PairToken
            $expiresAt = $tokenInfo.ExpiresAt
        } else {
            $pairToken = $remote.PairToken
            $expiresAt = $remote.PairTokenExpiresAt
        }
        $baseUrls = @($remote.BaseUrls)
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    if ($baseUrls.Count -eq 0) {
        $baseUrls = @("http://127.0.0.1:$($remote.Port)")
    }

    $payload = [ordered]@{
        v         = 1
        hostName  = $env:COMPUTERNAME
        baseUrls  = @($baseUrls)
        pairToken = $pairToken
        expiresAt = $expiresAt.ToString("yyyy-MM-ddTHH:mm:ssZ")
    }

    return ($payload | ConvertTo-Json -Compress -Depth 5)
}

function Get-WinUtilRemoteOsVersionString {
    <#
        .SYNOPSIS
            Returns a human-readable Windows version string such as "Windows 11 24H2 (26100)".
    #>
    try {
        $cv = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" -ErrorAction Stop
        $product = if ($cv.ProductName) { $cv.ProductName } else { "Windows" }
        if ($cv.CurrentBuild -and [int]$cv.CurrentBuild -ge 22000 -and $product -match 'Windows 10') {
            $product = $product -replace 'Windows 10', 'Windows 11'
        }
        $displayVersion = if ($cv.DisplayVersion) { $cv.DisplayVersion } elseif ($cv.ReleaseId) { $cv.ReleaseId } else { "" }
        $build = $cv.CurrentBuild
        if ($displayVersion -and $build) {
            return "$product $displayVersion ($build)".Trim()
        }
        if ($build) {
            return "$product ($build)".Trim()
        }
    } catch {
        Write-Verbose "Could not read Windows CurrentVersion registry key: $($_.Exception.Message)"
    }
    return [Environment]::OSVersion.VersionString
}

function Publish-WinUtilRemoteEvent {
    <#
        .SYNOPSIS
            Appends an SSE event to the 500-item ring buffer and broadcasts it to all connected SSE clients.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$EventName,

        [Parameter(Mandatory)]
        [object]$Data
    )

    $remote = Initialize-WinUtilRemoteState
    $dataJson = ConvertTo-Json -InputObject $Data -Compress -Depth 10

    [System.Threading.Monitor]::Enter($remote.EventLock)
    try {
        $remote.EventSeq++
        $seq = [long]$remote.EventSeq
        $wireText = "id: $seq`nevent: $EventName`ndata: $dataJson`n`n"
        $entry = [pscustomobject]@{
            Id       = $seq
            Event    = $EventName
            DataJson = $dataJson
            WireText = $wireText
        }
        $remote.EventBuffer.Add($entry)
        while ($remote.EventBuffer.Count -gt $remote.EventMaxSize) {
            $remote.EventBuffer.RemoveAt(0)
        }

        foreach ($client in @($remote.SseClients)) {
            try {
                $client.Queue.Enqueue($wireText)
                $null = $client.Signal.Set()
            } catch {
                Write-Verbose "Failed to queue SSE event for client: $($_.Exception.Message)"
            }
        }
        return $seq
    } finally {
        [System.Threading.Monitor]::Exit($remote.EventLock)
    }
}

function Add-WinUtilRemoteLogLine {
    <#
        .SYNOPSIS
            Buffers a job log line for 150ms batched log_chunk SSE emission.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$JobId,

        [ValidateSet("stdout", "stderr")]
        [string]$Stream = "stdout",

        [Parameter(Mandatory)]
        [string]$Line
    )

    $remote = Initialize-WinUtilRemoteState
    $trimmed = $Line.TrimEnd("`r", "`n")
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        return
    }

    $flushNow = $false
    [System.Threading.Monitor]::Enter($remote.LogBatchLock)
    try {
        $batch = $remote.LogBatch | Where-Object { $_.JobId -eq $JobId -and $_.Stream -eq $Stream } | Select-Object -First 1
        if ($null -eq $batch) {
            $batch = [pscustomobject]@{
                JobId      = $JobId
                Stream     = $Stream
                Lines      = [System.Collections.Generic.List[string]]::new()
                FirstAdded = [DateTime]::UtcNow
            }
            $remote.LogBatch.Add($batch)
        }
        $batch.Lines.Add($trimmed)
        if ($batch.Lines.Count -ge 50) {
            $flushNow = $true
        }
    } finally {
        [System.Threading.Monitor]::Exit($remote.LogBatchLock)
    }

    if ($flushNow) {
        Send-WinUtilRemoteLogBatch -JobId $JobId -Force
    }
}

function Send-WinUtilRemoteLogBatch {
    <#
        .SYNOPSIS
            Flushes buffered log lines older than 150ms (or all lines when -Force is set) as log_chunk SSE events.
    #>
    param(
        [string]$JobId,
        [switch]$Force
    )

    $remote = Initialize-WinUtilRemoteState
    $now = [DateTime]::UtcNow
    $toEmit = [System.Collections.Generic.List[object]]::new()

    [System.Threading.Monitor]::Enter($remote.LogBatchLock)
    try {
        for ($i = $remote.LogBatch.Count - 1; $i -ge 0; $i--) {
            $batch = $remote.LogBatch[$i]
            if ($JobId -and $batch.JobId -ne $JobId) {
                continue
            }
            $ageMs = ($now - $batch.FirstAdded).TotalMilliseconds
            if ($Force -or $ageMs -ge 150) {
                if ($batch.Lines.Count -gt 0) {
                    $toEmit.Add([pscustomobject]@{
                        JobId  = $batch.JobId
                        Stream = $batch.Stream
                        Lines  = @($batch.Lines)
                    })
                }
                $remote.LogBatch.RemoveAt($i)
            }
        }
    } finally {
        [System.Threading.Monitor]::Exit($remote.LogBatchLock)
    }

    # Preserve oldest-first order after reverse removal
    for ($i = $toEmit.Count - 1; $i -ge 0; $i--) {
        $item = $toEmit[$i]
        $null = Publish-WinUtilRemoteEvent -EventName "log_chunk" -Data ([ordered]@{
            jobId  = $item.JobId
            stream = $item.Stream
            lines  = @($item.Lines)
            ts     = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        })
    }
}

function Revoke-WinUtilRemoteSession {
    <#
        .SYNOPSIS
            Revokes any active Bearer session, emits session_revoked, and signals SSE clients to close.
    #>
    param(
        [string]$Reason = "Revoked by desktop host"
    )

    $remote = Initialize-WinUtilRemoteState
    $hadSession = $false

    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        $hadSession = -not [string]::IsNullOrEmpty($remote.SessionToken)
        $remote.SessionId = $null
        $remote.SessionToken = $null
        $remote.PairedDeviceName = $null
        $remote.PairedClientVersion = $null
        $remote.PairedAt = $null
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    if ($hadSession) {
        $null = Publish-WinUtilRemoteEvent -EventName "session_revoked" -Data ([ordered]@{
            reason = $Reason
            ts     = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        })
    }

    [System.Threading.Monitor]::Enter($remote.EventLock)
    try {
        foreach ($client in @($remote.SseClients)) {
            try {
                $client.CloseRequested = $true
                $null = $client.Signal.Set()
            } catch {
                Write-Verbose "Failed to signal SSE client closure: $($_.Exception.Message)"
            }
        }
    } finally {
        [System.Threading.Monitor]::Exit($remote.EventLock)
    }

    if (Get-Command Update-WinUtilRemoteUIStatus -ErrorAction SilentlyContinue) {
        Update-WinUtilRemoteUIStatus
    }
}

function ConvertTo-WinUtilRemoteDesktopJobSpec {
    <#
        .SYNOPSIS
            Maps a desktop Start-WinUtilJob invocation to an API_SPEC.md job type and key list.
    #>
    param(
        [string]$Name,
        [string]$Description,
        [hashtable]$Parameters = @{}
    )

    $resolvePkgKeys = {
        param([object[]]$Packages)
        $resolved = [System.Collections.Generic.List[string]]::new()
        $ht = if ($sync.configs) { $sync.configs.applicationsHashtable } else { $null }
        foreach ($pkg in @($Packages)) {
            if ($null -eq $pkg) { continue }
            $matchedKey = $null
            if ($ht) {
                foreach ($entry in $ht.GetEnumerator()) {
                    if ([object]::ReferenceEquals($entry.Value, $pkg)) {
                        $matchedKey = [string]$entry.Key
                        break
                    }
                }
            }
            if ($matchedKey) {
                $resolved.Add($matchedKey)
            } elseif ($pkg.PSObject.Properties["key"] -and $pkg.key) {
                $resolved.Add([string]$pkg.key)
            } elseif ($pkg.PSObject.Properties["winget"] -and $pkg.winget -and $pkg.winget -ne "na") {
                $resolved.Add([string]$pkg.winget)
            } elseif ($pkg.PSObject.Properties["content"] -and $pkg.content) {
                $resolved.Add([string]$pkg.content)
            }
        }
        return @($resolved)
    }

    $type = $null
    $keys = @()

    switch ($Name) {
        "Install" {
            $type = "install"
            $keys = & $resolvePkgKeys $Parameters.PackagesToInstall
            if ($keys.Count -eq 0 -and $sync.selectedApps) {
                $keys = @($sync.selectedApps | ForEach-Object { [string]$_ })
            }
        }
        "Uninstall" {
            $type = "uninstall"
            $keys = & $resolvePkgKeys $Parameters.PackagesToUninstall
            if ($keys.Count -eq 0 -and $sync.selectedApps) {
                $keys = @($sync.selectedApps | ForEach-Object { [string]$_ })
            }
        }
        "Upgrade all Applications" {
            $type = "upgrade_all"
            $keys = @("WPFInstallUpgrade")
        }
        "Tweaks" {
            $type = "apply_tweaks"
            $keys = @($Parameters.Tweaks | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { [string]$_ })
            if ($Parameters.DnsProvider -and $Parameters.DnsProvider -ne "Default") {
                $keys += @("DNS:$($Parameters.DnsProvider)")
            }
        }
        "Undo tweaks" {
            $type = "undo_tweaks"
            $keys = @($Parameters.Tweaks | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { [string]$_ })
            if ($keys.Count -eq 0) { $keys = @("WPFundoall") }
        }
        "Features" {
            $type = "apply_features"
            $keys = @($Parameters.Features | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { [string]$_ })
        }
        default {
            $btn = if ($Parameters -and $Parameters.ContainsKey("Button")) { [string]$Parameters.Button } else { "" }
            if ($btn -in @("WPFUpdatesdefault", "WPFUpdatessecurity", "WPFUpdatesdisable")) {
                $type = "set_updates"
                $keys = @($btn)
            } else {
                $slug = ($Name.ToLowerInvariant() -replace '[^a-z0-9]+', '_').Trim('_')
                if ([string]::IsNullOrWhiteSpace($slug)) { $slug = "job" }
                $type = "desktop_$slug"
                if ($btn) {
                    $keys = @($btn)
                } elseif (-not [string]::IsNullOrWhiteSpace($Description)) {
                    $keys = @($Description)
                } else {
                    $keys = @($Name)
                }
            }
        }
    }

    if ($keys.Count -eq 0) {
        $keys = @(if (-not [string]::IsNullOrWhiteSpace($Description)) { $Description } else { $Name })
    }

    return [pscustomobject]@{
        Type  = $type
        Keys  = @($keys)
        Total = [Math]::Max(@($keys).Count, 1)
    }
}

function Register-WinUtilRemoteDesktopJob {
    <#
        .SYNOPSIS
            Mirrors a desktop Start-WinUtilJob (queued or running) into $sync.Remote and publishes SSE lifecycle events.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    param(
        [Parameter(Mandatory)]
        [string]$Name,
        [string]$Description,
        [hashtable]$Parameters = @{},
        [string]$DesktopQueueId,
        [string]$ExistingJobId,
        [switch]$QueuedOnly
    )

    if ($null -eq $sync -or $null -eq $sync.Remote -or -not $sync.Remote.Running) {
        return $null
    }

    $remote = $sync.Remote
    $now = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    $spec = ConvertTo-WinUtilRemoteDesktopJobSpec -Name $Name -Description $Description -Parameters $Parameters
    $emitQueued = $false
    $jobDto = $null

    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        $jobObj = $null
        if (-not [string]::IsNullOrWhiteSpace($ExistingJobId)) {
            $jobObj = $remote.Jobs | Where-Object { $_.jobId -eq $ExistingJobId } | Select-Object -First 1
        }
        if ($null -eq $jobObj) {
            $remote.JobSeq++
            $jobId = "job_{0:D4}" -f [int]$remote.JobSeq
            $jobObj = [pscustomobject]@{
                jobId            = $jobId
                clientRequestId  = $null
                desktopQueueId   = $DesktopQueueId
                source           = "desktop"
                type             = $spec.Type
                keys             = @($spec.Keys)
                status           = if ($QueuedOnly) { "queued" } else { "running" }
                requiresApproval = $false
                approvalReason   = $null
                completed        = 0
                total            = $spec.Total
                currentItem      = $null
                lastPercent      = -1
                itemStatuses     = [ordered]@{}
                itemDetails      = [ordered]@{}
                skipped          = @()
                errorMessage     = $null
                createdAt        = $now
                startedAt        = if ($QueuedOnly) { $null } else { $now }
                finishedAt       = $null
                cancelRequested  = $false
                rebootRequired   = $false
                rebootConfirmed  = $false
            }
            $remote.Jobs.Add($jobObj)
            $emitQueued = $true
        } else {
            if (-not $QueuedOnly) {
                $jobObj.status = "running"
                $jobObj.startedAt = $now
            }
        }

        if (-not $QueuedOnly) {
            $remote.ActiveJobId = $jobObj.jobId
            $remote.ActiveJobSource = "desktop"
        }

        $jobDto = [pscustomobject]@{
            jobId = $jobObj.jobId
            type  = $jobObj.type
            keys  = @($jobObj.keys)
            total = [int]$jobObj.total
        }
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    if ($emitQueued) {
        $null = Publish-WinUtilRemoteEvent -EventName "job_queued" -Data ([ordered]@{
            jobId  = $jobDto.jobId
            type   = $jobDto.type
            keys   = @($jobDto.keys)
            status = "queued"
            ts     = $now
        })
    }

    if (-not $QueuedOnly) {
        $null = Publish-WinUtilRemoteEvent -EventName "job_started" -Data ([ordered]@{
            jobId = $jobDto.jobId
            keys  = @($jobDto.keys)
            total = $jobDto.total
            ts    = $now
        })
        Add-WinUtilRemoteLogLine -JobId $jobDto.jobId -Stream "stdout" -Line "[Desktop] Started '$Name' ($($jobDto.keys -join ', '))."
    }

    return $jobDto.jobId
}

function Update-WinUtilRemoteDesktopJobTargets {
    <#
        .SYNOPSIS
            Updates an active desktop job's key list and total count after update discovery resolves individual packages.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseSingularNouns", "")]
    param(
        [Parameter(Mandatory)]
        [string]$JobId,

        [Parameter(Mandatory)]
        [string[]]$Keys
    )

    if ($null -eq $sync -or $null -eq $sync.Remote -or -not $sync.Remote.Running -or $Keys.Count -eq 0) {
        return
    }

    $remote = $sync.Remote
    $now = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    $updatedTotal = [int]$Keys.Count

    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        $jobObj = $remote.Jobs | Where-Object { $_.jobId -eq $JobId } | Select-Object -First 1
        if ($null -eq $jobObj -or $jobObj.status -ne "running") {
            return
        }
        $jobObj.keys = @($Keys)
        $jobObj.total = $updatedTotal
        $jobObj.completed = 0
        $jobObj.lastPercent = 0
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    $null = Publish-WinUtilRemoteEvent -EventName "job_started" -Data ([ordered]@{
        jobId = $JobId
        keys  = @($Keys)
        total = $updatedTotal
        ts    = $now
    })
}

function Update-WinUtilRemoteDesktopProgress {
    <#
        .SYNOPSIS
            Mirrors Step-WinUtilJob progress updates for active desktop jobs to connected SSE clients.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    param(
        [Parameter(Mandatory)]
        [string]$JobId,
        [string]$Status,
        [int]$Percent = -1
    )

    if ($null -eq $sync -or $null -eq $sync.Remote -or -not $sync.Remote.Running) {
        return
    }

    $remote = $sync.Remote
    $emit = $false
    $completed = 0
    $total = 1
    $currentItem = $Status
    $pct = 0

    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        if ($remote.ActiveJobId -ne $JobId -or $remote.ActiveJobSource -ne "desktop") {
            return
        }
        $jobObj = $remote.Jobs | Where-Object { $_.jobId -eq $JobId } | Select-Object -First 1
        if ($null -eq $jobObj -or $jobObj.status -ne "running") {
            return
        }

        $total = [Math]::Max([int]$jobObj.total, 1)
        if ($Percent -ge 0) {
            $pct = [Math]::Min([Math]::Max($Percent, 0), 100)
            $completed = [int][Math]::Floor(($pct / 100.0) * $total)
            $jobObj.completed = $completed
        } else {
            $completed = [int]$jobObj.completed
            $pct = [int](($completed / $total) * 100)
        }
        if (-not [string]::IsNullOrWhiteSpace($Status)) {
            $jobObj.currentItem = $Status
        } else {
            $currentItem = $jobObj.currentItem
        }

        if ($jobObj.lastPercent -ne $pct -or -not [string]::IsNullOrWhiteSpace($Status)) {
            $jobObj.lastPercent = $pct
            $emit = $true
        }
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    if ($emit) {
        $null = Publish-WinUtilRemoteEvent -EventName "job_progress" -Data ([ordered]@{
            jobId       = $JobId
            completed   = $completed
            total       = $total
            currentItem = $currentItem
            percent     = $pct
            ts          = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        })
    }
}

function Update-WinUtilRemoteDesktopItemOutcome {
    <#
        .SYNOPSIS
            Records per-package outcome and skip/failure reason for an active desktop job and streams it to mobile clients.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    param(
        [Parameter(Mandatory)]
        [string]$JobId,
        [Parameter(Mandatory)]
        [string]$Key,
        [Parameter(Mandatory)]
        [string]$Outcome,
        [string]$Detail,
        [int]$CompletedCount = 0,
        [int]$TotalCount = 1
    )

    if ($null -eq $sync -or $null -eq $sync.Remote -or -not $sync.Remote.Running) {
        return
    }

    $remote = $sync.Remote
    $label = switch ($Outcome) {
        "Succeeded" { "Installed" }
        "Skipped"   { "Skipped" }
        "Failed"    { "Failed" }
        default     { $Outcome }
    }
    $cleanDetail = if ([string]::IsNullOrWhiteSpace($Detail) -or $Detail -eq "exit code 0") { $null } else { $Detail.Trim() }
    $statusesCopy = $null
    $detailsCopy = $null

    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        $jobObj = $remote.Jobs | Where-Object { $_.jobId -eq $JobId } | Select-Object -First 1
        if ($null -eq $jobObj) { return }
        if ($null -eq $jobObj.itemStatuses) { $jobObj.itemStatuses = [ordered]@{} }
        if ($null -eq $jobObj.itemDetails) { $jobObj.itemDetails = [ordered]@{} }
        $jobObj.itemStatuses[$Key] = $label
        if ($cleanDetail -and ($Outcome -in @("Skipped", "Failed") -or $cleanDetail -match 'restart')) {
            $jobObj.itemDetails[$Key] = $cleanDetail
        }
        if ($Outcome -eq "Skipped") {
            $curSkipped = [System.Collections.Generic.List[string]]::new()
            foreach ($s in @($jobObj.skipped)) { if (-not [string]::IsNullOrWhiteSpace($s)) { $curSkipped.Add([string]$s) } }
            if (-not $curSkipped.Contains($Key)) { $curSkipped.Add($Key) }
            $jobObj.skipped = @($curSkipped)
        }
        if ($Outcome -in @("Skipped", "Failed") -and $cleanDetail) {
            $line = "${Key}: $label - $cleanDetail"
            if ([string]::IsNullOrWhiteSpace($jobObj.errorMessage)) {
                $jobObj.errorMessage = $line
            } else {
                $jobObj.errorMessage = "$($jobObj.errorMessage)`n$line"
            }
        }
        $jobObj.completed = $CompletedCount
        $statusesCopy = [ordered]@{}
        foreach ($k in $jobObj.itemStatuses.Keys) { $statusesCopy[$k] = $jobObj.itemStatuses[$k] }
        $detailsCopy = [ordered]@{}
        foreach ($k in $jobObj.itemDetails.Keys) { $detailsCopy[$k] = $jobObj.itemDetails[$k] }
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    $pct = [int](($CompletedCount / [Math]::Max($TotalCount, 1)) * 100)
    $null = Publish-WinUtilRemoteEvent -EventName "job_progress" -Data ([ordered]@{
        jobId        = $JobId
        completed    = $CompletedCount
        total        = [Math]::Max($TotalCount, 1)
        currentItem  = "$Key ($label)"
        percent      = $pct
        currentPhase = $label
        itemStatuses = $statusesCopy
        itemDetails  = $detailsCopy
        ts           = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    })
}

function Stop-WinUtilRemoteDesktopQueuedJob {
    <#
        .SYNOPSIS
            Marks a desktop-queued job cancelled when removed from the desktop queue UI.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    param(
        [Parameter(Mandatory)]
        [string]$JobId
    )

    if ($null -eq $sync -or $null -eq $sync.Remote) {
        return
    }

    $remote = $sync.Remote
    $now = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    $emit = $false

    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        $jobObj = $remote.Jobs | Where-Object { $_.jobId -eq $JobId } | Select-Object -First 1
        if ($null -ne $jobObj -and $jobObj.status -eq "queued") {
            $jobObj.status = "cancelled"
            $jobObj.finishedAt = $now
            $emit = $true
        }
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    if ($emit) {
        $null = Publish-WinUtilRemoteEvent -EventName "job_completed" -Data ([ordered]@{
            jobId      = $JobId
            status     = "cancelled"
            succeeded  = @()
            failed     = @()
            durationMs = 0
            ts         = $now
        })
    }
}

function Complete-WinUtilRemoteDesktopJob {
    <#
        .SYNOPSIS
            Finalizes a mirrored desktop job and emits log_chunk flush + job_completed/job_failed SSE events.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    param(
        [Parameter(Mandatory)]
        [string]$JobId,

        [ValidateSet("completed", "failed", "cancelled")]
        [string]$Status = "completed",

        [int]$DurationMs = 0,
        [string]$ErrorMessage
    )

    if ($null -eq $sync -or $null -eq $sync.Remote) {
        return
    }

    $remote = $sync.Remote
    Send-WinUtilRemoteLogBatch -JobId $JobId -Force
    $now = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    $keys = @()
    $jobType = ""

    [System.Threading.Monitor]::Enter($remote.Lock)
    $statusesCopy = [ordered]@{}
    $detailsCopy = [ordered]@{}
    $skippedList = @()
    $storedError = $null
    try {
        if ($remote.ActiveJobId -eq $JobId) {
            $remote.ActiveJobId = $null
            $remote.ActiveJobSource = $null
        }
        $jobObj = $remote.Jobs | Where-Object { $_.jobId -eq $JobId } | Select-Object -First 1
        if ($null -eq $jobObj -or $jobObj.status -in @("completed", "failed", "cancelled", "rejected")) {
            return
        }
        $jobType = $jobObj.type
        $keys = @($jobObj.keys)
        $jobObj.status = $Status
        $jobObj.finishedAt = $now
        if ($Status -eq "failed" -and -not [string]::IsNullOrWhiteSpace($ErrorMessage)) {
            $jobObj.errorMessage = $ErrorMessage
        }
        if ($Status -eq "completed") {
            $jobObj.completed = [int]$jobObj.total
        }
        $rebootRequired = ($Status -eq "completed") -and (($jobType -eq "apply_features") -or ($jobType -eq "set_updates" -and $keys.Count -gt 0 -and $keys[0] -in @("WPFUpdatesdefault", "WPFUpdatesdisable")))
        $jobObj.rebootRequired = [bool]$rebootRequired
        if ($null -ne $jobObj.itemStatuses) {
            foreach ($k in $jobObj.itemStatuses.Keys) { $statusesCopy[$k] = $jobObj.itemStatuses[$k] }
        }
        if ($null -ne $jobObj.itemDetails) {
            foreach ($k in $jobObj.itemDetails.Keys) { $detailsCopy[$k] = $jobObj.itemDetails[$k] }
        }
        $skippedList = @($jobObj.skipped)
        $storedError = $jobObj.errorMessage
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    if ($rebootRequired) {
        $reason = if ($jobType -eq "apply_features") {
            "Feature changes require a system restart"
        } else {
            "Windows Update policy changes require a system restart"
        }
        $null = Publish-WinUtilRemoteEvent -EventName "reboot_required" -Data ([ordered]@{
            jobId    = $JobId
            reason   = $reason
            canDefer = $true
            ts       = $now
        })
    }

    if ($Status -eq "failed") {
        $errMsg = if (-not [string]::IsNullOrWhiteSpace($ErrorMessage)) { $ErrorMessage } elseif (-not [string]::IsNullOrWhiteSpace($storedError)) { $storedError } else { "Desktop operation failed. See logs for details." }
        $null = Publish-WinUtilRemoteEvent -EventName "job_failed" -Data ([ordered]@{
            jobId        = $JobId
            status       = "failed"
            error        = $errMsg
            itemStatuses = $statusesCopy
            itemDetails  = $detailsCopy
            ts           = $now
        })
    } else {
        $succeeded = if ($Status -eq "completed") { @($keys | Where-Object { $_ -notin $skippedList }) } else { @() }
        $failedList = @()
        $null = Publish-WinUtilRemoteEvent -EventName "job_completed" -Data ([ordered]@{
            jobId        = $JobId
            status       = $Status
            succeeded    = $succeeded
            failed       = $failedList
            skipped      = $skippedList
            itemStatuses = $statusesCopy
            itemDetails  = $detailsCopy
            error        = $storedError
            durationMs   = $DurationMs
            ts           = $now
        })
    }
}
