function Update-WinUtilRemoteCheckboxState {
    <#
        .SYNOPSIS
            Updates desktop WPF checkbox/toggle states via $sync.Form.Dispatcher.Invoke for remote-executed keys.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    param(
        [Parameter(Mandatory)]
        [string]$ActionType,

        [Parameter(Mandatory)]
        [string[]]$Keys
    )

    if (-not (Test-WinUtilUIAlive)) {
        return
    }

    $state = [pscustomobject]@{
        ActionType = $ActionType
        Keys       = $Keys
        Sync       = $sync
    }

    $sync.Form.Dispatcher.Invoke(
        [System.Windows.Threading.DispatcherPriority]::Normal,
        [System.Action[object]]{
            param($Arg)
            foreach ($key in $Arg.Keys) {
                switch ($Arg.ActionType) {
                    { $_ -in @("apply_tweaks", "undo_tweaks") } {
                        $checked = ($Arg.ActionType -eq "apply_tweaks")
                        if ($Arg.Sync.ToggleStatusCache) {
                            $Arg.Sync.ToggleStatusCache.Remove($key)
                        }
                        $ctrl = $Arg.Sync[$key]
                        if ($null -ne $ctrl -and $ctrl -is [System.Windows.Controls.Primitives.ToggleButton]) {
                            $ctrl.IsChecked = $checked
                        }
                    }
                    "apply_features" {
                        $ctrl = $Arg.Sync[$key]
                        if ($null -ne $ctrl -and $ctrl -is [System.Windows.Controls.CheckBox]) {
                            $ctrl.IsChecked = $true
                        }
                    }
                    { $_ -in @("install", "uninstall") } {
                        $ctrlName = $key.Replace('-', '_')
                        $ctrl = $Arg.Sync[$ctrlName]
                        if ($null -ne $ctrl -and $ctrl -is [System.Windows.Controls.CheckBox]) {
                            $ctrl.IsChecked = ($Arg.ActionType -eq "install")
                        }
                    }
                }
            }
        },
        $state
    )
}

