function Write-WinUtilRemoteJsonResponse {
    <#
        .SYNOPSIS
            Writes a UTF-8 JSON response to an HttpListenerResponse.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Net.HttpListenerResponse]$Response,

        [Parameter(Mandatory)]
        [int]$StatusCode,

        [Parameter(Mandatory)]
        [object]$Body
    )

    $json = ConvertTo-Json -InputObject $Body -Compress -Depth 12
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $Response.StatusCode = $StatusCode
    $Response.ContentType = "application/json; charset=utf-8"
    $Response.ContentEncoding = [System.Text.Encoding]::UTF8
    $Response.ContentLength64 = $bytes.Length
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Response.OutputStream.Flush()
    $Response.Close()
}

function Write-WinUtilRemoteError {
    <#
        .SYNOPSIS
            Writes a standard API_SPEC.md JSON error response.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Net.HttpListenerResponse]$Response,

        [Parameter(Mandatory)]
        [int]$StatusCode,

        [Parameter(Mandatory)]
        [string]$Code,

        [Parameter(Mandatory)]
        [string]$Message,

        [hashtable]$Details
    )

    $errObj = [ordered]@{
        code    = $Code
        message = $Message
    }
    if ($null -ne $Details -and $Details.Count -gt 0) {
        $errObj["details"] = $Details
    }

    Write-WinUtilRemoteJsonResponse -Response $Response -StatusCode $StatusCode -Body ([ordered]@{
        error = $errObj
    })
}

function Read-WinUtilRemoteJsonBody {
    <#
        .SYNOPSIS
            Reads and parses a UTF-8 JSON request body from HttpListenerRequest.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Net.HttpListenerRequest]$Request
    )

    $encoding = if ($Request.ContentEncoding) { $Request.ContentEncoding } else { [System.Text.Encoding]::UTF8 }
    $reader = [System.IO.StreamReader]::new($Request.InputStream, $encoding)
    try {
        $raw = $reader.ReadToEnd()
    } finally {
        $reader.Dispose()
    }

    if ([string]::IsNullOrWhiteSpace($raw)) {
        return $null
    }

    return ($raw | ConvertFrom-Json -ErrorAction Stop)
}

function ConvertTo-WinUtilRemoteJobDto {
    <#
        .SYNOPSIS
            Converts an internal remote job record to the API_SPEC.md JSON representation.
    #>
    param(
        [Parameter(Mandatory)]
        $Job
    )

    $dto = [ordered]@{
        jobId            = $Job.jobId
        type             = $Job.type
        keys             = @($Job.keys)
        status           = $Job.status
        requiresApproval = [bool]$Job.requiresApproval
    }
    if (-not [string]::IsNullOrWhiteSpace($Job.approvalReason)) {
        $dto["approvalReason"] = $Job.approvalReason
    }
    $dto["progress"] = [ordered]@{
        completed   = [int]$Job.completed
        total       = [int]$Job.total
        currentItem = $Job.currentItem
    }
    if ($null -ne $Job.PSObject.Properties["itemStatuses"] -and $null -ne $Job.itemStatuses -and $Job.itemStatuses.Count -gt 0) {
        $dto["itemStatuses"] = $Job.itemStatuses
    }
    if ($null -ne $Job.PSObject.Properties["itemDetails"] -and $null -ne $Job.itemDetails -and $Job.itemDetails.Count -gt 0) {
        $dto["itemDetails"] = $Job.itemDetails
    }
    if ($null -ne $Job.PSObject.Properties["skipped"] -and $null -ne $Job.skipped -and @($Job.skipped).Count -gt 0) {
        $dto["skipped"] = @($Job.skipped)
    }
    if ($null -ne $Job.PSObject.Properties["errorMessage"] -and -not [string]::IsNullOrWhiteSpace($Job.errorMessage)) {
        $dto["errorMessage"] = $Job.errorMessage
    }
    $dto["createdAt"] = $Job.createdAt
    $dto["startedAt"] = $Job.startedAt
    $dto["finishedAt"] = $Job.finishedAt
    return $dto
}

function Test-WinUtilRemoteBearerAuth {
    <#
        .SYNOPSIS
            Validates the Authorization: Bearer <token> header against the active session token.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Net.HttpListenerRequest]$Request
    )

    $authHeader = $Request.Headers["Authorization"]
    if ([string]::IsNullOrWhiteSpace($authHeader)) {
        return $false
    }
    if ($authHeader -notmatch '^(?i)Bearer\s+(.+)$') {
        return $false
    }
    $provided = $matches[1].Trim()
    $remote = Initialize-WinUtilRemoteState

    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        $expected = $remote.SessionToken
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    return (Test-WinUtilRemoteConstantTimeEqual -Expected $expected -Provided $provided)
}

