function Start-WinUtilRemoteServer {
    <#
        .SYNOPSIS
            Starts the WinUtil Remote HttpListener, SSE runspace pool, log batcher, and background worker runspace.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    param(
        [int]$Port,
        [switch]$DryRun
    )

    $remote = Initialize-WinUtilRemoteState
    if ($PSBoundParameters.ContainsKey("Port")) {
        $remote.Port = $Port
    }
    if ($PSBoundParameters.ContainsKey("DryRun")) {
        $remote.DryRun = [bool]$DryRun
    }

    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        if ($remote.Running) {
            return $remote
        }
        $remote.StopRequested = $false
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    $endpoints = Get-WinUtilRemoteEndpointInfo -Port $remote.Port
    $remote.BaseUrls = @($endpoints.BaseUrls)
    if ($endpoints.PublicLanAliases.Count -gt 0) {
        Write-WinUtilLog -Level "WARN" -Component "Remote" -Message "Network adapter(s) [$($endpoints.PublicLanAliases -join ', ')] are set to Public profile; switch to Private in Windows Settings if your phone cannot reach $($remote.BaseUrls[0])."
    }

    $listener = [System.Net.HttpListener]::new()
    $boundAny = $false
    foreach ($prefix in $endpoints.Prefixes) {
        try {
            $listener.Prefixes.Add($prefix)
        } catch {
            Write-WinUtilLog -Level "WARN" -Component "Remote" -Message "Could not register listener prefix '$prefix': $($_.Exception.Message)"
        }
    }

    try {
        $listener.Start()
        $boundAny = $true
    } catch {
        # Retry with loopback-only if a LAN interface prefix failed to bind
        Write-WinUtilLog -Level "WARN" -Component "Remote" -Message "Listener failed to bind all prefixes ($($_.Exception.Message)); retrying loopback prefixes."
        try { $listener.Close() } catch { $null = $_ }
        $listener = [System.Net.HttpListener]::new()
        $listener.Prefixes.Add("http://127.0.0.1:$($remote.Port)/")
        $listener.Prefixes.Add("http://localhost:$($remote.Port)/")
        $listener.Start()
        $boundAny = $true
        $remote.BaseUrls = @("http://127.0.0.1:$($remote.Port)")
    }

    if (-not $boundAny) {
        throw "Failed to start HttpListener on port $($remote.Port)."
    }

    $null = Add-WinUtilRemoteFirewallRule -Port $remote.Port -RuleName $remote.FirewallRuleName
    $null = New-WinUtilRemotePairToken

    $sessionState = New-WinUtilSessionState

    $ssePool = [runspacefactory]::CreateRunspacePool(1, 8, $sessionState, $Host)
    $ssePool.Open()

    $serverRs = [runspacefactory]::CreateRunspace($Host, $sessionState)
    $serverRs.Open()
    $serverPs = [powershell]::Create()
    $serverPs.Runspace = $serverRs
    [void]$serverPs.AddScript({
        $listener = $sync.Remote.Listener
        while (-not $sync.Remote.StopRequested -and $listener -and $listener.IsListening) {
            $context = $null
            try {
                $context = $listener.GetContext()
                Invoke-WinUtilRemoteHttpRequest -Context $context
            } catch [System.Net.HttpListenerException] {
                if ($sync.Remote.StopRequested) { break }
            } catch [System.ObjectDisposedException] {
                break
            } catch {
                if ($sync.Remote.StopRequested) { break }
                Write-WinUtilLog -Level "WARN" -Component "Remote" -Message "HTTP listener loop error: $($_.Exception.Message)"
                if ($null -ne $context) {
                    try {
                        $context.Response.StatusCode = 500
                        $context.Response.Close()
                    } catch {
                        $null = $_
                    }
                }
            }
        }
    })

    $workerRs = [runspacefactory]::CreateRunspace($Host, $sessionState)
    $workerRs.Open()
    $workerPs = [powershell]::Create()
    $workerPs.Runspace = $workerRs
    [void]$workerPs.AddScript({ Start-WinUtilRemoteWorkerLoop })

    $batcherRs = [runspacefactory]::CreateRunspace($Host, $sessionState)
    $batcherRs.Open()
    $batcherPs = [powershell]::Create()
    $batcherPs.Runspace = $batcherRs
    [void]$batcherPs.AddScript({
        while (-not $sync.Remote.StopRequested) {
            Start-Sleep -Milliseconds 150
            try {
                Send-WinUtilRemoteLogBatch
            } catch {
                Write-Verbose "Log batch flush error: $($_.Exception.Message)"
            }
        }
    })

    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        $remote.Listener = $listener
        $remote.SseRunspacePool = $ssePool
        $remote.ServerRunspace = $serverRs
        $remote.ServerPowerShell = $serverPs
        $remote.WorkerRunspace = $workerRs
        $remote.WorkerPowerShell = $workerPs
        $remote.BatcherRunspace = $batcherRs
        $remote.BatcherPowerShell = $batcherPs
        $remote.Running = $true
        $remote.Enabled = $true
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    $remote.ServerHandle = $serverPs.BeginInvoke()
    $remote.WorkerHandle = $workerPs.BeginInvoke()
    $remote.BatcherHandle = $batcherPs.BeginInvoke()

    $modeLabel = if ($remote.DryRun) { " [DRY-RUN]" } else { "" }
    Write-WinUtilLog -Component "Remote" -Message "WinUtil Remote server started$modeLabel on: $($remote.BaseUrls -join ', ')"
    Write-WinUtilHost "WinUtil Remote$modeLabel listening on: $($remote.BaseUrls -join ', ') (pairToken: $($remote.PairToken))" -ForegroundColor Cyan
    if ($endpoints.PublicLanAliases.Count -gt 0) {
        Write-WinUtilHost "WARNING: Adapter(s) [$($endpoints.PublicLanAliases -join ', ')] are on a Public profile; Windows Firewall blocks phone access until switched to Private (click Mobile Remote -> Set Network to Private)." -ForegroundColor Yellow
    }

    if (Get-Command Update-WinUtilRemoteUIStatus -ErrorAction SilentlyContinue) {
        Update-WinUtilRemoteUIStatus
    }

    return $remote
}

