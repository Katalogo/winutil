function Invoke-WinUtilPackageAction {
    <#
        .SYNOPSIS
            Executes a package install or uninstall batch through WinGet and Chocolatey.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet("Install", "Uninstall")]
        [string]$Action,

        [Parameter(Mandatory)]
        [PSObject[]]$Packages,

        [Parameter(Mandatory)]
        [string]$ManagerPreference,

        [switch]$ThrowOnFailure
    )

    $packagesSorted = Get-WinUtilSelectedPackages -PackageList $Packages -Preference $ManagerPreference -Action $Action
    $packagesWinget = $packagesSorted['Winget']
    $packagesChoco = $packagesSorted['Choco']
    $totalPackages = @($packagesWinget).Count + @($packagesChoco).Count
    $completedPackages = 0
    $verbProgressive = if ($Action -eq "Install") { "Installing" } else { "Uninstalling" }
    $verbPast = if ($Action -eq "Install") { "Installed" } else { "Uninstalled" }

    Write-WinUtilLog -Component $Action -Message "$Action package manager split: winget=$(@($packagesWinget).Count), choco=$(@($packagesChoco).Count)"

    if ($Action -eq "Uninstall" -and $packagesWinget -contains "Microsoft.Edge") {
        New-Item -Path "$Env:SystemRoot\SystemApps\Microsoft.MicrosoftEdge_8wekyb3d8bbwe\MicrosoftEdge.exe" -Force | Out-Null
    }

    $results = @()

    if ($packagesWinget.Count -gt 0 -and ($Action -eq "Uninstall" -or $packagesWinget -ne "0")) {
        if ($Action -eq "Install") {
            Install-WinUtilWinget
        }
        foreach ($program in $packagesWinget) {
            $position = $completedPackages + 1
            Step-WinUtilJob -Status "$verbProgressive $program ($position/$totalPackages)" -Percent ([int](($completedPackages / $totalPackages) * 100))

            $results += Measure-WinUtilStep -Scope $Action -Name "winget $program" -ScriptBlock {
                Install-WinUtilProgramWinget -Action $Action -Programs @($program)
            }
            $completedPackages++
            Step-WinUtilJob -Status "$verbPast $program ($completedPackages/$totalPackages)" -Percent ([int](($completedPackages / $totalPackages) * 100))
        }
    }

    if ($packagesChoco.Count -gt 0) {
        $position = $completedPackages + 1
        Step-WinUtilJob -Status "$verbProgressive Chocolatey packages ($position/$totalPackages)" -Percent ([int](($completedPackages / $totalPackages) * 100))

        if ($Action -eq "Install") {
            Install-WinUtilChoco
        }
        $chocoBase = [int](($completedPackages / $totalPackages) * 100)
        $chocoSpan = [int]((@($packagesChoco).Count / $totalPackages) * 100)
        $results += Measure-WinUtilStep -Scope $Action -Name "choco $($packagesChoco -join ', ')" -ScriptBlock {
            Install-WinUtilProgramChoco -Action $Action -Programs $packagesChoco -ProgressBase $chocoBase -ProgressSpan $chocoSpan
        }
        $completedPackages += @($packagesChoco).Count
        Step-WinUtilJob -Status "$verbPast Chocolatey packages ($completedPackages/$totalPackages)" -Percent ([int](($completedPackages / $totalPackages) * 100))
    }

    if ($ThrowOnFailure) {
        Complete-WinUtilPackageRun -Action $Action -Results $results
    }

    return $results
}