function Invoke-WinUtilRemotePairHandler {
    <#
        .SYNOPSIS
            Handles POST /api/pair: validates single-use 5-min QR token with rate limiting and issues a Bearer session token.
    #>
    param(
        [string]$RawBody
    )

    $remote = Initialize-WinUtilRemoteState
    $now = [DateTime]::UtcNow
    $rateWindowSeconds = 60
    $maxFailedAttempts = 5

    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        for ($i = $remote.FailedPairAttempts.Count - 1; $i -ge 0; $i--) {
            if (($now - $remote.FailedPairAttempts[$i]).TotalSeconds -gt $rateWindowSeconds) {
                $remote.FailedPairAttempts.RemoveAt($i)
            }
        }
        if ($remote.FailedPairAttempts.Count -ge $maxFailedAttempts) {
            return [pscustomobject]@{
                StatusCode = 429
                ErrorCode  = "TOO_MANY_ATTEMPTS"
                Message    = "Too many failed pairing attempts. Try again in a minute."
            }
        }
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    if ([string]::IsNullOrWhiteSpace($RawBody)) {
        [System.Threading.Monitor]::Enter($remote.Lock)
        try { $remote.FailedPairAttempts.Add($now) } finally { [System.Threading.Monitor]::Exit($remote.Lock) }
        return [pscustomobject]@{
            StatusCode = 400
            ErrorCode  = "BAD_REQUEST"
            Message    = "Request body must be valid JSON containing pairToken."
        }
    }

    try {
        $payload = $RawBody | ConvertFrom-Json -ErrorAction Stop
    } catch {
        [System.Threading.Monitor]::Enter($remote.Lock)
        try { $remote.FailedPairAttempts.Add($now) } finally { [System.Threading.Monitor]::Exit($remote.Lock) }
        return [pscustomobject]@{
            StatusCode = 400
            ErrorCode  = "BAD_REQUEST"
            Message    = "Malformed JSON request body."
        }
    }

    $providedToken = if ($null -ne $payload.pairToken) { [string]$payload.pairToken } else { "" }
    if ([string]::IsNullOrWhiteSpace($providedToken)) {
        [System.Threading.Monitor]::Enter($remote.Lock)
        try { $remote.FailedPairAttempts.Add($now) } finally { [System.Threading.Monitor]::Exit($remote.Lock) }
        return [pscustomobject]@{
            StatusCode = 400
            ErrorCode  = "BAD_REQUEST"
            Message    = "Missing required field: pairToken."
        }
    }

    $hadPreviousSession = $false
    $sessionId = $null
    $sessionToken = $null
    $pairedAt = $null

    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        $tokenMatches = Test-WinUtilRemoteConstantTimeEqual -Expected $remote.PairToken -Provided $providedToken
        if (-not $tokenMatches) {
            $remote.FailedPairAttempts.Add($now)
            return [pscustomobject]@{
                StatusCode = 410
                ErrorCode  = "PAIR_TOKEN_EXPIRED"
                Message    = "Pairing token is invalid, expired, or was already consumed."
            }
        }

        if ($remote.PairTokenConsumed -or $null -eq $remote.PairTokenExpiresAt -or $now -ge $remote.PairTokenExpiresAt) {
            $remote.FailedPairAttempts.Add($now)
            return [pscustomobject]@{
                StatusCode = 410
                ErrorCode  = "PAIR_TOKEN_EXPIRED"
                Message    = "Pairing token expired or was already consumed."
            }
        }

        $remote.PairTokenConsumed = $true
        $remote.FailedPairAttempts.Clear()
        $hadPreviousSession = -not [string]::IsNullOrEmpty($remote.SessionToken)
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    if ($hadPreviousSession) {
        Revoke-WinUtilRemoteSession -Reason "Replaced by newly paired device"
    }

    $sessionId = "sess_" + (New-WinUtilRemoteRandomHex -ByteCount 4)
    $sessionToken = "st_" + (New-WinUtilRemoteRandomHex -ByteCount 24)
    $pairedAt = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    $deviceName = if ($payload.deviceName) { [string]$payload.deviceName } else { "Mobile Client" }
    $clientVersion = if ($payload.clientVersion) { [string]$payload.clientVersion } else { "unknown" }

    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        $remote.SessionId = $sessionId
        $remote.SessionToken = $sessionToken
        $remote.PairedDeviceName = $deviceName
        $remote.PairedClientVersion = $clientVersion
        $remote.PairedAt = $pairedAt
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    Write-WinUtilLog -Component "Remote" -Message "Paired remote device '$deviceName' (client v$clientVersion, session $sessionId)."
    if (Get-Command Update-WinUtilRemoteUIStatus -ErrorAction SilentlyContinue) {
        Update-WinUtilRemoteUIStatus
    }

    $isElevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $body = [ordered]@{
        sessionId    = $sessionId
        sessionToken = $sessionToken
        host         = [ordered]@{
            hostName       = $env:COMPUTERNAME
            winUtilVersion = [string]$sync.version
            osVersion      = Get-WinUtilRemoteOsVersionString
            isElevated     = [bool]$isElevated
            dryRun         = [bool]$remote.DryRun
        }
        pairedAt     = $pairedAt
    }

    return [pscustomobject]@{
        StatusCode = 200
        Body       = $body
    }
}