function Stop-WinUtilRemoteServer {
    <#
        .SYNOPSIS
            Stops HttpListener, revokes active sessions, disposes remote runspaces, and removes the temporary firewall rule.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    param(
        [switch]$NoWait
    )

    if ($null -eq $sync -or $null -eq $sync.Remote) {
        return
    }

    $remote = $sync.Remote
    $wasRunning = $false
    [System.Threading.Monitor]::Enter($remote.Lock)
    try {
        $wasRunning = [bool]$remote.Running -or ($null -ne $remote.Listener)
        $remote.StopRequested = $true
        $remote.Running = $false
        $remote.Enabled = $false
        $remote.PairToken = $null
        $remote.PairTokenExpiresAt = $null
        $remote.PairTokenConsumed = $false
    } finally {
        [System.Threading.Monitor]::Exit($remote.Lock)
    }

    if ($wasRunning) {
        Revoke-WinUtilRemoteSession -Reason "Remote server stopped"
        if (-not $NoWait) {
            Start-Sleep -Milliseconds 100
        }
    }

    try { $null = $remote.QueueSignal.Set() } catch { $null = $_ }

    if ($null -ne $remote.Listener) {
        try { $remote.Listener.Stop() } catch { $null = $_ }
        try { $remote.Listener.Close() } catch { $null = $_ }
        $remote.Listener = $null
    }

    if (-not $NoWait) {
        foreach ($pair in @(
            @("ServerPowerShell", "ServerHandle", "ServerRunspace"),
            @("WorkerPowerShell", "WorkerHandle", "WorkerRunspace"),
            @("BatcherPowerShell", "BatcherHandle", "BatcherRunspace")
        )) {
            $psProp = $pair[0]
            $handleProp = $pair[1]
            $rsProp = $pair[2]

            $ps = $remote[$psProp]
            $rs = $remote[$rsProp]
            if ($null -ne $ps) {
                try { $ps.Stop() } catch { $null = $_ }
                try { $ps.Dispose() } catch { $null = $_ }
                $remote[$psProp] = $null
            }
            $remote[$handleProp] = $null
            if ($null -ne $rs) {
                try { $rs.Close() } catch { $null = $_ }
                try { $rs.Dispose() } catch { $null = $_ }
                $remote[$rsProp] = $null
            }
        }

        if ($null -ne $remote.SseRunspacePool) {
            try { $remote.SseRunspacePool.Close() } catch { $null = $_ }
            try { $remote.SseRunspacePool.Dispose() } catch { $null = $_ }
            $remote.SseRunspacePool = $null
        }
    }

    Remove-WinUtilRemoteFirewallRule -RuleName $remote.FirewallRuleName

    if ($wasRunning) {
        Write-WinUtilLog -Component "Remote" -Message "WinUtil Remote server stopped and temporary firewall rule removed."
    }

    if (Get-Command Update-WinUtilRemoteUIStatus -ErrorAction SilentlyContinue) {
        Update-WinUtilRemoteUIStatus
    }
}
