function ConvertFrom-WinUtilWingetUpgradeOutput {
    <#
        .SYNOPSIS
            Parses winget upgrade table output into structured update items.
    #>
    param(
        [AllowEmptyString()]
        [string[]]$Lines = @()
    )

    $results = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $Lines -or $Lines.Count -eq 0) {
        return @()
    }

    $normalized = foreach ($raw in $Lines) {
        if ($null -eq $raw) { continue }
        # Strip ANSI escape codes and split any carriage-return spinner frames
        $noAnsi = $raw -replace '\x1B\[[0-9;?]*[ -/]*[@-~]', ''
        $parts = $noAnsi -split "`r"
        $parts[-1]
    }

    $headerIdx = -1
    $idCol = -1
    $verCol = -1
    $availCol = -1
    $srcCol = -1

    for ($i = 0; $i -lt $normalized.Count - 1; $i++) {
        $line = $normalized[$i]
        $nextLine = $normalized[$i + 1]
        if ($line -match '\bName\b' -and $line -match '\bId\b' -and $line -match '\bVersion\b' -and $line -match '\bAvailable\b' -and $nextLine -match '^\s*-{10,}\s*$') {
            $headerIdx = $i + 2
            $idCol = ([regex]::Match($line, '\bId\b')).Index
            $verCol = ([regex]::Match($line, '\bVersion\b')).Index
            $availCol = ([regex]::Match($line, '\bAvailable\b')).Index
            $srcMatch = [regex]::Match($line, '\bSource\b')
            $srcCol = if ($srcMatch.Success) { $srcMatch.Index } else { -1 }
            break
        }
    }

    if ($headerIdx -lt 0 -or $idCol -le 0 -or $verCol -le $idCol -or $availCol -le $verCol) {
        return @()
    }

    for ($i = $headerIdx; $i -lt $normalized.Count; $i++) {
        $row = $normalized[$i]
        if ([string]::IsNullOrWhiteSpace($row)) {
            continue
        }
        if ($row -match '^\s*\d+\s+upgrades?\s+available\.' -or $row -match '^\s*The following packages') {
            break
        }
        if ($row.Length -le $availCol) {
            continue
        }

        # Extract the right-hand whitespace-separated metadata tokens when possible so long/Unicode names never clip IDs
        $sliceByColumns = $true
        $name = ""
        $id = ""
        $currentVer = ""
        $availVer = ""
        $source = "winget"

        if ($srcCol -gt $availCol) {
            $rightTokens = @($row.Substring(0, $row.Length) -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($rightTokens.Count -ge 5 -and $row.Length -ge $srcCol) {
                $possibleSrc = $rightTokens[-1]
                $possibleAvail = $rightTokens[-2]
                $possibleVer = $rightTokens[-3]
                $possibleId = $rightTokens[-4]
                if ($possibleSrc -match '^[A-Za-z0-9._-]+$' -and $possibleId -match '^[A-Za-z0-9._\-+]+$' -and $possibleId.Contains('.')) {
                    $idIdx = $row.LastIndexOf($possibleId)
                    if ($idIdx -gt 0 -and [char]::IsWhiteSpace($row[$idIdx - 1])) {
                        $name = $row.Substring(0, $idIdx).Trim()
                        $id = $possibleId
                        $currentVer = $possibleVer
                        $availVer = $possibleAvail
                        $source = $possibleSrc
                        $sliceByColumns = $false
                    }
                }
            }
        }

        if ($sliceByColumns) {
            $name = $row.Substring(0, [Math]::Min($idCol, $row.Length)).Trim()
            $idLen = [Math]::Max(0, [Math]::Min($verCol, $row.Length) - $idCol)
            $id = $row.Substring($idCol, $idLen).Trim()
            $verLen = [Math]::Max(0, [Math]::Min($availCol, $row.Length) - $verCol)
            $currentVer = $row.Substring($verCol, $verLen).Trim()
            if ($srcCol -gt $availCol -and $row.Length -gt $srcCol) {
                $availVer = $row.Substring($availCol, $srcCol - $availCol).Trim()
                $source = $row.Substring($srcCol).Trim()
            } else {
                $availVer = $row.Substring($availCol).Trim()
            }
        }

        if ([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($availVer)) {
            continue
        }
        if ([string]::IsNullOrWhiteSpace($name)) {
            $name = $id
        }
        if ([string]::IsNullOrWhiteSpace($source)) {
            $source = "winget"
        }

        $results.Add([pscustomobject]@{
            id               = $id
            name             = $name
            currentVersion   = $currentVer
            availableVersion = $availVer
            source           = $source
            manager          = "winget"
        })
    }

    return @($results)
}

function ConvertFrom-WinUtilChocoOutdatedOutput {
    <#
        .SYNOPSIS
            Parses 'choco outdated -r' pipe-delimited output into structured update items.
    #>
    param(
        [AllowEmptyString()]
        [string[]]$Lines = @()
    )

    $results = [System.Collections.Generic.List[object]]::new()
    foreach ($line in @($Lines)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $parts = $line.Trim() -split '\|'
        if ($parts.Count -lt 3) { continue }
        $id = $parts[0].Trim()
        $currentVer = $parts[1].Trim()
        $availVer = $parts[2].Trim()
        $pinned = if ($parts.Count -ge 4) { $parts[3].Trim().ToLowerInvariant() -eq "true" } else { $false }
        if ($pinned -or [string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($availVer)) {
            continue
        }
        $results.Add([pscustomobject]@{
            id               = $id
            name             = $id
            currentVersion   = $currentVer
            availableVersion = $availVer
            source           = "chocolatey"
            manager          = "choco"
        })
    }
    return @($results)
}

function Get-WinUtilAvailableAppUpdates {
    <#
        .SYNOPSIS
            Discovers available application upgrades via WinGet or Chocolatey without modifying packages.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseSingularNouns", "")]
    param(
        [ValidateSet("Winget", "Choco")]
        [string]$ManagerPreference = "Winget"
    )

    $runProcessLines = {
        param([string]$Exe, [string]$Arguments)
        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = $Exe
        $psi.Arguments = $Arguments
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

        $proc = [System.Diagnostics.Process]::Start($psi)
        try {
            $stdout = $proc.StandardOutput.ReadToEnd()
            $null = $proc.StandardError.ReadToEnd()
            if (-not $proc.WaitForExit(30000)) {
                try { $proc.Kill() } catch { $null = $_ }
            }
            if ([string]::IsNullOrWhiteSpace($stdout)) {
                return @()
            }
            return @($stdout -split "`r?`n")
        } finally {
            $proc.Dispose()
        }
    }

    if ($ManagerPreference -eq "Choco") {
        $chocoCmd = Get-Command choco -ErrorAction SilentlyContinue
        if ($null -eq $chocoCmd) {
            return @()
        }
        $lines = & $runProcessLines $chocoCmd.Source "outdated -r"
        return @(ConvertFrom-WinUtilChocoOutdatedOutput -Lines $lines)
    }

    $wingetCmd = Get-Command winget -ErrorAction SilentlyContinue
    if ($null -eq $wingetCmd) {
        return @()
    }
    $lines = & $runProcessLines $wingetCmd.Source "upgrade --include-unknown --accept-source-agreements --disable-interactivity"
    return @(ConvertFrom-WinUtilWingetUpgradeOutput -Lines $lines)
}

function Format-WinUtilByteSize {
    <#
        .SYNOPSIS
            Formats a byte count cleanly for progress status text.
    #>
    param([long]$Bytes)

    if ($Bytes -ge 1GB) { return "{0:N2} GB" -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return "{0:N1} MB" -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return "{0:N0} KB" -f ($Bytes / 1KB) }
    return "$Bytes B"
}

function Get-WinUtilWingetInstallerByteLength {
    <#
        .SYNOPSIS
            Best-effort lookup of expected installer byte size via winget show and HTTP HEAD.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$PackageId,

        [string]$Source = "winget"
    )

    $wingetCmd = Get-Command winget -ErrorAction SilentlyContinue
    if ($null -eq $wingetCmd) { return [long]0 }

    try {
        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = $wingetCmd.Source
        $psi.Arguments = "show --id `"$PackageId`" --source `"$Source`" --accept-source-agreements --disable-interactivity"
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8

        $proc = [System.Diagnostics.Process]::Start($psi)
        $out = $proc.StandardOutput.ReadToEnd()
        $null = $proc.WaitForExit(10000)
        $proc.Dispose()

        if ($out -match '(?im)^\s*Installer\s+Url:\s*(https?://\S+)') {
            $url = $matches[1].Trim()
            try {
                [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
            } catch {
                $null = $_
            }
            $req = [System.Net.HttpWebRequest]::Create($url)
            $req.Method = "HEAD"
            $req.UserAgent = "winget-cli"
            $req.Timeout = 3500
            $req.AllowAutoRedirect = $true
            $resp = $req.GetResponse()
            try {
                if ($resp.ContentLength -gt 0) {
                    return [long]$resp.ContentLength
                }
            } finally {
                $resp.Close()
            }
        }
    } catch {
        Write-Verbose "Could not probe installer size for ${PackageId}: $($_.Exception.Message)"
    }
    return [long]0
}

function Invoke-WinUtilWingetActionLive {
    <#
        .SYNOPSIS
            Executes a single WinGet Install or Upgrade while streaming stdout/stderr lines and live download/install progress callbacks.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSReviewUnusedParameter", "OnLog")]
    param(
        [ValidateSet("Install", "Upgrade")]
        [string]$Action = "Upgrade",

        [Parameter(Mandatory)]
        [string]$PackageId,

        [string]$PackageName = $PackageId,

        [string]$Source = "winget",

        [scriptblock]$OnProgress,

        [scriptblock]$OnLog,

        [scriptblock]$ShouldCancel
    )

    $targetId = $PackageId
    $targetSource = if ([string]::IsNullOrWhiteSpace($Source)) { "winget" } else { $Source }
    if ($targetId.StartsWith("msstore:", [System.StringComparison]::OrdinalIgnoreCase)) {
        $targetSource = "msstore"
        $targetId = $targetId.Substring("msstore:".Length)
    }

    if ($targetId -eq "Microsoft.PowerShell" -and (Get-Command Update-WinUtilPowerShellMSI -ErrorAction SilentlyContinue)) {
        $msiResult = Update-WinUtilPowerShellMSI
        if ($msiResult.Outcome -ne "NotInstalled") {
            return $msiResult
        }
    }

    $wingetCmd = Get-Command winget -ErrorAction SilentlyContinue
    if ($null -eq $wingetCmd) {
        return [pscustomobject]@{
            Package  = $PackageId
            Manager  = "winget"
            Action   = $Action
            ExitCode = -1
            Outcome  = "Failed"
            Detail   = "winget.exe was not found on PATH."
        }
    }

    Write-WinUtilLog -Component "Package" -Message "$Action winget package: $targetId (source: $targetSource)"

    if ($OnProgress) {
        & $OnProgress ([pscustomobject]@{
            Phase           = "Searching"
            DownloadPercent = 0
            DownloadedBytes = [long]0
            TotalBytes      = [long]0
            StatusText      = "$PackageName - Checking installer metadata..."
        })
    }

    $expectedBytes = Get-WinUtilWingetInstallerByteLength -PackageId $targetId -Source $targetSource
    $tempRoot = Join-Path $env:TEMP "WinGet"
    $startUtc = [DateTime]::UtcNow.AddSeconds(-2)

    $subCommand = if ($Action -eq "Install") { "install" } else { "upgrade" }
    $includeUnknownFlag = if ($Action -eq "Upgrade") { " --include-unknown" } else { "" }

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $wingetCmd.Source
    $psi.Arguments = "$subCommand --id `"$targetId`" --exact --accept-package-agreements --accept-source-agreements --source `"$targetSource`"$includeUnknownFlag --silent --disable-interactivity"
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $psi

    $progState = @{
        Phase             = "Preparing"
        DownloadPercent   = 0
        DownloadedBytes   = [long]0
        LastEmitAt        = [DateTime]::MinValue
        LastText          = ""
        LastConsoleAt     = [DateTime]::MinValue
        LastConsolePct    = -1
        LastConsolePhase  = ""
        InlineBarActive   = $false
    }
    $capturedLines = [System.Collections.Generic.List[string]]::new()

    $finishInlineBar = {
        if ($progState.InlineBarActive -and (Get-Command Write-WinUtilHost -ErrorAction SilentlyContinue)) {
            $progState.InlineBarActive = $false
            try { Write-WinUtilHost "" } catch { $null = $_ }
        }
    }

    $emitState = {
        param([string]$CurrentPhase, [int]$Pct, [long]$Loaded, [long]$Total, [string]$Text, [switch]$Force)
        $now = [DateTime]::UtcNow

        if ($CurrentPhase -eq "Downloading" -and $Loaded -gt 0) {
            if ($Force -or $Pct -ne $progState.LastConsolePct -or ($now - $progState.LastConsoleAt).TotalMilliseconds -ge 350) {
                $progState.LastConsoleAt = $now
                $progState.LastConsolePct = $Pct
                $progState.LastConsolePhase = $CurrentPhase
                $barWidth = 30
                $filled = if ($Pct -gt 0) { [Math]::Min($barWidth, [int][Math]::Round(($Pct / 100.0) * $barWidth)) } else { 0 }
                $empty = $barWidth - $filled
                $fillChar = [char]0x2588
                $emptyChar = [char]0x2592
                $fmtConsoleBytes = {
                    param([long]$B)
                    if ($B -ge 1GB) { return "{0:N2} GB" -f ($B / 1GB) }
                    if ($B -ge 100MB) { return "{0:N0} MB" -f ($B / 1MB) }
                    return Format-WinUtilByteSize $B
                }
                $sizeSummary = if ($Total -gt 0) {
                    "$(& $fmtConsoleBytes $Loaded) / $(& $fmtConsoleBytes $Total)"
                } else {
                    "$(& $fmtConsoleBytes $Loaded)"
                }
                if (Get-Command Write-WinUtilHost -ErrorAction SilentlyContinue) {
                    try {
                        Write-WinUtilHost "`r  " -NoNewline
                        if ($filled -gt 0) {
                            Write-WinUtilHost ($fillChar.ToString() * $filled) -ForegroundColor Cyan -NoNewline
                        }
                        if ($empty -gt 0) {
                            Write-WinUtilHost ($emptyChar.ToString() * $empty) -ForegroundColor DarkBlue -NoNewline
                        }
                        Write-WinUtilHost "  $sizeSummary   " -NoNewline
                        $progState.InlineBarActive = $true
                    } catch {
                        $null = $_
                    }
                }
            }
        } elseif ($Force -or $CurrentPhase -ne $progState.LastConsolePhase) {
            & $finishInlineBar
            $progState.LastConsoleAt = $now
            $progState.LastConsolePhase = $CurrentPhase
        }

        if (-not $OnProgress) { return }
        if ($Force -or $Text -ne $progState.LastText -or ($now - $progState.LastEmitAt).TotalMilliseconds -ge 350) {
            $progState.LastEmitAt = $now
            $progState.LastText = $Text
            & $OnProgress ([pscustomobject]@{
                Phase           = $CurrentPhase
                DownloadPercent = $Pct
                DownloadedBytes = $Loaded
                TotalBytes      = $Total
                StatusText      = $Text
            })
        }
    }

    $processLine = {
        param([string]$StreamName, [string]$RawText)
        if ($null -eq $RawText) { return }
        $text = $RawText -replace '\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)', ''
        $text = [regex]::Replace($text, '\x1B\[(\d*)C', { param($m) $cnt = if ($m.Groups[1].Value) { [int]$m.Groups[1].Value } else { 1 }; return (' ' * $cnt) })
        $text = $text -replace '\x1B\[[0-9;?]*[ -/]*[@-~]', ''
        $text = $text -replace '\x1B.', ''
        $clean = ($text -replace '[\u2580-\u259F]', '').Trim()
        if ([string]::IsNullOrWhiteSpace($clean) -or $clean -match '^[\-\|\\/\s]+$') {
            return
        }

        if ($clean -match '([\d.]+)\s*(B|KB|MB|GB)\s*/\s*([\d.]+)\s*(B|KB|MB|GB)') {
            if ($progState.Phase -notin @("Preparing", "Downloading")) {
                return
            }
            $loadedVal = [double]$matches[1]
            $loadedUnit = $matches[2]
            $totalVal = [double]$matches[3]
            $totalUnit = $matches[4]
            $loadedB = ConvertFrom-WinUtilByteToken -Value $loadedVal -Unit $loadedUnit
            $totalB = ConvertFrom-WinUtilByteToken -Value $totalVal -Unit $totalUnit
            $progState.Phase = "Downloading"
            $progState.DownloadedBytes = $loadedB
            if ($totalB -gt 0) {
                $progState.DownloadPercent = [Math]::Min(100, [int][Math]::Floor(($loadedB / [double]$totalB) * 100))
                & $emitState "Downloading" $progState.DownloadPercent $loadedB $totalB "$PackageName - Downloading $($matches[1]) $loadedUnit / $($matches[3]) $totalUnit ($($progState.DownloadPercent)%)"
            } else {
                & $emitState "Downloading" $progState.DownloadPercent $loadedB $expectedBytes "$PackageName - Downloading $($matches[1]) $loadedUnit"
            }
            return
        }

        if ($clean -match '^\s*(\d{1,3})\s*%\s*$') {
            if ($progState.Phase -notin @("Preparing", "Downloading")) {
                return
            }
            $pctOnly = [Math]::Min(100, [int]$matches[1])
            $progState.Phase = "Downloading"
            $progState.DownloadPercent = $pctOnly
            & $emitState "Downloading" $pctOnly $progState.DownloadedBytes $expectedBytes "$PackageName - Downloading ($pctOnly%)"
            return
        }

        if ($clean -notmatch '^This application is licensed to you' -and
            $clean -notmatch '^Microsoft is not responsible for' -and
            ($capturedLines.Count -eq 0 -or $capturedLines[$capturedLines.Count - 1] -ne $clean)) {
            $capturedLines.Add($clean)
            if ($OnLog) { & $OnLog $StreamName $clean }
        }

        if (Get-Command Write-WinUtilHost -ErrorAction SilentlyContinue) {
            & $finishInlineBar
            try {
                if ($clean -match 'not permitted|cannot be|failed|error|denied') {
                    Write-WinUtilHost $clean -ForegroundColor ([System.ConsoleColor]::Red)
                } else {
                    Write-WinUtilHost $clean
                }
            } catch {
                $null = $_
            }
        }

        if ($clean -match '^Found\s+') {
            if ($progState.Phase -eq "Preparing") {
                & $emitState "Preparing" 0 $progState.DownloadedBytes $expectedBytes "$PackageName - Found installer" -Force
            }
        } elseif ($clean -match '^Downloading\s+') {
            if ($progState.Phase -eq "Preparing") {
                $progState.Phase = "Downloading"
                & $emitState "Downloading" $progState.DownloadPercent $progState.DownloadedBytes $expectedBytes "$PackageName - Downloading..." -Force
            }
        } elseif ($clean -match 'verified installer hash') {
            $progState.Phase = "Verifying"
            $progState.DownloadPercent = 100
            & $emitState "Verifying" 100 $progState.DownloadedBytes $expectedBytes "$PackageName - Verified installer" -Force
        } elseif ($clean -match 'Extracting archive') {
            $progState.Phase = "Extracting"
            $progState.DownloadPercent = 100
            & $emitState "Extracting" 100 $progState.DownloadedBytes $expectedBytes "$PackageName - Extracting archive..." -Force
        } elseif ($clean -match 'Starting package install') {
            $progState.Phase = "Installing"
            $progState.DownloadPercent = 100
            & $emitState "Installing" 100 $progState.DownloadedBytes $expectedBytes "$PackageName - Installing..." -Force
        } elseif ($clean -match 'Successfully installed') {
            $progState.Phase = "Installed"
            $progState.DownloadPercent = 100
            & $emitState "Installed" 100 $progState.DownloadedBytes $expectedBytes "$PackageName - Installed" -Force
        }
    }

    $probeDownloadedBytes = {
        if (-not (Test-Path -LiteralPath $tempRoot)) { return [long]0 }
        $maxLen = [long]0
        $dirs = @(Get-ChildItem -LiteralPath $tempRoot -Directory -Filter "$targetId*" -ErrorAction SilentlyContinue)
        foreach ($d in $dirs) {
            $files = @(Get-ChildItem -LiteralPath $d.FullName -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTimeUtc -ge $startUtc })
            foreach ($f in $files) {
                if ($f.Length -gt $maxLen) { $maxLen = [long]$f.Length }
            }
        }
        if ($maxLen -eq 0) {
            $cacheDir = Join-Path $tempRoot "cache"
            if (Test-Path -LiteralPath $cacheDir) {
                $cacheFiles = @(Get-ChildItem -LiteralPath $cacheDir -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTimeUtc -ge $startUtc })
                foreach ($cf in $cacheFiles) {
                    if ($cf.Length -gt $maxLen) { $maxLen = [long]$cf.Length }
                }
            }
        }
        return $maxLen
    }

    $probeDoSvcBytes = {
        if (-not (Get-Command Get-DeliveryOptimizationStatus -ErrorAction SilentlyContinue)) {
            return $null
        }
        try {
            $jobs = @(Get-DeliveryOptimizationStatus -ErrorAction SilentlyContinue | Where-Object { $_.FileSize -gt 0 -and $_.Status -eq "Downloading" })
            if ($jobs.Count -eq 0) { return $null }
            $matched = $null
            if ($expectedBytes -gt 0) {
                $matched = $jobs | Where-Object { [Math]::Abs([long]$_.FileSize - $expectedBytes) -le 65536 } | Select-Object -First 1
            }
            if ($null -eq $matched) {
                $matched = $jobs | Sort-Object BytesTransferred -Descending | Select-Object -First 1
            }
            if ($null -ne $matched -and $matched.BytesTransferred -gt 0) {
                return [pscustomobject]@{
                    Loaded = [long]$matched.BytesTransferred
                    Total  = [long]$matched.FileSize
                }
            }
        } catch {
            Write-Verbose "DoSvc probe error: $($_.Exception.Message)"
        }
        return $null
    }

    $exitCode = -1
    $ranConPty = $false
    if (Initialize-WinUtilConPtyType) {
        $conPty = [WinUtilConPtyScreen]::new()
        try {
            $cmdLine = "`"$($wingetCmd.Source)`" $($psi.Arguments)"
            if ($conPty.Start($cmdLine)) {
                $ranConPty = $true
                $proc.Dispose()
                $seenRows = [System.Collections.Generic.HashSet[string]]::new()
                $lastOscPct = -1
                $lastDoCheck = [DateTime]::MinValue
                $lastWaitHeartbeat = [DateTime]::UtcNow
                $startWall = [DateTime]::UtcNow

                $inspectScreen = {
                    $lines = $conPty.GetScreenLines()
                    foreach ($rowText in $lines) {
                        if ($rowText -match '([\d.]+)\s*(B|KB|MB|GB)\s*/\s*([\d.]+)\s*(B|KB|MB|GB)') {
                            & $processLine "stdout" $rowText
                        } elseif ($rowText -match '^\s*(\d{1,3})\s*%\s*$') {
                            & $processLine "stdout" $rowText
                        } elseif (-not $seenRows.Contains($rowText)) {
                            $null = $seenRows.Add($rowText)
                            & $processLine "stdout" $rowText
                        }
                    }

                    $oscState = $conPty.OscState
                    $oscPct = $conPty.OscPercent
                    if ($oscState -eq 1 -and $oscPct -gt 0 -and $oscPct -ne $lastOscPct -and $progState.Phase -in @("Preparing", "Downloading")) {
                        $lastOscPct = $oscPct
                        $progState.Phase = "Downloading"
                        $progState.DownloadPercent = [Math]::Min(100, $oscPct)
                        $estLoaded = if ($expectedBytes -gt 0) { [long](($progState.DownloadPercent / 100.0) * $expectedBytes) } else { $progState.DownloadedBytes }
                        if ($estLoaded -gt $progState.DownloadedBytes) { $progState.DownloadedBytes = $estLoaded }
                        $sizeLabel = if ($expectedBytes -gt 0) {
                            "$(Format-WinUtilByteSize $progState.DownloadedBytes) / $(Format-WinUtilByteSize $expectedBytes) ($($progState.DownloadPercent)%)"
                        } else {
                            "$($progState.DownloadPercent)%"
                        }
                        & $emitState "Downloading" $progState.DownloadPercent $progState.DownloadedBytes $expectedBytes "$PackageName - Downloading $sizeLabel"
                    }
                }

                while ($conPty.IsRunning) {
                    if ($ShouldCancel -and (& $ShouldCancel)) {
                        $conPty.Kill()
                        break
                    }
                    & $inspectScreen

                    $now = [DateTime]::UtcNow
                    if ($progState.Phase -in @("Preparing", "Downloading") -and ($now - $lastDoCheck).TotalSeconds -ge 1.5) {
                        $lastDoCheck = $now
                        $doProg = & $probeDoSvcBytes
                        if ($null -ne $doProg -and $doProg.Loaded -gt $progState.DownloadedBytes) {
                            $progState.Phase = "Downloading"
                            $progState.DownloadedBytes = $doProg.Loaded
                            $totB = if ($doProg.Total -gt 0) { $doProg.Total } else { $expectedBytes }
                            if ($totB -gt 0) {
                                $progState.DownloadPercent = [Math]::Min(99, [int][Math]::Floor(($doProg.Loaded / [double]$totB) * 100))
                                $sizeText = "$(Format-WinUtilByteSize $doProg.Loaded) / $(Format-WinUtilByteSize $totB) ($($progState.DownloadPercent)%)"
                            } else {
                                $sizeText = "$(Format-WinUtilByteSize $doProg.Loaded) downloaded"
                            }
                            & $emitState "Downloading" $progState.DownloadPercent $doProg.Loaded $totB "$PackageName - Downloading $sizeText" -Force
                        } elseif ($progState.Phase -eq "Downloading" -and $progState.DownloadedBytes -eq 0 -and ($now - $lastWaitHeartbeat).TotalSeconds -ge 3.0) {
                            $lastWaitHeartbeat = $now
                            $sec = [int]($now - $startWall).TotalSeconds
                            $sizeHint = if ($expectedBytes -gt 0) { " ($(Format-WinUtilByteSize $expectedBytes))" } else { "" }
                            & $emitState "Downloading" 0 0 $expectedBytes "$PackageName - Connecting to download$sizeHint (${sec}s)..." -Force
                        }
                    }

                    Start-Sleep -Milliseconds 150
                }
                $exitCode = [int]$conPty.Complete()
                & $inspectScreen
                & $finishInlineBar
            }
        } catch {
            Write-Verbose "ConPTY execution fell back to StandardOutput pipe: $($_.Exception.Message)"
            $ranConPty = $false
        } finally {
            $conPty.Dispose()
        }
    }

    if (-not $ranConPty) {
        try {
            [void]$proc.Start()
            $outTask = $proc.StandardOutput.ReadLineAsync()
            $errTask = $proc.StandardError.ReadLineAsync()
            $outEof = $false
            $errEof = $false

            while (-not $proc.HasExited -or -not $outEof -or -not $errEof) {
                if ($ShouldCancel -and (& $ShouldCancel)) {
                    try { $proc.Kill() } catch { $null = $_ }
                    break
                }

                while (-not $outEof -and $outTask.IsCompleted) {
                    $line = $outTask.GetAwaiter().GetResult()
                    if ($null -eq $line) {
                        $outEof = $true
                    } else {
                        & $processLine "stdout" $line
                        $outTask = $proc.StandardOutput.ReadLineAsync()
                    }
                }

                while (-not $errEof -and $errTask.IsCompleted) {
                    $errLine = $errTask.GetAwaiter().GetResult()
                    if ($null -eq $errLine) {
                        $errEof = $true
                    } else {
                        & $processLine "stderr" $errLine
                        $errTask = $proc.StandardError.ReadLineAsync()
                    }
                }

                if ($progState.Phase -in @("Preparing", "Downloading")) {
                    $loaded = & $probeDownloadedBytes
                    if ($loaded -gt 0 -and $loaded -ge $progState.DownloadedBytes) {
                        $progState.Phase = "Downloading"
                        $progState.DownloadedBytes = $loaded
                        if ($expectedBytes -gt 0) {
                            $progState.DownloadPercent = [Math]::Min(99, [int][Math]::Floor(($loaded / [double]$expectedBytes) * 100))
                            $sizeText = "$(Format-WinUtilByteSize $loaded) / $(Format-WinUtilByteSize $expectedBytes) ($($progState.DownloadPercent)%)"
                        } else {
                            $progState.DownloadPercent = 0
                            $sizeText = "$(Format-WinUtilByteSize $loaded) downloaded"
                        }
                        & $emitState $progState.Phase $progState.DownloadPercent $loaded $expectedBytes "$PackageName - Downloading $sizeText"
                    }
                }

                if (-not $proc.HasExited) {
                    Start-Sleep -Milliseconds 250
                } else {
                    Start-Sleep -Milliseconds 50
                    if ($outEof -and $errEof) { break }
                }
            }

            $proc.WaitForExit()
            $exitCode = [int]$proc.ExitCode
            & $finishInlineBar
        } finally {
            $proc.Dispose()
        }
    }

    $adminContextProhibited = -1978335107
    $nothingToDo = @{
        -1978335135 = "already installed"
        -1978335189 = "no applicable update"
    }
    $rebootExitCodes = @{
        3010        = "installed, a restart is needed to finish"
        1641        = "installed, the installer started a restart"
        -1978334967 = "installed, a restart is needed to finish"
        -1978334965 = "installed, the installer started a restart"
    }

    if ($exitCode -eq 0) {
        $outcome = "Succeeded"
        $detail = "exit code 0"
    } elseif ($rebootExitCodes.ContainsKey($exitCode)) {
        $outcome = "Succeeded"
        $detail = $rebootExitCodes[$exitCode]
    } elseif ($nothingToDo.ContainsKey($exitCode)) {
        $outcome = "Skipped"
        $detail = $nothingToDo[$exitCode]
    } elseif ($exitCode -eq $adminContextProhibited) {
        $outcome = "Skipped"
        $detail = "user-scoped installation cannot be modified from elevated session"
    } else {
        $outcome = "Failed"
        $lastMsg = ""
        for ($ci = $capturedLines.Count - 1; $ci -ge 0; $ci--) {
            if ($capturedLines[$ci] -match 'not permitted|cannot be|failed|error|denied|unable|hash|corrupt|invalid|mismatch|timed out') {
                $lastMsg = $capturedLines[$ci]
                break
            }
        }
        if ([string]::IsNullOrWhiteSpace($lastMsg) -and $capturedLines.Count -gt 0) {
            $lastMsg = $capturedLines[$capturedLines.Count - 1]
        }
        $detail = "WinGet exit 0x{0:X8}" -f $exitCode
        if (-not [string]::IsNullOrWhiteSpace($lastMsg)) {
            $detail = "$detail ($lastMsg)"
        }
    }

    $lvl = if ($outcome -eq "Failed") { "ERROR" } else { "INFO" }
    Write-WinUtilLog -Level $lvl -Component "Package" -Message "$Action winget package $($outcome.ToLowerInvariant()): $targetId ($detail)"

    return [pscustomobject]@{
        Package  = $PackageId
        Manager  = "winget"
        Action   = $Action
        ExitCode = $exitCode
        Outcome  = $outcome
        Detail   = $detail
    }
}

function Initialize-WinUtilConPtyType {
    <#
        .SYNOPSIS
            Compiles the lightweight 2D VT ConPTY screen buffer wrapper once per session so WinGet progress bars stay intact.
    #>
    if ("WinUtilConPtyScreen" -as [type]) {
        return $true
    }

    try {
        Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public sealed class WinUtilConPtyScreen : IDisposable {
    [StructLayout(LayoutKind.Sequential)] public struct COORD { public short X; public short Y; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct STARTUPINFOEX { public STARTUPINFO StartupInfo; public IntPtr lpAttributeList; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct STARTUPINFO { public int cb; public string lpReserved; public string lpDesktop; public string lpTitle; public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags; public short wShowWindow, cbReserved2; public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError; }
    [StructLayout(LayoutKind.Sequential)] public struct PROCESS_INFORMATION { public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId; }

    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CreatePipe(out SafeFileHandle hReadPipe, out SafeFileHandle hWritePipe, IntPtr lpPipeAttributes, int nSize);
    [DllImport("kernel32.dll", SetLastError = true)] static extern int CreatePseudoConsole(COORD size, SafeFileHandle hInput, SafeFileHandle hOutput, uint dwFlags, out IntPtr phPC);
    [DllImport("kernel32.dll", SetLastError = true)] static extern void ClosePseudoConsole(IntPtr hPC);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool InitializeProcThreadAttributeList(IntPtr lpAttributeList, int dwAttributeCount, int dwFlags, ref IntPtr lpSize);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool UpdateProcThreadAttribute(IntPtr lpAttributeList, uint dwFlags, IntPtr Attribute, IntPtr lpValue, IntPtr cbSize, IntPtr lpPreviousValue, IntPtr lpReturnSize);
    [DllImport("kernel32.dll", SetLastError = true)] static extern void DeleteProcThreadAttributeList(IntPtr lpAttributeList);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool CreateProcess(string lpApplicationName, string lpCommandLine, IntPtr lpProcessAttributes, IntPtr lpThreadAttributes, bool bInheritHandles, uint dwCreationFlags, IntPtr lpEnvironment, string lpCurrentDirectory, ref STARTUPINFOEX lpStartupInfo, out PROCESS_INFORMATION lpProcessInformation);
    [DllImport("kernel32.dll", SetLastError = true)] static extern uint WaitForSingleObject(IntPtr hHandle, uint dwMilliseconds);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetExitCodeProcess(IntPtr hProcess, out uint lpExitCode);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateProcess(IntPtr hProcess, uint uExitCode);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr hObject);

    private const int Rows = 30;
    private const int Cols = 120;
    private readonly char[,] _screen = new char[Rows, Cols];
    private readonly object _lock = new object();
    private int _row = 0;
    private int _col = 0;
    private int _vtState = 0; // 0=text, 1=esc, 2=csi, 3=osc, 4=oscEsc
    private readonly StringBuilder _escBuf = new StringBuilder();
    private SafeFileHandle _inWrite;
    private SafeFileHandle _outRead;
    private IntPtr _hPC = IntPtr.Zero;
    private IntPtr _attrList = IntPtr.Zero;
    private PROCESS_INFORMATION _pi;
    private Thread _reader;

    public volatile int OscState = 0;
    public volatile int OscPercent = 0;

    public WinUtilConPtyScreen() {
        ClearAll();
    }

    private void ClearAll() {
        for (int r = 0; r < Rows; r++)
            for (int c = 0; c < Cols; c++)
                _screen[r, c] = ' ';
        _row = 0;
        _col = 0;
    }

    private void NewLine() {
        if (_row < Rows - 1) {
            _row++;
        } else {
            for (int r = 0; r < Rows - 1; r++)
                for (int c = 0; c < Cols; c++)
                    _screen[r, c] = _screen[r + 1, c];
            for (int c = 0; c < Cols; c++)
                _screen[Rows - 1, c] = ' ';
        }
    }

    private void HandleOsc(string payload) {
        if (payload.StartsWith("9;4;")) {
            string[] parts = payload.Split(';');
            int st, pct;
            if (parts.Length >= 4 && int.TryParse(parts[2], out st) && int.TryParse(parts[3], out pct)) {
                OscState = st;
                OscPercent = pct;
            }
        }
    }

    private static int ParseArg(string[] parts, int idx, int defVal) {
        int val;
        if (idx < parts.Length && int.TryParse(parts[idx], out val) && val > 0) return val;
        return defVal;
    }

    private void HandleCsi(string seq, char cmd) {
        if (seq.StartsWith("?")) return;
        string[] parts = seq.Split(';');
        switch (cmd) {
            case 'H':
            case 'f':
                _row = Math.Max(0, Math.Min(Rows - 1, ParseArg(parts, 0, 1) - 1));
                _col = Math.Max(0, Math.Min(Cols - 1, ParseArg(parts, 1, 1) - 1));
                break;
            case 'A':
                _row = Math.Max(0, _row - ParseArg(parts, 0, 1));
                break;
            case 'B':
                _row = Math.Min(Rows - 1, _row + ParseArg(parts, 0, 1));
                break;
            case 'C':
                _col = Math.Min(Cols - 1, _col + ParseArg(parts, 0, 1));
                break;
            case 'D':
                _col = Math.Max(0, _col - ParseArg(parts, 0, 1));
                break;
            case 'G':
                _col = Math.Max(0, Math.Min(Cols - 1, ParseArg(parts, 0, 1) - 1));
                break;
            case 'K':
                int kMode = 0;
                if (parts.Length > 0) int.TryParse(parts[0], out kMode);
                int kStart = (kMode == 1 || kMode == 2) ? 0 : _col;
                int kEnd = (kMode == 1) ? _col : Cols - 1;
                for (int c = kStart; c <= kEnd; c++) _screen[_row, c] = ' ';
                break;
            case 'J':
                int jMode = 0;
                if (parts.Length > 0) int.TryParse(parts[0], out jMode);
                if (jMode == 2 || jMode == 3) ClearAll();
                break;
        }
    }

    public void Feed(string chunk) {
        lock (_lock) {
            foreach (char ch in chunk) {
                if (_vtState == 0) {
                    if (ch == '\x1B') {
                        _vtState = 1;
                    } else if (ch == '\r') {
                        _col = 0;
                    } else if (ch == '\n') {
                        NewLine();
                    } else if (ch == '\b') {
                        if (_col > 0) _col--;
                    } else if (ch >= ' ') {
                        if (_col >= Cols) { _col = 0; NewLine(); }
                        _screen[_row, _col++] = ch;
                    }
                } else if (_vtState == 1) {
                    if (ch == '[') { _escBuf.Length = 0; _vtState = 2; }
                    else if (ch == ']') { _escBuf.Length = 0; _vtState = 3; }
                    else { _vtState = 0; }
                } else if (_vtState == 2) {
                    if (ch >= '@' && ch <= '~') {
                        HandleCsi(_escBuf.ToString(), ch);
                        _vtState = 0;
                    } else if (_escBuf.Length < 64) {
                        _escBuf.Append(ch);
                    } else {
                        _vtState = 0;
                    }
                } else if (_vtState == 3) {
                    if (ch == '\x07') { HandleOsc(_escBuf.ToString()); _vtState = 0; }
                    else if (ch == '\x1B') { _vtState = 4; }
                    else if (_escBuf.Length < 256) { _escBuf.Append(ch); }
                    else { _vtState = 0; }
                } else if (_vtState == 4) {
                    if (ch == '\\') HandleOsc(_escBuf.ToString());
                    _vtState = 0;
                }
            }
        }
    }

    public string[] GetScreenLines() {
        var result = new List<string>();
        lock (_lock) {
            var sb = new StringBuilder(Cols);
            for (int r = 0; r < Rows; r++) {
                sb.Length = 0;
                for (int c = 0; c < Cols; c++) sb.Append(_screen[r, c]);
                string trimmed = sb.ToString().Trim();
                if (trimmed.Length > 0) result.Add(trimmed);
            }
        }
        return result.ToArray();
    }

    public bool Start(string commandLine) {
        SafeFileHandle inRead = null;
        SafeFileHandle outWrite = null;
        try {
            if (!CreatePipe(out inRead, out _inWrite, IntPtr.Zero, 0)) return false;
            if (!CreatePipe(out _outRead, out outWrite, IntPtr.Zero, 0)) return false;
            if (CreatePseudoConsole(new COORD { X = Cols, Y = Rows }, inRead, outWrite, 0, out _hPC) != 0) return false;

            inRead.Dispose(); inRead = null;
            outWrite.Dispose(); outWrite = null;

            IntPtr lpSize = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref lpSize);
            _attrList = Marshal.AllocHGlobal(lpSize);
            if (!InitializeProcThreadAttributeList(_attrList, 1, 0, ref lpSize)) return false;
            if (!UpdateProcThreadAttribute(_attrList, 0, (IntPtr)0x00020016, _hPC, (IntPtr)IntPtr.Size, IntPtr.Zero, IntPtr.Zero)) return false;

            var si = new STARTUPINFOEX();
            si.StartupInfo.cb = Marshal.SizeOf(typeof(STARTUPINFOEX));
            si.StartupInfo.dwFlags = 0x00000100;
            si.lpAttributeList = _attrList;

            if (!CreateProcess(null, commandLine, IntPtr.Zero, IntPtr.Zero, false, 0x00080000, IntPtr.Zero, null, ref si, out _pi)) {
                return false;
            }

            _reader = new Thread(() => {
                try {
                    using (var fs = new FileStream(_outRead, FileAccess.Read, 4096, false)) {
                        byte[] buf = new byte[4096];
                        int n;
                        var decoder = Encoding.UTF8.GetDecoder();
                        char[] chars = new char[4096];
                        while ((n = fs.Read(buf, 0, buf.Length)) > 0) {
                            int charCount = decoder.GetChars(buf, 0, n, chars, 0);
                            if (charCount > 0) Feed(new string(chars, 0, charCount));
                        }
                    }
                } catch {}
            });
            _reader.IsBackground = true;
            _reader.Start();
            return true;
        } catch {
            return false;
        } finally {
            if (inRead != null) inRead.Dispose();
            if (outWrite != null) outWrite.Dispose();
        }
    }

    public bool IsRunning {
        get { return _pi.hProcess != IntPtr.Zero && WaitForSingleObject(_pi.hProcess, 0) == 258; }
    }

    public void Kill() {
        if (_pi.hProcess != IntPtr.Zero) TerminateProcess(_pi.hProcess, 1);
    }

    public int Complete() {
        uint code = 0;
        if (_pi.hProcess != IntPtr.Zero) {
            WaitForSingleObject(_pi.hProcess, 0xFFFFFFFF);
            GetExitCodeProcess(_pi.hProcess, out code);
        }
        if (_hPC != IntPtr.Zero) {
            ClosePseudoConsole(_hPC);
            _hPC = IntPtr.Zero;
        }
        if (_reader != null) _reader.Join(1500);
        return (int)code;
    }

    public void Dispose() {
        if (_hPC != IntPtr.Zero) { ClosePseudoConsole(_hPC); _hPC = IntPtr.Zero; }
        if (_attrList != IntPtr.Zero) { DeleteProcThreadAttributeList(_attrList); Marshal.FreeHGlobal(_attrList); _attrList = IntPtr.Zero; }
        if (_pi.hThread != IntPtr.Zero) { CloseHandle(_pi.hThread); _pi.hThread = IntPtr.Zero; }
        if (_pi.hProcess != IntPtr.Zero) { CloseHandle(_pi.hProcess); _pi.hProcess = IntPtr.Zero; }
        if (_inWrite != null) { _inWrite.Dispose(); _inWrite = null; }
        if (_outRead != null) { _outRead.Dispose(); _outRead = null; }
    }
}
"@
        return ($null -ne ("WinUtilConPtyScreen" -as [type]))
    } catch {
        Write-Verbose "ConPTY initialization failed: $($_.Exception.Message)"
        return $false
    }
}

function ConvertFrom-WinUtilByteToken {
    <#
        .SYNOPSIS
            Converts a numeric value and unit (B, KB, MB, GB) into bytes.
    #>
    param(
        [double]$Value,
        [string]$Unit
    )

    switch ($Unit.ToUpperInvariant()) {
        "GB" { return [long]($Value * 1GB) }
        "MB" { return [long]($Value * 1MB) }
        "KB" { return [long]($Value * 1KB) }
        default { return [long]$Value }
    }
}

function Invoke-WinUtilWingetUpgradeLive {
    <#
        .SYNOPSIS
            Compatibility wrapper around Invoke-WinUtilWingetActionLive for single-package upgrades.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$PackageId,
        [string]$PackageName = $PackageId,
        [string]$Source = "winget",
        [scriptblock]$OnProgress,
        [scriptblock]$OnLog,
        [scriptblock]$ShouldCancel
    )

    return Invoke-WinUtilWingetActionLive -Action Upgrade -PackageId $PackageId -PackageName $PackageName -Source $Source -OnProgress $OnProgress -OnLog $OnLog -ShouldCancel $ShouldCancel
}