function Get-WinUtilRemoteAppUpdatesPayload {
    <#
        .SYNOPSIS
            Queries available package updates on the host for GET /api/app-updates.
    #>
    $remote = Initialize-WinUtilRemoteState
    $pref = if ($sync.preferences -and $sync.preferences.packagemanager) { [string]$sync.preferences.packagemanager } else { "Winget" }
    $updates = @()
    if (Get-Command Get-WinUtilAvailableAppUpdates -ErrorAction SilentlyContinue) {
        $updates = @(Get-WinUtilAvailableAppUpdates -ManagerPreference $pref)
    }

    return [ordered]@{
        manager   = $pref
        dryRun    = [bool]$remote.DryRun
        updates   = @($updates)
        checkedAt = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    }
}

function Get-WinUtilRemoteConfigPayload {
    <#
        .SYNOPSIS
            Builds the GET /api/config response payload from $sync.configs and current jobs.
    #>
    param(
        [bool]$IncludeIcons = $true,
        [string]$LocalAddress = ""
    )

    $remote = Initialize-WinUtilRemoteState
    $activeRoute = if ($LocalAddress -and (Test-WinUtilTailscaleIpAddress -IpAddress $LocalAddress)) { "Tailscale" } else { "LAN" }

    $applications = [System.Collections.Generic.List[object]]::new()
    if ($sync.configs -and $sync.configs.applications) {
        foreach ($prop in $sync.configs.applications.PSObject.Properties) {
            $app = $prop.Value
            $key = [string]$prop.Name
            $iconKey = $key -replace '^WPFInstall', ''
            $applications.Add([ordered]@{
                key         = $key
                iconKey     = $iconKey
                name        = [string]$app.content
                category    = [string]$app.category
                description = [string]$app.description
                winget      = [string]$app.winget
                choco       = [string]$app.choco
                link        = [string]$app.link
            })
        }
    }

    $tweaks = [System.Collections.Generic.List[object]]::new()
    if ($sync.configs -and $sync.configs.tweaks) {
        foreach ($prop in $sync.configs.tweaks.PSObject.Properties) {
            $tweak = $prop.Value
            if ($tweak.Type -in @("Button", "Combobox")) {
                continue
            }
            $category = [string]$tweak.category
            $isCaution = $category -match 'CAUTION'
            $isReversible = [bool]($tweak.UndoScript -or $tweak.registry -or $tweak.service)
            $tweaks.Add([ordered]@{
                key              = [string]$prop.Name
                name             = [string]$tweak.Content
                category         = $category
                description      = [string]$tweak.Description
                caution          = [bool]$isCaution
                requiresApproval = [bool]$isCaution
                reversible       = [bool]$isReversible
            })
        }
    }

    $features = [System.Collections.Generic.List[object]]::new()
    if ($sync.configs -and $sync.configs.feature) {
        foreach ($prop in $sync.configs.feature.PSObject.Properties) {
            $feat = $prop.Value
            if ($feat.Type -eq "Button") {
                continue
            }
            $features.Add([ordered]@{
                key         = [string]$prop.Name
                name        = [string]$feat.Content
                category    = [string]$feat.category
                description = [string]$feat.Description
            })
        }
    }

    $updates = @(
        [ordered]@{
            key              = "WPFUpdatesdefault"
            name             = "Default (Out of Box) Settings"
            caution          = $false
            requiresApproval = $false
            description      = "Restores standard Windows Update policy."
        },
        [ordered]@{
            key              = "WPFUpdatessecurity"
            name             = "Security (Recommended) Settings"
            caution          = $false
            requiresApproval = $false
            description      = "Delays feature updates; installs security updates promptly."
        },
        [ordered]@{
            key              = "WPFUpdatesdisable"
            name             = "Disable ALL Updates"
            caution          = $true
            requiresApproval = $true
            description      = "Disables Windows Update services."
        }
    )

    $icons = [ordered]@{}
    if ($IncludeIcons -and $sync.configs -and $sync.configs.icons) {
        foreach ($prop in $sync.configs.icons.PSObject.Properties) {
            $icons[[string]$prop.Name] = [string]$prop.Value
        }
    }

    $jobs = [System.Collections.Generic.List[object]]::new()
    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        foreach ($job in $remote.Jobs) {
            $jobs.Add((ConvertTo-WinUtilRemoteJobDto -Job $job))
        }
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    return [ordered]@{
        host    = [ordered]@{
            hostName       = $env:COMPUTERNAME
            winUtilVersion = [string]$sync.version
            dryRun         = [bool]$remote.DryRun
            activeRoute    = $activeRoute
        }
        catalog = [ordered]@{
            applications = @($applications)
            tweaks       = @($tweaks)
            features     = @($features)
            updates      = @($updates)
        }
        icons   = $icons
        jobs    = @($jobs)
    }
}

