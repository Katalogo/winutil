function Invoke-WinUtilTweakBatch {
    <#
        .SYNOPSIS
            Applies or undoes a batch of WinUtil tweaks (and optional DNS setting).
    #>
    param(
        [string[]]$Tweaks = @(),
        [string]$DnsProvider = "Default",
        [switch]$Undo,
        [scriptblock]$OnItemStart,
        [scriptblock]$OnItemComplete,
        [scriptblock]$ShouldCancel
    )

    if ($Undo) {
        $total = @($Tweaks).Count
        Write-WinUtilLog -Component "Tweaks" -Message "Undo tweaks requested: $total selected tweak(s)."

        for ($i = 0; $i -lt $total; $i++) {
            if ($ShouldCancel -and (& $ShouldCancel)) {
                break
            }
            $tweakKey = $Tweaks[$i]
            $tweakLabel = Get-WinUtilTweakDisplayName -Key $tweakKey
            if ($OnItemStart) {
                & $OnItemStart $tweakKey $i $total
            }
            Step-WinUtilJob -Status "Undoing $tweakLabel ($($i + 1)/$total)" -Percent ([int](($i / $total) * 100))
            Measure-WinUtilStep -Scope "Undo tweaks" -Name $tweakKey -ScriptBlock {
                Invoke-WinUtilTweaks $tweakKey -undo $true
            }
            Step-WinUtilJob -Percent ([int]((($i + 1) / $total) * 100))
            if ($OnItemComplete) {
                & $OnItemComplete $tweakKey ($i + 1) $total
            }
        }
        return
    }

    # The restore point has to be taken before anything else changes
    $restorePointTweak = "WPFTweaksRestorePoint"
    $tweaksToRun = @($Tweaks | Where-Object { $_ -ne $restorePointTweak })
    $totalSteps = [Math]::Max(@($Tweaks).Count, 1)
    $completedSteps = 0

    if ($Tweaks -contains $restorePointTweak) {
        if ($ShouldCancel -and (& $ShouldCancel)) {
            return
        }
        if ($OnItemStart) {
            & $OnItemStart $restorePointTweak $completedSteps $totalSteps
        }
        Step-WinUtilJob -Status "Creating restore point" -Percent 0
        Write-WinUtilLog -Component "Tweaks" -Message "Creating restore point before applying selected tweaks."
        Measure-WinUtilStep -Scope "Tweaks" -Name $restorePointTweak -ScriptBlock {
            Invoke-WinUtilTweaks $restorePointTweak
        }
        $completedSteps = 1
        if ($OnItemComplete) {
            & $OnItemComplete $restorePointTweak $completedSteps $totalSteps
        }
    }

    if ($DnsProvider -ne "Default") {
        $dnsResult = Measure-WinUtilStep -Scope "Tweaks" -Name "Set DNS to $DnsProvider" -ScriptBlock {
            @(Set-WinUtilDNS -DNSProvider $DnsProvider)
        }

        # Carrying on after the DNS change failed leaves the machine half configured, so the run
        # ends here and the job layer reports it
        if (@($dnsResult)[-1] -ne $true) {
            throw "The DNS change to $DnsProvider failed, so the remaining tweaks were not applied."
        }
    }

    foreach ($tweak in $tweaksToRun) {
        if ($ShouldCancel -and (& $ShouldCancel)) {
            break
        }
        $tweakLabel = Get-WinUtilTweakDisplayName -Key $tweak
        if ($OnItemStart) {
            & $OnItemStart $tweak $completedSteps $totalSteps
        }
        Step-WinUtilJob -Status "Applying $tweakLabel ($($completedSteps + 1)/$totalSteps)" -Percent ([int](($completedSteps / $totalSteps) * 100))
        Measure-WinUtilStep -Scope "Tweaks" -Name $tweak -ScriptBlock {
            Invoke-WinUtilTweaks $tweak
        }
        $completedSteps++
        Step-WinUtilJob -Percent ([int](($completedSteps / $totalSteps) * 100))
        if ($OnItemComplete) {
            & $OnItemComplete $tweak $completedSteps $totalSteps
        }
    }
}
