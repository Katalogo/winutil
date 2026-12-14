function Invoke-WinUtilFeatureBatch {
    <#
        .SYNOPSIS
            Installs a batch of Windows optional features with progress reporting.
    #>
    param(
        [Parameter(Mandatory)]
        [string[]]$Features,
        [scriptblock]$OnItemStart,
        [scriptblock]$OnItemComplete,
        [scriptblock]$ShouldCancel
    )

    $total = @($Features).Count
    $completed = 0

    foreach ($feature in $Features) {
        if ($ShouldCancel -and (& $ShouldCancel)) {
            break
        }
        if ($OnItemStart) {
            & $OnItemStart $feature $completed $total
        }
        $completed++
        Step-WinUtilJob -Status "Installing $feature ($completed/$total)" -Percent ([int]((($completed - 1) / $total) * 100))
        Measure-WinUtilStep -Scope "Features" -Name $feature -ScriptBlock {
            Invoke-WinUtilFeatureInstall $feature
        }
        Step-WinUtilJob -Status "Installed $feature ($completed/$total)" -Percent ([int](($completed / $total) * 100))
        if ($OnItemComplete) {
            & $OnItemComplete $feature $completed $total
        }
    }

    Write-Host "A reboot may be required."
}