function Invoke-WinUtilRemoteActionHandler {
    <#
        .SYNOPSIS
            Handles POST /api/actions with strict $sync.configs allowlisting, approval gating, and control actions.
    #>
    param(
        [string]$RawBody
    )

    $remote = Initialize-WinUtilRemoteState
    if ([string]::IsNullOrWhiteSpace($RawBody)) {
        return [pscustomobject]@{ StatusCode = 400; ErrorCode = "BAD_REQUEST"; Message = "Request body must be valid JSON." }
    }

    try {
        $payload = $RawBody | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return [pscustomobject]@{ StatusCode = 400; ErrorCode = "BAD_REQUEST"; Message = "Malformed JSON request body." }
    }

    $actionType = if ($null -ne $payload.type) { [string]$payload.type } else { "" }
    $catalogTypes = @("install", "uninstall", "upgrade_all", "apply_tweaks", "undo_tweaks", "apply_features", "set_updates")
    $controlTypes = @("approve_job", "reject_job", "cancel_job", "confirm_reboot")

    if ($actionType -notin ($catalogTypes + $controlTypes)) {
        return [pscustomobject]@{
            StatusCode = 400
            ErrorCode  = "BAD_REQUEST"
            Message    = "Unsupported action type: '$actionType'."
        }
    }

    if ($actionType -in $controlTypes) {
        $jobId = if ($null -ne $payload.jobId) { [string]$payload.jobId } else { "" }
        if ([string]::IsNullOrWhiteSpace($jobId)) {
            return [pscustomobject]@{ StatusCode = 400; ErrorCode = "BAD_REQUEST"; Message = "Missing required field: jobId." }
        }

        $targetJob = $null
        $emitQueued = $false
        $emitCompletedStatus = $null
        $needReboot = $false

        [System.Threading.Monitor]::Enter($remote.Lock)
        try {
            $targetJob = $remote.Jobs | Where-Object { $_.jobId -eq $jobId } | Select-Object -First 1
            if ($null -eq $targetJob) {
                return [pscustomobject]@{ StatusCode = 409; ErrorCode = "CONFLICT"; Message = "Unknown jobId: $jobId" }
            }

            switch ($actionType) {
                "approve_job" {
                    if ($targetJob.status -ne "awaiting_approval") {
                        return [pscustomobject]@{ StatusCode = 409; ErrorCode = "CONFLICT"; Message = "Job $jobId is in status '$($targetJob.status)', not awaiting_approval." }
                    }
                    $targetJob.status = "queued"
                    $remote.JobQueue.Add($targetJob.jobId)
                    $emitQueued = $true
                }
                "reject_job" {
                    if ($targetJob.status -ne "awaiting_approval") {
                        return [pscustomobject]@{ StatusCode = 409; ErrorCode = "CONFLICT"; Message = "Job $jobId is in status '$($targetJob.status)', not awaiting_approval." }
                    }
                    $targetJob.status = "rejected"
                    $targetJob.finishedAt = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
                    $emitCompletedStatus = "rejected"
                }
                "cancel_job" {
                    if ($targetJob.status -in @("queued", "awaiting_approval")) {
                        $null = $remote.JobQueue.Remove($targetJob.jobId)
                        if ($targetJob.PSObject.Properties["desktopQueueId"] -and -not [string]::IsNullOrWhiteSpace($targetJob.desktopQueueId)) {
                            [System.Threading.Monitor]::Enter($sync.SyncRoot)
                            try {
                                if ($sync.JobQueue) {
                                    for ($qIdx = $sync.JobQueue.Count - 1; $qIdx -ge 0; $qIdx--) {
                                        if ($sync.JobQueue[$qIdx].Id -eq $targetJob.desktopQueueId) {
                                            $sync.JobQueue.RemoveAt($qIdx)
                                            break
                                        }
                                    }
                                }
                            } finally {
                                [System.Threading.Monitor]::Exit($sync.SyncRoot)
                            }
                            if (Get-Command Invoke-WPFUIThread -ErrorAction SilentlyContinue) {
                                try { Invoke-WPFUIThread -Async -ScriptBlock { Update-WinUtilJobQueueUI } } catch { $null = $_ }
                            }
                        }
                        $targetJob.status = "cancelled"
                        $targetJob.finishedAt = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
                        $emitCompletedStatus = "cancelled"
                    } elseif ($targetJob.status -eq "running") {
                        $targetJob.cancelRequested = $true
                    } else {
                        return [pscustomobject]@{ StatusCode = 409; ErrorCode = "CONFLICT"; Message = "Job $jobId cannot be cancelled from status '$($targetJob.status)'." }
                    }
                }
                "confirm_reboot" {
                    if (-not $targetJob.rebootRequired) {
                        return [pscustomobject]@{ StatusCode = 409; ErrorCode = "CONFLICT"; Message = "Job $jobId does not have a pending reboot requirement." }
                    }
                    $targetJob.rebootConfirmed = $true
                    $needReboot = $true
                }
            }
            $jobDto = ConvertTo-WinUtilRemoteJobDto -Job $targetJob
        } finally {
            [System.Threading.Monitor]::Exit($remote.Lock)
        }

        if ($emitQueued) {
            $null = Publish-WinUtilRemoteEvent -EventName "job_queued" -Data ([ordered]@{
                jobId  = $jobDto.jobId
                type   = $jobDto.type
                keys   = @($jobDto.keys)
                status = "queued"
                ts     = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
            })
            $null = $remote.QueueSignal.Set()
        }
        if ($emitCompletedStatus) {
            $null = Publish-WinUtilRemoteEvent -EventName "job_completed" -Data ([ordered]@{
                jobId      = $jobDto.jobId
                status     = $emitCompletedStatus
                succeeded  = @()
                failed     = @()
                durationMs = 0
                ts         = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
            })
        }
        if ($needReboot) {
            if ($remote.DryRun) {
                Add-WinUtilRemoteLogLine -JobId $jobDto.jobId -Stream "stdout" -Line "[DRY-RUN] Reboot confirmed for $($jobDto.jobId) - skipping system restart."
                Send-WinUtilRemoteLogBatch -JobId $jobDto.jobId -Force
            } else {
                Write-WinUtilLog -Component "Remote" -Message "Remote reboot confirmed for job $($jobDto.jobId); scheduling system restart in 5 seconds."
                Start-Process -FilePath "shutdown.exe" -ArgumentList @("/r", "/t", "5", "/c", "WinUtil Remote confirmed reboot") -NoNewWindow
            }
        }

        return [pscustomobject]@{
            StatusCode = 200
            Body       = [ordered]@{ job = $jobDto }
        }
    }

    # Catalog execution validation
    $rawKeys = @($payload.keys | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
    if ($actionType -eq "upgrade_all" -and $rawKeys.Count -eq 0) {
        $rawKeys = @("WPFInstallUpgrade")
    }
    if ($rawKeys.Count -eq 0) {
        return [pscustomobject]@{ StatusCode = 400; ErrorCode = "BAD_REQUEST"; Message = "Missing or empty 'keys' array." }
    }

    if ($actionType -eq "set_updates" -and $rawKeys.Count -ne 1) {
        return [pscustomobject]@{ StatusCode = 400; ErrorCode = "BAD_REQUEST"; Message = "set_updates requires exactly one update preset key." }
    }

    $invalidKeys = [System.Collections.Generic.List[string]]::new()
    $cautionKeys = [System.Collections.Generic.List[string]]::new()

    foreach ($key in $rawKeys) {
        switch ($actionType) {
            { $_ -in @("install", "uninstall") } {
                $appExists = $false
                if ($sync.configs.applicationsHashtable) {
                    $appExists = $sync.configs.applicationsHashtable.ContainsKey($key)
                } elseif ($sync.configs.applications) {
                    $appExists = $null -ne $sync.configs.applications.PSObject.Properties[$key]
                }
                if (-not $appExists) { $invalidKeys.Add($key) }
            }
            { $_ -in @("apply_tweaks", "undo_tweaks") } {
                $tweakProp = if ($sync.configs.tweaks) { $sync.configs.tweaks.PSObject.Properties[$key] } else { $null }
                if ($null -eq $tweakProp -or $tweakProp.Value.Type -in @("Button", "Combobox")) {
                    $invalidKeys.Add($key)
                } elseif ($actionType -eq "apply_tweaks" -and ([string]$tweakProp.Value.category -match 'CAUTION')) {
                    $cautionKeys.Add($key)
                }
            }
            "apply_features" {
                $featProp = if ($sync.configs.feature) { $sync.configs.feature.PSObject.Properties[$key] } else { $null }
                if ($null -eq $featProp -or $featProp.Value.Type -eq "Button") {
                    $invalidKeys.Add($key)
                }
            }
            "upgrade_all" {
                $isDottedPkgId = $key -match '^[A-Za-z0-9][A-Za-z0-9_\-+]*\.[A-Za-z0-9._\-+]+$'
                $inCatalog = $false
                if ($sync.configs -and $sync.configs.applicationsHashtable) {
                    foreach ($entry in $sync.configs.applicationsHashtable.GetEnumerator()) {
                        if ($entry.Value.winget -eq $key -or $entry.Value.choco -eq $key) {
                            $inCatalog = $true
                            break
                        }
                    }
                }
                if ($key -ne "WPFInstallUpgrade" -and -not $isDottedPkgId -and -not $inCatalog) {
                    $invalidKeys.Add($key)
                }
            }
            "set_updates" {
                if ($key -notin @("WPFUpdatesdefault", "WPFUpdatessecurity", "WPFUpdatesdisable")) {
                    $invalidKeys.Add($key)
                } elseif ($key -eq "WPFUpdatesdisable") {
                    $cautionKeys.Add($key)
                }
            }
        }
    }

    if ($invalidKeys.Count -gt 0) {
        return [pscustomobject]@{
            StatusCode = 400
            ErrorCode  = "INVALID_KEY"
            Message    = "Unknown or unsupported key(s) for '$actionType': $($invalidKeys -join ', ')"
            Details    = @{ invalidKeys = @($invalidKeys) }
        }
    }

    $requiresApproval = $cautionKeys.Count -gt 0
    $approvalReason = $null
    if ($requiresApproval) {
        if ($actionType -eq "set_updates") {
            $approvalReason = "Disabling Windows Update stops security updates and requires explicit approval."
        } else {
            $approvalReason = "Contains $($cautionKeys.Count) caution tweak ($($cautionKeys -join ', ')) that is not easily reversible."
        }
    }

    $clientRequestId = if ($null -ne $payload.clientRequestId) { [string]$payload.clientRequestId } else { $null }
    $createdAt = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")

    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        if (-not [string]::IsNullOrWhiteSpace($clientRequestId)) {
            $existing = $remote.Jobs | Where-Object { $_.clientRequestId -eq $clientRequestId } | Select-Object -First 1
            if ($null -ne $existing) {
                return [pscustomobject]@{
                    StatusCode = 202
                    Body       = [ordered]@{ job = (ConvertTo-WinUtilRemoteJobDto -Job $existing) }
                }
            }
        }

        $remote.JobSeq++
        $jobId = "job_{0:D4}" -f [int]$remote.JobSeq
        $status = if ($requiresApproval) { "awaiting_approval" } else { "queued" }

        $jobObj = [pscustomobject]@{
            jobId            = $jobId
            clientRequestId  = $clientRequestId
            type             = $actionType
            keys             = @($rawKeys)
            status           = $status
            requiresApproval = [bool]$requiresApproval
            approvalReason   = $approvalReason
            completed        = 0
            total            = $rawKeys.Count
            currentItem      = $null
            itemStatuses     = [ordered]@{}
            itemDetails      = [ordered]@{}
            skipped          = @()
            errorMessage     = $null
            createdAt        = $createdAt
            startedAt        = $null
            finishedAt       = $null
            cancelRequested  = $false
            rebootRequired   = $false
            rebootConfirmed  = $false
        }
        $remote.Jobs.Add($jobObj)
        if (-not $requiresApproval) {
            $remote.JobQueue.Add($jobId)
        }
        $jobDto = ConvertTo-WinUtilRemoteJobDto -Job $jobObj
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    if ($requiresApproval) {
        $null = Publish-WinUtilRemoteEvent -EventName "approval_required" -Data ([ordered]@{
            jobId  = $jobDto.jobId
            keys   = @($cautionKeys)
            reason = $approvalReason
            ts     = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        })
    } else {
        $null = Publish-WinUtilRemoteEvent -EventName "job_queued" -Data ([ordered]@{
            jobId  = $jobDto.jobId
            type   = $jobDto.type
            keys   = @($jobDto.keys)
            status = "queued"
            ts     = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        })
        $null = $remote.QueueSignal.Set()
    }

    return [pscustomobject]@{
        StatusCode = 202
        Body       = [ordered]@{ job = $jobDto }
    }
}

function Get-WinUtilRemoteSseReplayBuffer {
    <#
        .SYNOPSIS
            Returns buffered SSE events with Id strictly greater than LastEventId.
    #>
    param(
        [long]$LastEventId = 0
    )

    $remote = Initialize-WinUtilRemoteState
    [System.Threading.Monitor]::Enter($remote.EventLock)
    try {
        return @($remote.EventBuffer | Where-Object { $_.Id -gt $LastEventId })
    } finally {
        [System.Threading.Monitor]::Exit($remote.EventLock)
    }
}

function Start-WinUtilRemoteSseClient {
    <#
        .SYNOPSIS
            Attaches an SSE client context to the dedicated SSE runspace pool and streams events + 15s heartbeats.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    param(
        [Parameter(Mandatory)]
        [System.Net.HttpListenerContext]$Context
    )

    $remote = Initialize-WinUtilRemoteState
    $lastEventId = [long]0
    $headerLastId = $Context.Request.Headers["Last-Event-ID"]
    if (-not [string]::IsNullOrWhiteSpace($headerLastId)) {
        [void][long]::TryParse($headerLastId.Trim(), [ref]$lastEventId)
    }

    $response = $Context.Response
    $response.StatusCode = 200
    $response.ContentType = "text/event-stream; charset=utf-8"
    $response.SendChunked = $true
    $response.AddHeader("Cache-Control", "no-cache")
    $response.AddHeader("X-Accel-Buffering", "no")

    $activeJobCount = 0
    $sessionId = $null
    $dryRun = [bool]$remote.DryRun
    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        $sessionId = $remote.SessionId
        $activeJobCount = @($remote.Jobs | Where-Object { $_.status -in @("queued", "awaiting_approval", "running") }).Count
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    $client = [pscustomobject]@{
        Id             = [guid]::NewGuid().ToString()
        Queue          = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
        Signal         = [System.Threading.AutoResetEvent]::new($false)
        CloseRequested = $false
        Response       = $response
    }

    $connectedPayload = ConvertTo-Json -InputObject ([ordered]@{
        sessionId  = $sessionId
        dryRun     = $dryRun
        activeJobs = $activeJobCount
        serverTime = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    }) -Compress
    $client.Queue.Enqueue("event: connected`ndata: $connectedPayload`n`n")

    [System.Threading.Monitor]::Enter($remote.EventLock)
    try {
        if ($lastEventId -gt 0) {
            foreach ($evt in $remote.EventBuffer) {
                if ($evt.Id -gt $lastEventId) {
                    $client.Queue.Enqueue($evt.WireText)
                }
            }
        }
        $remote.SseClients.Add($client)
    } finally {
        [System.Threading.Monitor]::Exit($remote.EventLock)
    }

    $null = $client.Signal.Set()

    $ps = [powershell]::Create()
    $ps.RunspacePool = $remote.SseRunspacePool
    [void]$ps.AddScript({
        param($Client, $Remote)

        $stream = $Client.Response.OutputStream
        try {
            while (-not $Remote.StopRequested) {
                $frame = $null
                while ($Client.Queue.TryDequeue([ref]$frame)) {
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($frame)
                    $stream.Write($bytes, 0, $bytes.Length)
                    $stream.Flush()
                }

                if ($Client.CloseRequested) {
                    break
                }

                $signaled = $Client.Signal.WaitOne(15000)
                if (-not $signaled -and -not $Remote.StopRequested -and -not $Client.CloseRequested) {
                    $hb = [System.Text.Encoding]::UTF8.GetBytes(": heartbeat`n`n")
                    $stream.Write($hb, 0, $hb.Length)
                    $stream.Flush()
                }
            }
        } catch {
            Write-Verbose "SSE client disconnected: $($_.Exception.Message)"
        } finally {
            [System.Threading.Monitor]::Enter($Remote.EventLock)
            try {
                $null = $Remote.SseClients.Remove($Client)
            } finally {
                [System.Threading.Monitor]::Exit($Remote.EventLock)
            }
            try { $Client.Response.Close() } catch { $null = $_ }
            try { $Client.Signal.Dispose() } catch { $null = $_ }
        }
    }).AddParameter("Client", $client).AddParameter("Remote", $remote)

    $null = $ps.BeginInvoke()
}

function Invoke-WinUtilRemoteHttpRequest {
    <#
        .SYNOPSIS
            Dispatches an incoming HttpListenerContext to the matching API_SPEC.md endpoint.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Net.HttpListenerContext]$Context
    )

    $request = $Context.Request
    $response = $Context.Response
    $path = $request.Url.AbsolutePath.TrimEnd('/')
    if ([string]::IsNullOrEmpty($path)) { $path = "/" }
    $method = $request.HttpMethod.ToUpperInvariant()

    try {
        if ($path -eq "/api/pair") {
            if ($method -ne "POST") {
                Write-WinUtilRemoteError -Response $response -StatusCode 405 -Code "METHOD_NOT_ALLOWED" -Message "Use POST for /api/pair."
                return
            }
            $encoding = if ($request.ContentEncoding) { $request.ContentEncoding } else { [System.Text.Encoding]::UTF8 }
            $reader = [System.IO.StreamReader]::new($request.InputStream, $encoding)
            try { $rawBody = $reader.ReadToEnd() } finally { $reader.Dispose() }

            $result = Invoke-WinUtilRemotePairHandler -RawBody $rawBody
            if ($result.StatusCode -eq 200) {
                Write-WinUtilRemoteJsonResponse -Response $response -StatusCode 200 -Body $result.Body
            } else {
                Write-WinUtilRemoteError -Response $response -StatusCode $result.StatusCode -Code $result.ErrorCode -Message $result.Message -Details $result.Details
            }
            return
        }

        if ($path -in @("/api/config", "/api/actions", "/api/events", "/api/app-updates")) {
            if (-not (Test-WinUtilRemoteBearerAuth -Request $request)) {
                Write-WinUtilRemoteError -Response $response -StatusCode 401 -Code "UNAUTHORIZED" -Message "Missing, expired, or revoked Bearer session token."
                return
            }

            switch ($path) {
                "/api/app-updates" {
                    if ($method -ne "GET") {
                        Write-WinUtilRemoteError -Response $response -StatusCode 405 -Code "METHOD_NOT_ALLOWED" -Message "Use GET for /api/app-updates."
                        return
                    }
                    $payload = Get-WinUtilRemoteAppUpdatesPayload
                    Write-WinUtilRemoteJsonResponse -Response $response -StatusCode 200 -Body $payload
                }
                "/api/config" {
                    if ($method -ne "GET") {
                        Write-WinUtilRemoteError -Response $response -StatusCode 405 -Code "METHOD_NOT_ALLOWED" -Message "Use GET for /api/config."
                        return
                    }
                    $incParam = $request.QueryString["includeIcons"]
                    $includeIcons = -not [string]::Equals($incParam, "false", [StringComparison]::OrdinalIgnoreCase)
                    $localAddr = if ($request.LocalEndPoint) { $request.LocalEndPoint.Address.ToString() } else { "" }
                    $payload = Get-WinUtilRemoteConfigPayload -IncludeIcons $includeIcons -LocalAddress $localAddr
                    Write-WinUtilRemoteJsonResponse -Response $response -StatusCode 200 -Body $payload
                }
                "/api/actions" {
                    if ($method -ne "POST") {
                        Write-WinUtilRemoteError -Response $response -StatusCode 405 -Code "METHOD_NOT_ALLOWED" -Message "Use POST for /api/actions."
                        return
                    }
                    $encoding = if ($request.ContentEncoding) { $request.ContentEncoding } else { [System.Text.Encoding]::UTF8 }
                    $reader = [System.IO.StreamReader]::new($request.InputStream, $encoding)
                    try { $rawBody = $reader.ReadToEnd() } finally { $reader.Dispose() }

                    $result = Invoke-WinUtilRemoteActionHandler -RawBody $rawBody
                    if ($result.StatusCode -in @(200, 202)) {
                        Write-WinUtilRemoteJsonResponse -Response $response -StatusCode $result.StatusCode -Body $result.Body
                    } else {
                        Write-WinUtilRemoteError -Response $response -StatusCode $result.StatusCode -Code $result.ErrorCode -Message $result.Message -Details $result.Details
                    }
                }
                "/api/events" {
                    if ($method -ne "GET") {
                        Write-WinUtilRemoteError -Response $response -StatusCode 405 -Code "METHOD_NOT_ALLOWED" -Message "Use GET for /api/events."
                        return
                    }
                    Start-WinUtilRemoteSseClient -Context $Context
                }
            }
            return
        }

        Write-WinUtilRemoteError -Response $response -StatusCode 404 -Code "NOT_FOUND" -Message "Unknown endpoint: $path"
    } catch {
        Write-WinUtilLog -Level "ERROR" -Component "Remote" -Message "Unhandled error handling $method $path : $($_.Exception.Message)"
        try {
            Write-WinUtilRemoteError -Response $response -StatusCode 500 -Code "INTERNAL_ERROR" -Message "Internal server error."
        } catch {
            try { $response.Close() } catch { $null = $_ }
        }
    }
}