function Resolve-WinUtilRemoteUpgradeTargets {
    <#
        .SYNOPSIS
            Resolves upgrade_all job targets via Get-WinUtilAvailableAppUpdates and updates job metadata + logs.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseSingularNouns", "")]
    param(
        [Parameter(Mandatory)]
        $Job,

        [string]$ManagerPreference = "Winget",

        [switch]$DryRunFallback
    )

    Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[Updates] Searching for available $ManagerPreference updates..."
    Step-WinUtilJob -Status "Searching for available $ManagerPreference updates..." -State "Indeterminate"

    $discovered = @()
    if (Get-Command Get-WinUtilAvailableAppUpdates -ErrorAction SilentlyContinue) {
        $discovered = @(Get-WinUtilAvailableAppUpdates -ManagerPreference $ManagerPreference)
    }

    $requestedKeys = @($Job.keys | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $isUpgradeAll = ($requestedKeys.Count -eq 0) -or ($requestedKeys -contains "WPFInstallUpgrade")

    $targets = [System.Collections.Generic.List[object]]::new()
    if ($isUpgradeAll) {
        foreach ($d in $discovered) { $targets.Add($d) }
    } else {
        $byId = @{}
        foreach ($d in $discovered) { $byId[$d.id] = $d }
        foreach ($reqId in $requestedKeys) {
            if ($byId.ContainsKey($reqId)) {
                $targets.Add($byId[$reqId])
            } else {
                $targets.Add([pscustomobject]@{
                    id               = $reqId
                    name             = $reqId
                    currentVersion   = ""
                    availableVersion = "latest"
                    source           = if ($ManagerPreference -eq "Choco") { "chocolatey" } else { "winget" }
                    manager          = if ($ManagerPreference -eq "Choco") { "choco" } else { "winget" }
                })
            }
        }
    }

    if ($targets.Count -eq 0 -and $DryRunFallback -and $isUpgradeAll -and -not (Get-Command Get-WinUtilAvailableAppUpdates -ErrorAction SilentlyContinue)) {
        $targets.Add([pscustomobject]@{
            id               = "WPFInstallUpgrade"
            name             = "Upgrade All Applications"
            currentVersion   = ""
            availableVersion = ""
            source           = $ManagerPreference.ToLowerInvariant()
            manager          = $ManagerPreference.ToLowerInvariant()
        })
    }

    if ($targets.Count -gt 0) {
        $ids = @($targets | ForEach-Object { [string]$_.id })
        $Job.keys = $ids
        $Job.total = $targets.Count
        $null = Publish-WinUtilRemoteEvent -EventName "job_started" -Data ([ordered]@{
            jobId = $Job.jobId
            keys  = $ids
            total = $targets.Count
            ts    = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        })
        Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[Updates] Found $($targets.Count) application update(s):"
        foreach ($u in $targets) {
            $verText = if ($u.currentVersion -and $u.availableVersion) { "$($u.currentVersion) -> $($u.availableVersion)" } else { "update available" }
            Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[Updates]   - $($u.name) [$($u.id)] ($verText)"
        }
    } else {
        Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[Updates] All applications are up to date (0 upgrades available)."
    }

    return @($targets)
}

function Invoke-WinUtilRemoteDryRunJob {
    <#
        .SYNOPSIS
            Simulates a queued remote job in -DryRun mode without modifying packages, services, or the registry.
    #>
    param(
        [Parameter(Mandatory)]
        $Job
    )

    $managerPref = if ($sync.preferences.packagemanager) { $sync.preferences.packagemanager } else { "Winget" }
    if ($Job.type -eq "upgrade_all") {
        $upgradeTargets = @(Resolve-WinUtilRemoteUpgradeTargets -Job $Job -ManagerPreference $managerPref -DryRunFallback)
        if ($upgradeTargets.Count -eq 0) {
            return [pscustomobject]@{
                Status         = "completed"
                Succeeded      = @()
                Failed         = @()
                RebootRequired = $false
                RebootReason   = $null
                ErrorMessage   = $null
            }
        }
        $succeededUpg = [System.Collections.Generic.List[string]]::new()
        $totalUpg = $upgradeTargets.Count
        $dryStatuses = [ordered]@{}
        foreach ($u in $upgradeTargets) { $dryStatuses[[string]$u.id] = "Pending" }

        for ($i = 0; $i -lt $totalUpg; $i++) {
            if ($Job.cancelRequested -or $sync.Remote.StopRequested) {
                return [pscustomobject]@{
                    Status         = "cancelled"
                    Succeeded      = @($succeededUpg)
                    Failed         = @()
                    RebootRequired = $false
                    RebootReason   = $null
                    ErrorMessage   = $null
                }
            }
            $u = $upgradeTargets[$i]
            $pkgId = [string]$u.id
            $verSuffix = if ($u.currentVersion -and $u.availableVersion) { " ($($u.currentVersion) -> $($u.availableVersion))" } else { "" }

            $dryStatuses[$pkgId] = "Downloading 45% (Dry-Run)"
            $pctDl = [int]((($i + 0.45) / [Math]::Max($totalUpg, 1)) * 100)
            $Job.currentItem = "$($u.name) - Downloading (Dry-Run)"
            $Job.completed = $i
            Step-WinUtilJob -Status "[Dry-Run] Downloading $($u.name) ($($i + 1)/$totalUpg)" -Percent $pctDl
            $null = Publish-WinUtilRemoteEvent -EventName "job_progress" -Data ([ordered]@{
                jobId           = $Job.jobId
                completed       = $i
                total           = $totalUpg
                currentItem     = "$($u.name)$verSuffix - Downloading (Dry-Run)"
                percent         = $pctDl
                currentPhase    = "Downloading"
                downloadPercent = 45
                downloadedBytes = [long]4500000
                totalBytes      = [long]10000000
                itemStatuses    = $dryStatuses
                ts              = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
            })
            Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[DRY-RUN] [$($i + 1)/$totalUpg] Simulating download of $($u.name) [$pkgId]$verSuffix..."
            Start-Sleep -Milliseconds 150

            $dryStatuses[$pkgId] = "Installing (Dry-Run)"
            $pctInst = [int]((($i + 0.85) / [Math]::Max($totalUpg, 1)) * 100)
            $null = Publish-WinUtilRemoteEvent -EventName "job_progress" -Data ([ordered]@{
                jobId           = $Job.jobId
                completed       = $i
                total           = $totalUpg
                currentItem     = "$($u.name)$verSuffix - Installing (Dry-Run)"
                percent         = $pctInst
                currentPhase    = "Installing"
                downloadPercent = 100
                downloadedBytes = [long]10000000
                totalBytes      = [long]10000000
                itemStatuses    = $dryStatuses
                ts              = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
            })
            Start-Sleep -Milliseconds 150
            Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[DRY-RUN] [$($i + 1)/$totalUpg] Simulated $($u.id) complete (no changes applied to PC)"

            $succeededUpg.Add($pkgId)
            $dryStatuses[$pkgId] = "Simulated (Dry-Run)"
            $doneCount = $i + 1
            $Job.completed = $doneCount
            $donePct = [int](($doneCount / [Math]::Max($totalUpg, 1)) * 100)
            Step-WinUtilJob -Status "[Dry-Run] Simulated $($u.name) ($doneCount/$totalUpg)" -Percent $donePct
            $null = Publish-WinUtilRemoteEvent -EventName "job_progress" -Data ([ordered]@{
                jobId           = $Job.jobId
                completed       = $doneCount
                total           = $totalUpg
                currentItem     = "$($u.name) (Dry-Run)"
                percent         = $donePct
                currentPhase    = "Dry-Run"
                downloadPercent = 100
                itemStatuses    = $dryStatuses
                ts              = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
            })
        }
        return [pscustomobject]@{
            Status         = "completed"
            Succeeded      = @($succeededUpg)
            Failed         = @()
            RebootRequired = $false
            RebootReason   = $null
            ErrorMessage   = $null
        }
    }

    $keys = @($Job.keys)
    $total = $keys.Count
    $succeeded = [System.Collections.Generic.List[string]]::new()
    $failed = [System.Collections.Generic.List[string]]::new()

    Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[DRY-RUN] Starting $($Job.type) for $total item(s)..."

    for ($i = 0; $i -lt $total; $i++) {
        if ($Job.cancelRequested -or $sync.Remote.StopRequested) {
            return [pscustomobject]@{
                Status         = "cancelled"
                Succeeded      = @($succeeded)
                Failed         = @($failed)
                RebootRequired = $false
                RebootReason   = $null
                ErrorMessage   = $null
            }
        }

        $key = $keys[$i]
        $Job.currentItem = $key
        $Job.completed = $i
        $pct = [int](($i / [Math]::Max($total, 1)) * 100)

        Step-WinUtilJob -Status "[Dry-Run] $($Job.type): $key ($($i + 1)/$total)" -Percent $pct
        $null = Publish-WinUtilRemoteEvent -EventName "job_progress" -Data ([ordered]@{
            jobId       = $Job.jobId
            completed   = $i
            total       = $total
            currentItem = $key
            percent     = $pct
            ts          = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        })

        switch ($Job.type) {
            "install" {
                $app = $sync.configs.applicationsHashtable[$key]
                $label = if ($app) { $app.content } else { $key }
                $pkgId = if ($app -and $app.winget -and $app.winget -ne "na") { $app.winget } elseif ($app) { $app.choco } else { $key }
                Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[DRY-RUN] Found $label [$pkgId]"
                Start-Sleep -Milliseconds 300
                Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[DRY-RUN] Successfully installed $label (simulated)"
            }
            "uninstall" {
                $app = $sync.configs.applicationsHashtable[$key]
                $label = if ($app) { $app.content } else { $key }
                $pkgId = if ($app -and $app.winget -and $app.winget -ne "na") { $app.winget } elseif ($app) { $app.choco } else { $key }
                Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[DRY-RUN] Uninstalling $label [$pkgId]..."
                Start-Sleep -Milliseconds 250
                Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[DRY-RUN] Successfully uninstalled $label (simulated)"
            }
            { $_ -in @("apply_tweaks", "undo_tweaks") } {
                $tweak = $sync.configs.tweaks.$key
                $label = if ($tweak) { $tweak.Content } else { $key }
                $verb = if ($Job.type -eq "undo_tweaks") { "Undoing" } else { "Applying" }
                Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[DRY-RUN] $verb tweak '$label' ($key)..."
                Start-Sleep -Milliseconds 250
                Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[DRY-RUN] Completed $key without modifying registry or services"
            }
            "apply_features" {
                $feat = $sync.configs.feature.$key
                $label = if ($feat) { $feat.Content } else { $key }
                Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[DRY-RUN] Enabling Windows feature '$label' ($key)..."
                Start-Sleep -Milliseconds 300
                Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[DRY-RUN] Enabled $key (simulated; restart would be required)"
            }
            "upgrade_all" {
                $pref = if ($sync.preferences.packagemanager) { $sync.preferences.packagemanager } else { "Winget" }
                Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[DRY-RUN] Upgrading all installed packages via $pref..."
                Start-Sleep -Milliseconds 350
                Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[DRY-RUN] All packages checked and upgraded (simulated)"
            }
            "set_updates" {
                Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[DRY-RUN] Applying Windows Update preset '$key'..."
                Start-Sleep -Milliseconds 250
                Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[DRY-RUN] Applied $key without modifying Windows Update policies"
            }
        }

        $succeeded.Add($key)
        $doneCount = $i + 1
        $Job.completed = $doneCount
        $donePct = [int](($doneCount / [Math]::Max($total, 1)) * 100)
        Step-WinUtilJob -Status "[Dry-Run] $($Job.type): $doneCount/$total" -Percent $donePct
        $null = Publish-WinUtilRemoteEvent -EventName "job_progress" -Data ([ordered]@{
            jobId       = $Job.jobId
            completed   = $doneCount
            total       = $total
            currentItem = $key
            percent     = $donePct
            ts          = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        })
    }

    $rebootRequired = ($Job.type -eq "apply_features") -or ($Job.type -eq "set_updates" -and $keys[0] -in @("WPFUpdatesdefault", "WPFUpdatesdisable"))
    $rebootReason = if ($Job.type -eq "apply_features") {
        "Feature changes require a system restart"
    } elseif ($rebootRequired) {
        "Windows Update policy changes require a system restart"
    } else {
        $null
    }

    return [pscustomobject]@{
        Status         = "completed"
        Succeeded      = @($succeeded)
        Failed         = @($failed)
        RebootRequired = $rebootRequired
        RebootReason   = $rebootReason
        ErrorMessage   = $null
    }
}

function Invoke-WinUtilRemoteRealJob {
    <#
        .SYNOPSIS
            Executes a queued remote job using WinUtil's shared install/tweak/feature/update helpers.
    #>
    param(
        [Parameter(Mandatory)]
        $Job
    )

    $keys = @($Job.keys)
    $total = $keys.Count
    $succeeded = [System.Collections.Generic.List[string]]::new()
    $skipped = [System.Collections.Generic.List[string]]::new()
    $failed = [System.Collections.Generic.List[string]]::new()
    $itemDetails = [ordered]@{}
    $issueNotes = [System.Collections.Generic.List[string]]::new()
    $currentItemErrors = [System.Collections.Generic.List[string]]::new()
    $lastError = $null
    $cancelled = $false

    $captureStream = {
        param($Record, [string]$JobId)
        Write-WinUtilStreamRecord -Record $Record -Component "Remote" -Shown
        if ($Record -is [System.Management.Automation.ErrorRecord]) {
            $errLine = $Record.Exception.Message
            if (-not [string]::IsNullOrWhiteSpace($errLine)) { $currentItemErrors.Add($errLine) }
            Add-WinUtilRemoteLogLine -JobId $JobId -Stream "stderr" -Line $errLine
        } elseif ($Record -is [System.Management.Automation.WarningRecord]) {
            Add-WinUtilRemoteLogLine -JobId $JobId -Stream "stderr" -Line "WARNING: $($Record.Message)"
        } elseif ($Record -is [System.Management.Automation.InformationRecord]) {
            Add-WinUtilRemoteLogLine -JobId $JobId -Stream "stdout" -Line ([string]$Record.MessageData)
        } else {
            Add-WinUtilRemoteLogLine -JobId $JobId -Stream "stdout" -Line ([string]$Record)
        }
    }

    $managerPref = if ($sync.preferences.packagemanager) { $sync.preferences.packagemanager } else { "Winget" }

    if ($Job.type -eq "upgrade_all") {
        if ($managerPref -eq "Choco") {
            Step-WinUtilJob -Status "Preparing Chocolatey" -State "Indeterminate"
            Install-WinUtilChoco 2>&1 3>&1 6>&1 | ForEach-Object { & $captureStream $_ $Job.jobId }
        } else {
            Step-WinUtilJob -Status "Preparing WinGet" -State "Indeterminate"
            Install-WinUtilWinget 2>&1 3>&1 6>&1 | ForEach-Object { & $captureStream $_ $Job.jobId }
        }

        $upgradeTargets = @(Resolve-WinUtilRemoteUpgradeTargets -Job $Job -ManagerPreference $managerPref)
        $totalUpg = $upgradeTargets.Count
        if ($totalUpg -eq 0) {
            return [pscustomobject]@{
                Status         = "completed"
                Succeeded      = @()
                Skipped        = @()
                Failed         = @()
                ItemStatuses   = [ordered]@{}
                ItemDetails    = [ordered]@{}
                RebootRequired = $false
                RebootReason   = $null
                ErrorMessage   = $null
            }
        }

        $itemStatuses = [ordered]@{}
        foreach ($u in $upgradeTargets) { $itemStatuses[[string]$u.id] = "Pending" }
        $Job.itemStatuses = $itemStatuses
        $Job.itemDetails = $itemDetails

        for ($i = 0; $i -lt $totalUpg; $i++) {
            if ($Job.cancelRequested -or $sync.Remote.StopRequested) {
                $cancelled = $true
                break
            }
            $u = $upgradeTargets[$i]
            $pkgId = [string]$u.id
            $verSuffix = if ($u.currentVersion -and $u.availableVersion) { " ($($u.currentVersion) -> $($u.availableVersion))" } else { "" }
            $itemLabel = "$($u.name)$verSuffix"
            $Job.currentItem = $itemLabel
            $Job.completed = $i
            $pct = [int](($i / [Math]::Max($totalUpg, 1)) * 100)
            $itemStatuses[$pkgId] = "Preparing"

            Step-WinUtilJob -Status "Updating $($u.name)$verSuffix ($($i + 1)/$totalUpg)" -Percent $pct
            $null = Publish-WinUtilRemoteEvent -EventName "job_progress" -Data ([ordered]@{
                jobId           = $Job.jobId
                completed       = $i
                total           = $totalUpg
                currentItem     = $itemLabel
                percent         = $pct
                currentPhase    = "Preparing"
                downloadPercent = 0
                itemStatuses    = $itemStatuses
                itemDetails     = $itemDetails
                ts              = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
            })
            Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stdout" -Line "[Updates] [$($i + 1)/$totalUpg] Upgrading $($u.name) [$pkgId]$verSuffix..."

            $itemOutcome = "Succeeded"
            $itemDetail = $null
            $liveCtx = @{
                Job          = $Job
                Index        = $i
                Total        = $totalUpg
                PkgId        = $pkgId
                PkgName      = [string]$u.name
                ItemStatuses = $itemStatuses
                ItemDetails  = $itemDetails
            }
            try {
                if ($managerPref -ne "Choco" -and (Get-Command Invoke-WinUtilWingetUpgradeLive -ErrorAction SilentlyContinue)) {
                    $liveRes = Invoke-WinUtilWingetUpgradeLive `
                        -PackageId $pkgId `
                        -PackageName ([string]$u.name) `
                        -Source ([string]$u.source) `
                        -ShouldCancel { $liveCtx.Job.cancelRequested -or $sync.Remote.StopRequested } `
                        -OnLog {
                            param($streamName, $lineText)
                            Add-WinUtilRemoteLogLine -JobId $liveCtx.Job.jobId -Stream $streamName -Line "[Updates] [$($liveCtx.PkgId)] $lineText"
                        } `
                        -OnProgress {
                            param($prog)
                            $pctBadge = if ($prog.Phase -eq "Downloading" -and $prog.DownloadPercent -gt 0) {
                                "Downloading $($prog.DownloadPercent)%"
                            } elseif ($prog.Phase -eq "Downloading") {
                                "Downloading"
                            } else {
                                [string]$prog.Phase
                            }
                            $liveCtx.ItemStatuses[$liveCtx.PkgId] = $pctBadge
                            $liveCtx.Job.currentItem = [string]$prog.StatusText
                            $overallPct = [int]((($liveCtx.Index + ([double]$prog.DownloadPercent / 100.0 * 0.85)) / [Math]::Max($liveCtx.Total, 1)) * 100)
                            Step-WinUtilJob -Status $prog.StatusText -Percent $overallPct
                            $null = Publish-WinUtilRemoteEvent -EventName "job_progress" -Data ([ordered]@{
                                jobId           = $liveCtx.Job.jobId
                                completed       = $liveCtx.Index
                                total           = $liveCtx.Total
                                currentItem     = $prog.StatusText
                                percent         = $overallPct
                                currentPhase    = [string]$prog.Phase
                                downloadPercent = [int]$prog.DownloadPercent
                                downloadedBytes = [long]$prog.DownloadedBytes
                                totalBytes      = [long]$prog.TotalBytes
                                itemStatuses    = $liveCtx.ItemStatuses
                                itemDetails     = $liveCtx.ItemDetails
                                ts              = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
                            })
                        }
                    $pkgResults = @($liveRes)
                } elseif ($managerPref -eq "Choco") {
                    $itemStatuses[$pkgId] = "Installing"
                    $pkgResults = Install-WinUtilProgramChoco -Action Upgrade -Programs @($pkgId) 2>&1 3>&1 6>&1 | ForEach-Object {
                        if ($_ -is [pscustomobject] -and $_.PSObject.Properties["Outcome"]) { $_ } else { & $captureStream $_ $Job.jobId }
                    }
                } else {
                    $itemStatuses[$pkgId] = "Installing"
                    $pkgResults = Install-WinUtilProgramWinget -Action Upgrade -Programs @($pkgId) 2>&1 3>&1 6>&1 | ForEach-Object {
                        if ($_ -is [pscustomobject] -and $_.PSObject.Properties["Outcome"]) { $_ } else { & $captureStream $_ $Job.jobId }
                    }
                }
                $firstRes = @($pkgResults | Where-Object { $null -ne $_ } | Select-Object -First 1)
                if ($firstRes.Count -gt 0) {
                    $itemOutcome = [string]$firstRes[0].Outcome
                    $detailText = [string]$firstRes[0].Detail
                    if (-not [string]::IsNullOrWhiteSpace($detailText) -and $detailText -ne "exit code 0") {
                        $itemDetail = $detailText.Trim()
                    }
                    Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream $(if ($itemOutcome -eq "Failed") { "stderr" } else { "stdout" }) -Line "[Updates] [$($i + 1)/$totalUpg] $($u.name) [$pkgId]: $itemOutcome ($detailText)"
                    if ($itemOutcome -eq "Failed") {
                        $lastError = if ($itemDetail) { "$($u.name): $itemDetail" } else { "$($u.name): upgrade failed" }
                    }
                }
            } catch {
                $itemOutcome = "Failed"
                $itemDetail = $_.Exception.Message
                $lastError = "$($u.name): $itemDetail"
                Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stderr" -Line "[Updates] [$($i + 1)/$totalUpg] $pkgId failed: $itemDetail"
            }

            $finalItemLabel = switch ($itemOutcome) {
                "Succeeded" { "Installed" }
                "Skipped"   { "Skipped" }
                "Failed"    { "Failed" }
                default     { $itemOutcome }
            }
            $itemStatuses[$pkgId] = $finalItemLabel
            if ($itemDetail -and ($itemOutcome -in @("Skipped", "Failed") -or $itemDetail -match 'restart')) {
                $itemDetails[$pkgId] = $itemDetail
            }
            if ($itemOutcome -eq "Failed") {
                $failed.Add($pkgId)
                $noteDetail = if ($itemDetail) { $itemDetail } else { "upgrade failed" }
                $issueNotes.Add("$($u.name): Failed - $noteDetail")
            } elseif ($itemOutcome -eq "Skipped") {
                $skipped.Add($pkgId)
                $noteDetail = if ($itemDetail) { $itemDetail } else { "skipped" }
                $issueNotes.Add("$($u.name): Skipped - $noteDetail")
            } else {
                $succeeded.Add($pkgId)
            }

            $doneCount = $i + 1
            $Job.completed = $doneCount
            $donePct = [int](($doneCount / [Math]::Max($totalUpg, 1)) * 100)
            $null = Publish-WinUtilRemoteEvent -EventName "job_progress" -Data ([ordered]@{
                jobId           = $Job.jobId
                completed       = $doneCount
                total           = $totalUpg
                currentItem     = "$($u.name) ($finalItemLabel)"
                percent         = $donePct
                currentPhase    = $finalItemLabel
                downloadPercent = 100
                itemStatuses    = $itemStatuses
                itemDetails     = $itemDetails
                ts              = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
            })
        }

        $summaryNotes = if ($issueNotes.Count -gt 0) { $issueNotes -join "`n" } else { $lastError }
        $Job.skipped = @($skipped)
        $Job.errorMessage = $summaryNotes

        if ($cancelled) {
            return [pscustomobject]@{
                Status         = "cancelled"
                Succeeded      = @($succeeded)
                Skipped        = @($skipped)
                Failed         = @($failed)
                ItemStatuses   = $itemStatuses
                ItemDetails    = $itemDetails
                RebootRequired = $false
                RebootReason   = $null
                ErrorMessage   = $summaryNotes
            }
        }
        $finalStatus = if ($failed.Count -gt 0 -and $succeeded.Count -eq 0 -and $skipped.Count -eq 0) { "failed" } else { "completed" }
        return [pscustomobject]@{
            Status         = $finalStatus
            Succeeded      = @($succeeded)
            Skipped        = @($skipped)
            Failed         = @($failed)
            ItemStatuses   = $itemStatuses
            ItemDetails    = $itemDetails
            RebootRequired = $false
            RebootReason   = $null
            ErrorMessage   = $summaryNotes
        }
    }

    $generalStatuses = [ordered]@{}
    foreach ($k in $keys) { $generalStatuses[$k] = "Pending" }
    $Job.itemStatuses = $generalStatuses
    $Job.itemDetails = $itemDetails

    for ($i = 0; $i -lt $total; $i++) {
        if ($Job.cancelRequested -or $sync.Remote.StopRequested) {
            $cancelled = $true
            break
        }

        $key = $keys[$i]
        $Job.currentItem = $key
        $Job.completed = $i
        $pct = [int](($i / [Math]::Max($total, 1)) * 100)
        $generalStatuses[$key] = "Running"
        $currentItemErrors.Clear()

        Step-WinUtilJob -Status "Remote $($Job.type): $key ($($i + 1)/$total)" -Percent $pct
        $null = Publish-WinUtilRemoteEvent -EventName "job_progress" -Data ([ordered]@{
            jobId        = $Job.jobId
            completed    = $i
            total        = $total
            currentItem  = $key
            percent      = $pct
            itemStatuses = $generalStatuses
            itemDetails  = $itemDetails
            ts           = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        })

        $itemOutcome = "Succeeded"
        $itemDetail = $null
        $pkgOutcomes = [System.Collections.Generic.List[object]]::new()
        try {
            switch ($Job.type) {
                { $_ -in @("install", "uninstall") } {
                    $pkgAction = if ($Job.type -eq "install") { "Install" } else { "Uninstall" }
                    $appObj = $sync.configs.applicationsHashtable[$key]
                    if ($Job.type -eq "install" -and (Get-Command Invoke-WinUtilWingetActionLive -ErrorAction SilentlyContinue) -and (Get-Command Get-WinUtilSelectedPackages -ErrorAction SilentlyContinue)) {
                        $split = Get-WinUtilSelectedPackages -PackageList @($appObj) -Preference $managerPref -Action "Install"
                        $wgIds = @($split['Winget'] | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -ne "0" -and $_ -ne "na" })
                        $chIds = @($split['Choco'] | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -ne "na" })

                        if ($wgIds.Count -gt 0) {
                            Install-WinUtilWinget 2>&1 3>&1 6>&1 | ForEach-Object { & $captureStream $_ $Job.jobId }
                        }
                        foreach ($wgId in $wgIds) {
                            $liveInstCtx = @{
                                Job          = $Job
                                Index        = $i
                                Total        = $total
                                Key          = $key
                                PkgId        = [string]$wgId
                                Name         = [string]$appObj.content
                                ItemStatuses = $generalStatuses
                                ItemDetails  = $itemDetails
                            }
                            $res = Invoke-WinUtilWingetActionLive `
                                -Action Install `
                                -PackageId ([string]$wgId) `
                                -PackageName ([string]$appObj.content) `
                                -ShouldCancel { $liveInstCtx.Job.cancelRequested -or $sync.Remote.StopRequested } `
                                -OnLog {
                                    param($streamName, $lineText)
                                    Add-WinUtilRemoteLogLine -JobId $liveInstCtx.Job.jobId -Stream $streamName -Line "[Install] [$($liveInstCtx.PkgId)] $lineText"
                                } `
                                -OnProgress {
                                    param($prog)
                                    $overallPct = [int]((($liveInstCtx.Index + ([double]$prog.DownloadPercent / 100.0 * 0.85)) / [Math]::Max($liveInstCtx.Total, 1)) * 100)
                                    $liveInstCtx.Job.currentItem = [string]$prog.StatusText
                                    $liveInstCtx.ItemStatuses[$liveInstCtx.Key] = if ($prog.Phase -eq "Downloading" -and $prog.DownloadPercent -gt 0) { "Downloading $($prog.DownloadPercent)%" } else { [string]$prog.Phase }
                                    Step-WinUtilJob -Status $prog.StatusText -Percent $overallPct
                                    $null = Publish-WinUtilRemoteEvent -EventName "job_progress" -Data ([ordered]@{
                                        jobId           = $liveInstCtx.Job.jobId
                                        completed       = $liveInstCtx.Index
                                        total           = $liveInstCtx.Total
                                        currentItem     = [string]$prog.StatusText
                                        percent         = $overallPct
                                        currentPhase    = [string]$prog.Phase
                                        downloadPercent = [int]$prog.DownloadPercent
                                        downloadedBytes = [long]$prog.DownloadedBytes
                                        totalBytes      = [long]$prog.TotalBytes
                                        itemStatuses    = $liveInstCtx.ItemStatuses
                                        itemDetails     = $liveInstCtx.ItemDetails
                                        ts              = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
                                    })
                                }
                            Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream $(if ($res.Outcome -eq "Failed") { "stderr" } else { "stdout" }) -Line "[Install] $($appObj.content) [$wgId]: $($res.Outcome) ($($res.Detail))"
                            if ($null -ne $res) { $pkgOutcomes.Add($res) }
                        }
                        if ($chIds.Count -gt 0) {
                            $chResults = Invoke-WinUtilPackageAction -Action "Install" -Packages @($appObj) -ManagerPreference "Choco" 2>&1 3>&1 6>&1 | ForEach-Object {
                                if ($_ -is [pscustomobject] -and $_.PSObject.Properties["Outcome"]) { $_ } else { & $captureStream $_ $Job.jobId }
                            }
                            foreach ($cr in @($chResults)) { if ($null -ne $cr) { $pkgOutcomes.Add($cr) } }
                        }
                    } else {
                        $results = Invoke-WinUtilPackageAction -Action $pkgAction -Packages @($appObj) -ManagerPreference $managerPref 2>&1 3>&1 6>&1 | ForEach-Object {
                            if ($_ -is [pscustomobject] -and $_.PSObject.Properties["Outcome"]) {
                                $_
                            } else {
                                & $captureStream $_ $Job.jobId
                            }
                        }
                        foreach ($rr in @($results)) { if ($null -ne $rr) { $pkgOutcomes.Add($rr) } }
                    }

                    if ($pkgOutcomes.Count -gt 0) {
                        $failedPkg = @($pkgOutcomes | Where-Object { $_.Outcome -eq "Failed" })
                        $skippedPkg = @($pkgOutcomes | Where-Object { $_.Outcome -eq "Skipped" })
                        $okPkg = @($pkgOutcomes | Where-Object { $_.Outcome -eq "Succeeded" })
                        if ($failedPkg.Count -gt 0) {
                            $itemOutcome = "Failed"
                            $itemDetail = ($failedPkg | ForEach-Object { if ($_.Package) { "$($_.Package): $($_.Detail)" } else { $_.Detail } }) -join "; "
                            $lastError = $itemDetail
                        } elseif ($skippedPkg.Count -gt 0 -and $okPkg.Count -eq 0) {
                            $itemOutcome = "Skipped"
                            $itemDetail = ($skippedPkg | ForEach-Object { if ($_.Package) { "$($_.Package): $($_.Detail)" } else { $_.Detail } }) -join "; "
                        } else {
                            $restartPkg = @($okPkg | Where-Object { $_.Detail -match 'restart' })
                            if ($restartPkg.Count -gt 0) {
                                $itemDetail = ($restartPkg | ForEach-Object { $_.Detail }) -join "; "
                            }
                        }
                    }
                }
                { $_ -in @("apply_tweaks", "undo_tweaks") } {
                    $isUndo = ($Job.type -eq "undo_tweaks")
                    $errorsBefore = [int](Get-Variable -Name WinUtilJobErrorCount -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
                    Invoke-WinUtilTweakBatch -Tweaks @($key) -Undo:$isUndo 2>&1 3>&1 6>&1 | ForEach-Object {
                        & $captureStream $_ $Job.jobId
                    }
                    $errorsAfter = [int](Get-Variable -Name WinUtilJobErrorCount -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
                    if ($errorsAfter -gt $errorsBefore) {
                        $itemOutcome = "Failed"
                        $itemDetail = if ($currentItemErrors.Count -gt 0) { $currentItemErrors -join "; " } else { "Tweak '$key' reported error(s)." }
                        $lastError = $itemDetail
                    }
                }
                "apply_features" {
                    $errorsBefore = [int](Get-Variable -Name WinUtilJobErrorCount -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
                    Invoke-WinUtilFeatureBatch -Features @($key) 2>&1 3>&1 6>&1 | ForEach-Object {
                        & $captureStream $_ $Job.jobId
                    }
                    $errorsAfter = [int](Get-Variable -Name WinUtilJobErrorCount -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
                    if ($errorsAfter -gt $errorsBefore) {
                        $itemOutcome = "Failed"
                        $itemDetail = if ($currentItemErrors.Count -gt 0) { $currentItemErrors -join "; " } else { "Feature '$key' reported error(s)." }
                        $lastError = $itemDetail
                    }
                }
                "upgrade_all" {
                    $errorsBefore = [int](Get-Variable -Name WinUtilJobErrorCount -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
                    Invoke-WPFInstallUpgrade -ManagerPreference $managerPref 2>&1 3>&1 6>&1 | ForEach-Object {
                        & $captureStream $_ $Job.jobId
                    }
                    $errorsAfter = [int](Get-Variable -Name WinUtilJobErrorCount -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
                    if ($errorsAfter -gt $errorsBefore) {
                        $itemOutcome = "Failed"
                        $itemDetail = if ($currentItemErrors.Count -gt 0) { $currentItemErrors -join "; " } else { "Upgrade all applications reported error(s)." }
                        $lastError = $itemDetail
                    }
                }
                "set_updates" {
                    $errorsBefore = [int](Get-Variable -Name WinUtilJobErrorCount -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
                    switch ($key) {
                        "WPFUpdatesdefault"  { Invoke-WPFUpdatesdefault 2>&1 3>&1 6>&1 | ForEach-Object { & $captureStream $_ $Job.jobId } }
                        "WPFUpdatessecurity" { Invoke-WPFUpdatessecurity 2>&1 3>&1 6>&1 | ForEach-Object { & $captureStream $_ $Job.jobId } }
                        "WPFUpdatesdisable"  { Invoke-WPFUpdatesdisable -Confirmed 2>&1 3>&1 6>&1 | ForEach-Object { & $captureStream $_ $Job.jobId } }
                    }
                    $errorsAfter = [int](Get-Variable -Name WinUtilJobErrorCount -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
                    if ($errorsAfter -gt $errorsBefore) {
                        $itemOutcome = "Failed"
                        $itemDetail = if ($currentItemErrors.Count -gt 0) { $currentItemErrors -join "; " } else { "Update preset '$key' reported error(s)." }
                        $lastError = $itemDetail
                    }
                }
            }
        } catch {
            $itemOutcome = "Failed"
            $itemDetail = $_.Exception.Message
            $lastError = $itemDetail
            Add-WinUtilRemoteLogLine -JobId $Job.jobId -Stream "stderr" -Line $lastError
        }

        if ($itemOutcome -eq "Succeeded") {
            $succeeded.Add($key)
            Update-WinUtilRemoteCheckboxState -ActionType $Job.type -Keys @($key)
            $itemEndStatus = if ($Job.type -in @("install", "uninstall")) { "Installed" } else { "Done" }
        } elseif ($itemOutcome -eq "Skipped") {
            $skipped.Add($key)
            $itemEndStatus = "Skipped"
        } else {
            $failed.Add($key)
            $itemEndStatus = "Failed"
        }

        $generalStatuses[$key] = $itemEndStatus
        if (-not [string]::IsNullOrWhiteSpace($itemDetail) -and ($itemOutcome -in @("Skipped", "Failed") -or $itemDetail -match 'restart')) {
            $itemDetails[$key] = $itemDetail
        }
        if ($itemOutcome -in @("Skipped", "Failed")) {
            $noteReason = if (-not [string]::IsNullOrWhiteSpace($itemDetail)) { $itemDetail } else { $itemEndStatus.ToLowerInvariant() }
            $issueNotes.Add("${key}: $itemEndStatus - $noteReason")
        }

        $doneCount = $i + 1
        $Job.completed = $doneCount
        $donePct = [int](($doneCount / [Math]::Max($total, 1)) * 100)
        $null = Publish-WinUtilRemoteEvent -EventName "job_progress" -Data ([ordered]@{
            jobId           = $Job.jobId
            completed       = $doneCount
            total           = $total
            currentItem     = $key
            percent         = $donePct
            currentPhase    = $itemEndStatus
            downloadPercent = 100
            itemStatuses    = $generalStatuses
            itemDetails     = $itemDetails
            ts              = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
        })
    }

    $summaryNotes = if ($issueNotes.Count -gt 0) { $issueNotes -join "`n" } else { $lastError }
    $Job.skipped = @($skipped)
    $Job.errorMessage = $summaryNotes

    if ($cancelled) {
        return [pscustomobject]@{
            Status         = "cancelled"
            Succeeded      = @($succeeded)
            Skipped        = @($skipped)
            Failed         = @($failed)
            ItemStatuses   = $generalStatuses
            ItemDetails    = $itemDetails
            RebootRequired = $false
            RebootReason   = $null
            ErrorMessage   = $summaryNotes
        }
    }

    $rebootRequired = ($Job.type -eq "apply_features") -or ($Job.type -eq "set_updates" -and $keys[0] -in @("WPFUpdatesdefault", "WPFUpdatesdisable"))
    $rebootReason = if ($Job.type -eq "apply_features") {
        "Feature changes require a system restart"
    } elseif ($rebootRequired) {
        "Windows Update policy changes require a system restart"
    } else {
        $null
    }

    $finalStatus = if ($failed.Count -gt 0 -and $succeeded.Count -eq 0 -and $skipped.Count -eq 0) { "failed" } else { "completed" }
    return [pscustomobject]@{
        Status         = $finalStatus
        Succeeded      = @($succeeded)
        Skipped        = @($skipped)
        Failed         = @($failed)
        ItemStatuses   = $generalStatuses
        ItemDetails    = $itemDetails
        RebootRequired = $rebootRequired
        RebootReason   = $rebootReason
        ErrorMessage   = $summaryNotes
    }
}

function Start-WinUtilRemoteWorkerLoop {
    <#
        .SYNOPSIS
            Background worker loop that executes queued remote jobs one at a time while sharing WinUtil's ActiveJob lock.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    param()

    $remote = $sync.Remote
    Set-Variable -Name WinUtilIsJobWorker -Scope Global -Value $true
    Set-Variable -Name WinUtilJobErrorCount -Scope Global -Value 0
    Set-Variable -Name WinUtilJobWarningCount -Scope Global -Value 0

    while (-not $remote.StopRequested) {
        $nextJobId = $null
        [System.Threading.Monitor]::Enter($remote.Lock)
        try {
            if ($remote.JobQueue.Count -gt 0) {
                $nextJobId = $remote.JobQueue[0]
                $remote.JobQueue.RemoveAt(0)
            }
        } finally {
            [System.Threading.Monitor]::Exit($remote.Lock)
        }

        if ($null -eq $nextJobId) {
            $null = $remote.QueueSignal.WaitOne(500)
            continue
        }

        $job = $null
        [System.Threading.Monitor]::Enter($remote.Lock)
        try {
            $job = $remote.Jobs | Where-Object { $_.jobId -eq $nextJobId } | Select-Object -First 1
            if ($null -eq $job -or $job.status -ne "queued") {
                $job = $null
            }
        } finally {
            [System.Threading.Monitor]::Exit($remote.Lock)
        }

        if ($null -eq $job) { continue }

        # Wait for any active desktop job slot unless in DryRun
        $jobToken = [guid]::NewGuid().ToString()
        $claimedSlot = $false
        while (-not $remote.StopRequested -and -not $claimedSlot) {
            if ($job.cancelRequested) { break }
            [System.Threading.Monitor]::Enter($sync.SyncRoot)
            try {
                if (-not $sync.ActiveJob -and -not $sync.JobHandoff -and -not $sync.ShuttingDown) {
                    $sync.ActiveJob = "Remote: $($job.type)"
                    $sync.ActiveJobToken = $jobToken
                    $claimedSlot = $true
                }
            } finally {
                [System.Threading.Monitor]::Exit($sync.SyncRoot)
            }
            if (-not $claimedSlot) { Start-Sleep -Milliseconds 200 }
        }

        if ($job.cancelRequested -or $remote.StopRequested) {
            if ($claimedSlot) { $null = Clear-WinUtilActiveJob -Token $jobToken }
            [System.Threading.Monitor]::Enter($remote.Lock)
            try {
                $job.status = "cancelled"
                $job.finishedAt = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
            } finally {
                [System.Threading.Monitor]::Exit($remote.Lock)
            }
            $null = Publish-WinUtilRemoteEvent -EventName "job_completed" -Data ([ordered]@{
                jobId      = $job.jobId
                status     = "cancelled"
                succeeded  = @()
                failed     = @()
                durationMs = 0
                ts         = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
            })
            continue
        }

        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $jobLabel = switch ($job.type) {
            "install"        { "Install apps (Mobile)" }
            "uninstall"      { "Uninstall apps (Mobile)" }
            "upgrade_all"    { "Upgrade all Applications (Mobile)" }
            "apply_tweaks"   { "Apply tweaks (Mobile)" }
            "undo_tweaks"    { "Undo tweaks (Mobile)" }
            "apply_features" { "Install features (Mobile)" }
            "set_updates"    { "Windows Update preset (Mobile)" }
            default          { "Remote: $($job.type)" }
        }
        $jobWorkingArea = switch ($job.type) {
            { $_ -in @("install", "uninstall", "upgrade_all") } { "Install" }
            { $_ -in @("apply_tweaks", "undo_tweaks") }         { "Tweaks" }
            default { $null }
        }
        $disablesAppList = $job.type -in @("install", "uninstall", "upgrade_all")

        try {
            [System.Threading.Monitor]::Enter($remote.Lock)
            try {
                $job.status = "running"
                $job.startedAt = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
                $remote.ActiveJobId = $job.jobId
                $remote.ActiveJobSource = "remote"
            } finally {
                [System.Threading.Monitor]::Exit($remote.Lock)
            }

            if (Get-Command Write-WinUtilJobBanner -ErrorAction SilentlyContinue) {
                try { Write-WinUtilJobBanner -Message $jobLabel } catch { Write-Verbose $_ }
            }
            if ($jobWorkingArea -and (Get-Command Set-WinUtilWorkingView -ErrorAction SilentlyContinue)) {
                try { Set-WinUtilWorkingView -Area $jobWorkingArea -Working $true -Label "$jobLabel..." } catch { Write-Verbose $_ }
            }
            if ($disablesAppList -and (Test-WinUtilUIAlive) -and (Get-Command Invoke-WPFUIThread -ErrorAction SilentlyContinue)) {
                try {
                    Invoke-WPFUIThread -ScriptBlock {
                        if ($null -ne $sync.ItemsControl) { $sync.ItemsControl.IsEnabled = $false }
                    }
                } catch {
                    Write-Verbose $_
                }
            }

            Step-WinUtilJob -Status "$jobLabel..." -Percent 0 -State "Normal" -Overlay "logo"
            $null = Publish-WinUtilRemoteEvent -EventName "job_started" -Data ([ordered]@{
                jobId = $job.jobId
                total = $job.total
                ts    = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
            })

            $outcome = if ($remote.DryRun) {
                Invoke-WinUtilRemoteDryRunJob -Job $job
            } else {
                Invoke-WinUtilRemoteRealJob -Job $job
            }

            Send-WinUtilRemoteLogBatch -JobId $job.jobId -Force
            $clock.Stop()

            [System.Threading.Monitor]::Enter($remote.Lock)
            try {
                $job.status = $outcome.Status
                $job.finishedAt = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
                $job.rebootRequired = [bool]$outcome.RebootRequired
                if ($outcome.PSObject.Properties["ErrorMessage"] -and -not [string]::IsNullOrWhiteSpace($outcome.ErrorMessage)) {
                    $job.errorMessage = $outcome.ErrorMessage
                }
                if ($outcome.PSObject.Properties["ItemStatuses"] -and $null -ne $outcome.ItemStatuses) {
                    $job.itemStatuses = $outcome.ItemStatuses
                }
                if ($outcome.PSObject.Properties["ItemDetails"] -and $null -ne $outcome.ItemDetails) {
                    $job.itemDetails = $outcome.ItemDetails
                }
                if ($outcome.PSObject.Properties["Skipped"] -and $null -ne $outcome.Skipped) {
                    $job.skipped = @($outcome.Skipped)
                }
                $remote.ActiveJobId = $null
                $remote.ActiveJobSource = $null
            } finally {
                [System.Threading.Monitor]::Exit($remote.Lock)
            }

            if ($outcome.RebootRequired) {
                $null = Publish-WinUtilRemoteEvent -EventName "reboot_required" -Data ([ordered]@{
                    jobId    = $job.jobId
                    reason   = $outcome.RebootReason
                    canDefer = $true
                    ts       = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
                })
            }

            if ($outcome.Status -eq "failed") {
                if (Get-Command Write-WinUtilJobBanner -ErrorAction SilentlyContinue) {
                    $singleLineErr = ([string]$outcome.ErrorMessage) -replace '\r?\n', '; '
                    try { Write-WinUtilJobBanner -Message "$jobLabel failed: $singleLineErr" -Level "ERROR" } catch { Write-Verbose $_ }
                }
                Step-WinUtilJob -Status "$jobLabel failed" -Percent 100 -State "Error" -Overlay "warning"
                $null = Publish-WinUtilRemoteEvent -EventName "job_failed" -Data ([ordered]@{
                    jobId        = $job.jobId
                    status       = "failed"
                    error        = $outcome.ErrorMessage
                    itemStatuses = if ($outcome.PSObject.Properties["ItemStatuses"] -and $null -ne $outcome.ItemStatuses) { $outcome.ItemStatuses } else { [ordered]@{} }
                    itemDetails  = if ($outcome.PSObject.Properties["ItemDetails"] -and $null -ne $outcome.ItemDetails) { $outcome.ItemDetails } else { [ordered]@{} }
                    ts           = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
                })
            } else {
                if (Get-Command Write-WinUtilJobBanner -ErrorAction SilentlyContinue) {
                    try { Write-WinUtilJobBanner -Message "$jobLabel finished" } catch { Write-Verbose $_ }
                }
                Step-WinUtilJob -Status "$jobLabel finished" -Percent 100 -State "None" -Overlay "checkmark"
                $null = Publish-WinUtilRemoteEvent -EventName "job_completed" -Data ([ordered]@{
                    jobId        = $job.jobId
                    status       = $outcome.Status
                    succeeded    = @($outcome.Succeeded)
                    skipped      = if ($outcome.PSObject.Properties["Skipped"] -and $null -ne $outcome.Skipped) { @($outcome.Skipped) } else { @() }
                    failed       = @($outcome.Failed)
                    itemStatuses = if ($outcome.PSObject.Properties["ItemStatuses"] -and $null -ne $outcome.ItemStatuses) { $outcome.ItemStatuses } else { [ordered]@{} }
                    itemDetails  = if ($outcome.PSObject.Properties["ItemDetails"] -and $null -ne $outcome.ItemDetails) { $outcome.ItemDetails } else { [ordered]@{} }
                    error        = $outcome.ErrorMessage
                    durationMs   = [int]$clock.ElapsedMilliseconds
                    ts           = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
                })
            }
        } catch {
            $clock.Stop()
            Send-WinUtilRemoteLogBatch -JobId $job.jobId -Force
            [System.Threading.Monitor]::Enter($remote.Lock)
            try {
                $job.status = "failed"
                $job.errorMessage = $_.Exception.Message
                $job.finishedAt = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
                $remote.ActiveJobId = $null
                $remote.ActiveJobSource = $null
            } finally {
                [System.Threading.Monitor]::Exit($remote.Lock)
            }
            if (Get-Command Write-WinUtilJobBanner -ErrorAction SilentlyContinue) {
                try { Write-WinUtilJobBanner -Message "$jobLabel failed: $($_.Exception.Message)" -Level "ERROR" } catch { Write-Verbose $_ }
            }
            Step-WinUtilJob -Status "$jobLabel failed" -Percent 100 -State "Error" -Overlay "warning"
            $null = Publish-WinUtilRemoteEvent -EventName "job_failed" -Data ([ordered]@{
                jobId  = $job.jobId
                status = "failed"
                error  = $_.Exception.Message
                ts     = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
            })
        } finally {
            if ($disablesAppList -and (Test-WinUtilUIAlive) -and (Get-Command Invoke-WPFUIThread -ErrorAction SilentlyContinue)) {
                try {
                    Invoke-WPFUIThread -ScriptBlock {
                        if ($null -ne $sync.ItemsControl) { $sync.ItemsControl.IsEnabled = $true }
                    }
                } catch {
                    Write-Verbose $_
                }
            }
            if ($jobWorkingArea -and (Get-Command Set-WinUtilWorkingView -ErrorAction SilentlyContinue)) {
                try { Set-WinUtilWorkingView -Area $jobWorkingArea -Working $false } catch { Write-Verbose $_ }
            }
            $null = Clear-WinUtilActiveJob -Token $jobToken
        }
    }
}
