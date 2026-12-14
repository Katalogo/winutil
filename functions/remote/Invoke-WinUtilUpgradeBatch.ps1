function Invoke-WinUtilUpgradeBatch {
    <#
        .SYNOPSIS
            Discovers available updates and upgrades all or targeted packages with live ConPTY progress and remote mirroring.
    #>
    param(
        [string]$ManagerPreference = $sync.preferences.packagemanager,
        [string[]]$PackageIds = @()
    )

    if ($ManagerPreference -eq "Choco") {
        Step-WinUtilJob -Status "Preparing Chocolatey" -State "Indeterminate"
        Install-WinUtilChoco
    } else {
        Step-WinUtilJob -Status "Preparing WinGet" -State "Indeterminate"
        Install-WinUtilWinget
    }

    $supportsDiscovery = $null -ne (Get-Command Get-WinUtilAvailableAppUpdates -ErrorAction SilentlyContinue)
    Step-WinUtilJob -Status "Searching for available $ManagerPreference updates..." -State "Indeterminate"
    $discovered = if ($supportsDiscovery) {
        @(Get-WinUtilAvailableAppUpdates -ManagerPreference $ManagerPreference)
    } else {
        @()
    }

    $targets = [System.Collections.Generic.List[object]]::new()
    if ($PackageIds.Count -gt 0) {
        $byId = @{}
        foreach ($d in $discovered) { $byId[$d.id] = $d }
        foreach ($pkgId in $PackageIds) {
            if ([string]::IsNullOrWhiteSpace($pkgId) -or $pkgId -eq "WPFInstallUpgrade") { continue }
            if ($byId.ContainsKey($pkgId)) {
                $targets.Add($byId[$pkgId])
            } else {
                $targets.Add([pscustomobject]@{
                    id               = $pkgId
                    name             = $pkgId
                    currentVersion   = ""
                    availableVersion = "latest"
                    source           = if ($ManagerPreference -eq "Choco") { "chocolatey" } else { "winget" }
                    manager          = if ($ManagerPreference -eq "Choco") { "choco" } else { "winget" }
                })
            }
        }
        if ($targets.Count -eq 0 -and $discovered.Count -gt 0) {
            foreach ($d in $discovered) { $targets.Add($d) }
        }
    } else {
        foreach ($d in $discovered) { $targets.Add($d) }
    }

    if ($targets.Count -eq 0) {
        Write-WinUtilLog -Component "Install" -Message "No $ManagerPreference application updates available."
        Step-WinUtilJob -Status "All $ManagerPreference applications are up to date" -Percent 100 -State "None" -Overlay "checkmark"
        return
    }

    $total = $targets.Count
    $targetIds = @($targets | ForEach-Object { [string]$_.id })
    Write-WinUtilLog -Component "Install" -Message "Found $total available $ManagerPreference update(s): $($targetIds -join ', ')"
    foreach ($u in $targets) {
        $verInfo = if ($u.currentVersion -and $u.availableVersion) { "$($u.currentVersion) -> $($u.availableVersion)" } else { "upgrade available" }
        Write-WinUtilLog -Component "Install" -Message "  Available: $($u.name) [$($u.id)] ($verInfo)"
    }

    if ($null -ne $sync -and $null -ne $sync.Remote -and $sync.Remote.Running -and $sync.Remote.ActiveJobId -and $sync.Remote.ActiveJobSource -eq "desktop") {
        if (Get-Command Update-WinUtilRemoteDesktopJobTargets -ErrorAction SilentlyContinue) {
            try { Update-WinUtilRemoteDesktopJobTargets -JobId $sync.Remote.ActiveJobId -Keys $targetIds } catch { Write-Verbose $_ }
        }
    }

    $results = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $total; $i++) {
        $u = $targets[$i]
        $num = $i + 1
        $verInfo = if ($u.currentVersion -and $u.availableVersion) { " ($($u.currentVersion) -> $($u.availableVersion))" } else { "" }
        $pctStart = [int](($i / $total) * 100)
        Step-WinUtilJob -Status "Upgrading $($u.name)$verInfo ($num/$total)" -Percent $pctStart -State "Normal"

        $pkgResults = Measure-WinUtilStep -Scope "Install" -Name "$ManagerPreference upgrade $($u.id)" -ScriptBlock {
            if ($ManagerPreference -eq "Choco") {
                Install-WinUtilProgramChoco -Action Upgrade -Programs @($u.id)
            } elseif (Get-Command Invoke-WinUtilWingetActionLive -ErrorAction SilentlyContinue) {
                Invoke-WinUtilWingetActionLive -Action Upgrade -PackageId ([string]$u.id) -PackageName ([string]$u.name) -Source ([string]$u.source) -OnProgress {
                    param($prog)
                    $subPct = [int]((($i + ([double]$prog.DownloadPercent / 100.0 * 0.85)) / [Math]::Max($total, 1)) * 100)
                    Step-WinUtilJob -Status "$($prog.StatusText) ($num/$total)" -Percent $subPct -State "Normal"
                }
            } else {
                Install-WinUtilProgramWinget -Action Upgrade -Programs @($u.id)
            }
        }
        foreach ($r in @($pkgResults)) {
            if ($null -ne $r) {
                $results.Add($r)
                if ($null -ne $sync -and $null -ne $sync.Remote -and $sync.Remote.Running -and $sync.Remote.ActiveJobId -and $sync.Remote.ActiveJobSource -eq "desktop") {
                    if (Get-Command Update-WinUtilRemoteDesktopItemOutcome -ErrorAction SilentlyContinue) {
                        try {
                            Update-WinUtilRemoteDesktopItemOutcome -JobId $sync.Remote.ActiveJobId -Key ([string]$u.id) -Outcome ([string]$r.Outcome) -Detail ([string]$r.Detail) -CompletedCount $num -TotalCount $total
                        } catch {
                            Write-Verbose $_
                        }
                    }
                }
            }
        }

        $pctDone = [int](($num / $total) * 100)
        Step-WinUtilJob -Status "Updated $($u.name) ($num/$total)" -Percent $pctDone -State "Normal"
    }

    Complete-WinUtilPackageRun -Action "Upgrade" -Results @($results)
}
