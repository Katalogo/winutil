#===========================================================================
# Tests - WinUtil Remote Host API, Tokens, Allowlist, QR, and SSE
#===========================================================================

BeforeAll {
    $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
    . (Join-Path $script:repoRoot "functions\remote\New-WinUtilQrMatrix.ps1")
    . (Join-Path $script:repoRoot "functions\remote\Get-WinUtilRemoteNetworkInfo.ps1")
    . (Join-Path $script:repoRoot "functions\remote\Get-WinUtilAvailableAppUpdates.ps1")
    . (Join-Path $script:repoRoot "functions\remote\Set-WinUtilRemoteState.ps1")
    . (Join-Path $script:repoRoot "functions\remote\Invoke-WinUtilRemoteApi.ps1")
    . (Join-Path $script:repoRoot "functions\remote\Invoke-WinUtilRemoteWorker.ps1")

    function Write-WinUtilLog {
        param($Message, $Level, $Component, [switch]$Detail, [switch]$FileOnly)
        $null = $Message, $Level, $Component, $Detail, $FileOnly
    }
    function Step-WinUtilJob {
        param([string]$Status, [int]$Percent, [string]$State, [string]$Overlay, [switch]$Hide)
        $null = $Status, $Percent, $State, $Overlay, $Hide
    }
    function Test-WinUtilUIAlive { return $false }
    function Update-WinUtilRemoteUIStatus { }
    function Install-WinUtilWinget { }
}

Describe "WinUtil Remote pairing token lifecycle" {
    BeforeEach {
        $script:sync = [Hashtable]::Synchronized(@{
            version = "26.12.13"
            configs = @{
                applications = [pscustomobject]@{
                    WPFInstall7zip = [pscustomobject]@{
                        content     = "7-Zip"
                        category    = "Utilities"
                        description = "File archiver"
                        winget      = "7zip.7zip"
                        choco       = "7zip"
                        link        = "https://www.7-zip.org/"
                    }
                }
                applicationsHashtable = @{
                    WPFInstall7zip = [pscustomobject]@{
                        content = "7-Zip"
                        winget  = "7zip.7zip"
                        choco   = "7zip"
                    }
                }
                tweaks = [pscustomobject]@{
                    WPFTweaksTelemetry = [pscustomobject]@{
                        Content     = "Disable Telemetry"
                        category    = "Essential Tweaks"
                        Description = "Disables telemetry"
                        registry    = @(@{ Path = "HKLM:\Test"; Name = "A" })
                    }
                    WPFTweaksRemoveEdge = [pscustomobject]@{
                        Content     = "Remove Microsoft Edge"
                        category    = "z__Advanced Tweaks - CAUTION"
                        Description = "Removes Edge"
                        InvokeScript = @("echo test")
                    }
                    WPFchangedns = [pscustomobject]@{
                        Content  = "DNS"
                        category = "z__Advanced Tweaks - CAUTION"
                        Type     = "Combobox"
                    }
                }
                feature = [pscustomobject]@{
                    WPFFeaturesdotnet = [pscustomobject]@{
                        Content     = ".NET Framework"
                        category    = "Features"
                        Description = "Enables .NET"
                    }
                    WPFFeatureInstall = [pscustomobject]@{
                        Content  = "Install Features"
                        category = "Features"
                        Type     = "Button"
                    }
                }
                icons = [pscustomobject]@{
                    "7zip" = "AAAA"
                }
            }
        })
        $null = Initialize-WinUtilRemoteState -Port 48720 -DryRun
        $script:sync.Remote.BaseUrls = @("http://192.168.1.42:48720")
    }

    AfterEach {
        Remove-Variable -Name sync -Scope Script -ErrorAction SilentlyContinue
    }

    It "issues a Bearer session once and rejects reuse of a consumed pairing token" {
        $tokenInfo = New-WinUtilRemotePairToken
        $body = @{ pairToken = $tokenInfo.PairToken; deviceName = "Pixel 9 Pro"; clientVersion = "1.0.0" } | ConvertTo-Json

        $first = Invoke-WinUtilRemotePairHandler -RawBody $body
        $first.StatusCode | Should -Be 200
        $first.Body.sessionId | Should -Match '^sess_[0-9a-f]{8}$'
        $first.Body.sessionToken | Should -Match '^st_[0-9a-f]{48}$'
        $first.Body.host.dryRun | Should -BeTrue

        $second = Invoke-WinUtilRemotePairHandler -RawBody $body
        $second.StatusCode | Should -Be 410
        $second.ErrorCode | Should -Be "PAIR_TOKEN_EXPIRED"
    }

    It "rejects expired pairing tokens with 410 PAIR_TOKEN_EXPIRED" {
        $tokenInfo = New-WinUtilRemotePairToken
        $script:sync.Remote.PairTokenExpiresAt = [DateTime]::UtcNow.AddSeconds(-5)
        $body = @{ pairToken = $tokenInfo.PairToken; deviceName = "Pixel 9 Pro" } | ConvertTo-Json

        $res = Invoke-WinUtilRemotePairHandler -RawBody $body
        $res.StatusCode | Should -Be 410
        $res.ErrorCode | Should -Be "PAIR_TOKEN_EXPIRED"
    }

    It "revokes the previous session and emits session_revoked when a new device pairs" {
        $t1 = New-WinUtilRemotePairToken
        $r1 = Invoke-WinUtilRemotePairHandler -RawBody (@{ pairToken = $t1.PairToken; deviceName = "Phone 1" } | ConvertTo-Json)
        $r1.StatusCode | Should -Be 200
        $oldToken = $r1.Body.sessionToken

        $t2 = New-WinUtilRemotePairToken
        $r2 = Invoke-WinUtilRemotePairHandler -RawBody (@{ pairToken = $t2.PairToken; deviceName = "Phone 2" } | ConvertTo-Json)
        $r2.StatusCode | Should -Be 200

        Test-WinUtilRemoteConstantTimeEqual -Expected $script:sync.Remote.SessionToken -Provided $oldToken | Should -BeFalse
        Test-WinUtilRemoteConstantTimeEqual -Expected $script:sync.Remote.SessionToken -Provided $r2.Body.sessionToken | Should -BeTrue
        @($script:sync.Remote.EventBuffer | Where-Object { $_.Event -eq "session_revoked" }).Count | Should -Be 1
    }

    It "rate-limits repeated failed pairing attempts with 429 TOO_MANY_ATTEMPTS" {
        $null = New-WinUtilRemotePairToken
        $badBody = @{ pairToken = "pt_00000000000000000000000000000000" } | ConvertTo-Json

        for ($i = 0; $i -lt 5; $i++) {
            $attempt = Invoke-WinUtilRemotePairHandler -RawBody $badBody
            $attempt.StatusCode | Should -Be 410
        }

        $rateLimited = Invoke-WinUtilRemotePairHandler -RawBody $badBody
        $rateLimited.StatusCode | Should -Be 429
        $rateLimited.ErrorCode | Should -Be "TOO_MANY_ATTEMPTS"
    }
}

Describe "WinUtil Remote allowlist validation and approval gating" {
    BeforeEach {
        $script:sync = [Hashtable]::Synchronized(@{
            version = "26.12.13"
            configs = @{
                applications = [pscustomobject]@{
                    WPFInstall7zip = [pscustomobject]@{ content = "7-Zip"; category = "Utilities"; winget = "7zip.7zip" }
                }
                applicationsHashtable = @{
                    WPFInstall7zip = [pscustomobject]@{ content = "7-Zip"; winget = "7zip.7zip" }
                }
                tweaks = [pscustomobject]@{
                    WPFTweaksTelemetry = [pscustomobject]@{ Content = "Disable Telemetry"; category = "Essential Tweaks"; registry = @(@{ Path = "HKLM:\Test" }) }
                    WPFTweaksRemoveEdge = [pscustomobject]@{ Content = "Remove Edge"; category = "z__Advanced Tweaks - CAUTION"; InvokeScript = @("echo") }
                    WPFchangedns = [pscustomobject]@{ Content = "DNS"; category = "z__Advanced Tweaks - CAUTION"; Type = "Combobox" }
                }
                feature = [pscustomobject]@{
                    WPFFeaturesdotnet = [pscustomobject]@{ Content = ".NET Framework"; category = "Features" }
                    WPFFeatureInstall = [pscustomobject]@{ Content = "Install Features"; category = "Features"; Type = "Button" }
                }
                icons = [pscustomobject]@{ "7zip" = "AAAA" }
            }
        })
        $null = Initialize-WinUtilRemoteState -Port 48720 -DryRun
    }

    AfterEach {
        Remove-Variable -Name sync -Scope Script -ErrorAction SilentlyContinue
    }

    It "rejects unknown keys and arbitrary command strings with 400 INVALID_KEY" {
        $badApp = Invoke-WinUtilRemoteActionHandler -RawBody (@{ type = "install"; keys = @("WPFInstallFakeApp", "Start-Process calc") } | ConvertTo-Json)
        $badApp.StatusCode | Should -Be 400
        $badApp.ErrorCode | Should -Be "INVALID_KEY"
        $badApp.Details.invalidKeys | Should -Contain "WPFInstallFakeApp"
        $badApp.Details.invalidKeys | Should -Contain "Start-Process calc"

        $badTweak = Invoke-WinUtilRemoteActionHandler -RawBody (@{ type = "apply_tweaks"; keys = @("WPFchangedns") } | ConvertTo-Json)
        $badTweak.StatusCode | Should -Be 400
        $badTweak.ErrorCode | Should -Be "INVALID_KEY"

        $badFeature = Invoke-WinUtilRemoteActionHandler -RawBody (@{ type = "apply_features"; keys = @("WPFFeatureInstall") } | ConvertTo-Json)
        $badFeature.StatusCode | Should -Be 400
        $badFeature.ErrorCode | Should -Be "INVALID_KEY"

        $badUpdate = Invoke-WinUtilRemoteActionHandler -RawBody (@{ type = "set_updates"; keys = @("WPFUpdatesInvalid") } | ConvertTo-Json)
        $badUpdate.StatusCode | Should -Be 400
        $badUpdate.ErrorCode | Should -Be "INVALID_KEY"
    }

    It "rejects unsupported action types with 400 BAD_REQUEST" {
        $res = Invoke-WinUtilRemoteActionHandler -RawBody (@{ type = "exec_powershell"; keys = @("whoami") } | ConvertTo-Json)
        $res.StatusCode | Should -Be 400
        $res.ErrorCode | Should -Be "BAD_REQUEST"
    }

    It "queues non-caution jobs immediately and gates caution tweaks behind approval" {
        $queued = Invoke-WinUtilRemoteActionHandler -RawBody (@{ type = "install"; keys = @("WPFInstall7zip") } | ConvertTo-Json)
        $queued.StatusCode | Should -Be 202
        $queued.Body.job.status | Should -Be "queued"
        $queued.Body.job.requiresApproval | Should -BeFalse

        $gated = Invoke-WinUtilRemoteActionHandler -RawBody (@{ type = "apply_tweaks"; keys = @("WPFTweaksRemoveEdge") } | ConvertTo-Json)
        $gated.StatusCode | Should -Be 202
        $gated.Body.job.status | Should -Be "awaiting_approval"
        $gated.Body.job.requiresApproval | Should -BeTrue

        $approved = Invoke-WinUtilRemoteActionHandler -RawBody (@{ type = "approve_job"; jobId = $gated.Body.job.jobId } | ConvertTo-Json)
        $approved.StatusCode | Should -Be 200
        $approved.Body.job.status | Should -Be "queued"

        $conflict = Invoke-WinUtilRemoteActionHandler -RawBody (@{ type = "reject_job"; jobId = $gated.Body.job.jobId } | ConvertTo-Json)
        $conflict.StatusCode | Should -Be 409
        $conflict.ErrorCode | Should -Be "CONFLICT"
    }

    It "gates WPFUpdatesdisable behind approval and allows rejection" {
        $gated = Invoke-WinUtilRemoteActionHandler -RawBody (@{ type = "set_updates"; keys = @("WPFUpdatesdisable") } | ConvertTo-Json)
        $gated.StatusCode | Should -Be 202
        $gated.Body.job.status | Should -Be "awaiting_approval"

        $rejected = Invoke-WinUtilRemoteActionHandler -RawBody (@{ type = "reject_job"; jobId = $gated.Body.job.jobId } | ConvertTo-Json)
        $rejected.StatusCode | Should -Be 200
        $rejected.Body.job.status | Should -Be "rejected"
    }

    It "maps config catalog keys and honors includeIcons=false" {
        $withIcons = Get-WinUtilRemoteConfigPayload -IncludeIcons $true
        $withIcons.catalog.applications[0].key | Should -Be "WPFInstall7zip"
        $withIcons.catalog.applications[0].iconKey | Should -Be "7zip"
        $withIcons.icons["7zip"] | Should -Be "AAAA"

        $noIcons = Get-WinUtilRemoteConfigPayload -IncludeIcons $false
        $noIcons.icons.Count | Should -Be 0
    }
}

Describe "WinUtil Remote SSE replay, log batching, QR, and DryRun" {
    BeforeEach {
        $script:sync = [Hashtable]::Synchronized(@{
            version = "26.12.13"
            configs = @{
                applicationsHashtable = @{
                    WPFInstall7zip = [pscustomobject]@{ content = "7-Zip"; winget = "7zip.7zip" }
                }
                feature = [pscustomobject]@{
                    WPFFeaturesdotnet = [pscustomobject]@{ Content = ".NET Framework"; category = "Features" }
                }
            }
        })
        $null = Initialize-WinUtilRemoteState -Port 48720 -DryRun
        $script:sync.Remote.BaseUrls = @("http://192.168.1.42:48720")
    }

    AfterEach {
        Remove-Variable -Name sync -Scope Script -ErrorAction SilentlyContinue
    }

    It "caps the SSE ring buffer at 500 events and replays events after Last-Event-ID" {
        for ($i = 1; $i -le 510; $i++) {
            $null = Publish-WinUtilRemoteEvent -EventName "job_progress" -Data @{ seq = $i }
        }

        $script:sync.Remote.EventBuffer.Count | Should -Be 500
        $script:sync.Remote.EventBuffer[0].Id | Should -Be 11

        $missed = Get-WinUtilRemoteSseReplayBuffer -LastEventId 507
        $missed.Count | Should -Be 3
        $missed[0].Id | Should -Be 508
        $missed[2].Id | Should -Be 510
    }

    It "batches log lines into log_chunk SSE events" {
        Add-WinUtilRemoteLogLine -JobId "job_0001" -Stream "stdout" -Line "Line 1"
        Add-WinUtilRemoteLogLine -JobId "job_0001" -Stream "stdout" -Line "Line 2"
        Send-WinUtilRemoteLogBatch -JobId "job_0001" -Force

        $chunks = @($script:sync.Remote.EventBuffer | Where-Object { $_.Event -eq "log_chunk" })
        $chunks.Count | Should -Be 1
        $data = $chunks[0].DataJson | ConvertFrom-Json
        $data.jobId | Should -Be "job_0001"
        $data.lines.Count | Should -Be 2
    }

    It "generates valid QR JSON payload and QR matrix" {
        $json = Get-WinUtilRemoteQrPayload
        $obj = $json | ConvertFrom-Json
        $obj.v | Should -Be 1
        $obj.pairToken | Should -Match '^pt_[0-9a-f]{32}$'
        $obj.baseUrls[0] | Should -Be "http://192.168.1.42:48720"

        $qr = New-WinUtilQrMatrix -Text $json
        $qr.Size | Should -Be (($qr.Version * 4) + 17)
        # Top-left finder center and corners must be dark
        $qr.Matrix[0][0] | Should -BeTrue
        $qr.Matrix[3][3] | Should -BeTrue
        $qr.Matrix[6][6] | Should -BeTrue
        # Top-left separator at (7, 0..7) must be light
        $qr.Matrix[7][0] | Should -BeFalse
        # Dark module at (size - 8, 8) must always be dark
        $qr.Matrix[$qr.Size - 8][8] | Should -BeTrue

        # Verify both ISO 18004 format information copies match the expected EC-L + mask bits
        foreach ($sample in @("Hello", $json, ("A" * 250))) {
            $m = New-WinUtilQrMatrix -Text $sample
            $data = (1 -shl 3) -bor $m.MaskPattern
            $rem = $data
            for ($i = 0; $i -lt 10; $i++) {
                $rem = ($rem -shl 1) -bxor ((($rem -shr 9) -band 1) * 0x537)
            }
            $expectedFmt = (($data -shl 10) -bor $rem) -bxor 0x5412

            $copy1 = 0
            $copy2 = 0
            $c1Coords = @(
                @(0,8), @(1,8), @(2,8), @(3,8), @(4,8), @(5,8), @(7,8), @(8,8),
                @(8,7), @(8,5), @(8,4), @(8,3), @(8,2), @(8,1), @(8,0)
            )
            for ($bitIdx = 0; $bitIdx -lt 15; $bitIdx++) {
                $r1, $c1 = $c1Coords[$bitIdx]
                if ($m.Matrix[$r1][$c1]) { $copy1 = $copy1 -bor (1 -shl $bitIdx) }

                if ($bitIdx -lt 8) {
                    $r2 = 8
                    $c2 = $m.Size - 1 - $bitIdx
                } else {
                    $r2 = $m.Size - 15 + $bitIdx
                    $c2 = 8
                }
                if ($m.Matrix[$r2][$c2]) { $copy2 = $copy2 -bor (1 -shl $bitIdx) }
            }

            $copy1 | Should -Be $expectedFmt
            $copy2 | Should -Be $expectedFmt
        }
    }

    It "simulates feature job in DryRun mode with rebootRequired" {
        $job = [pscustomobject]@{
            jobId           = "job_0001"
            type            = "apply_features"
            keys            = @("WPFFeaturesdotnet")
            completed       = 0
            total           = 1
            currentItem     = $null
            cancelRequested = $false
        }
        $outcome = Invoke-WinUtilRemoteDryRunJob -Job $job
        $outcome.Status | Should -Be "completed"
        $outcome.Succeeded | Should -Contain "WPFFeaturesdotnet"
        $outcome.RebootRequired | Should -BeTrue
    }

    It "parses winget upgrade and choco outdated outputs cleanly" {
        $wingetSample = @(
            "Name                                Id                            Version         Available       Source",
            "--------------------------------------------------------------------------------------------------------",
            "Antigravity 2.39.0                  Google.Antigravity            2.39.0          2.40.0          winget",
            "Microsoft Visual Studio Code (User) Microsoft.VisualStudioCode    1.149.0         1.149.1         winget",
            "2 upgrades available."
        )
        $parsed = ConvertFrom-WinUtilWingetUpgradeOutput -Lines $wingetSample
        $parsed.Count | Should -Be 2
        $parsed[0].id | Should -Be "Google.Antigravity"
        $parsed[0].name | Should -Be "Antigravity 2.39.0"
        $parsed[0].currentVersion | Should -Be "2.39.0"
        $parsed[0].availableVersion | Should -Be "2.40.0"
        $parsed[1].id | Should -Be "Microsoft.VisualStudioCode"

        $chocoSample = @("git|2.46.0|2.47.0|false", "pinnedpkg|1.0|2.0|true")
        $chocoParsed = @(ConvertFrom-WinUtilChocoOutdatedOutput -Lines $chocoSample)
        $chocoParsed.Count | Should -Be 1
        $chocoParsed[0].id | Should -Be "git"

        (ConvertFrom-WinUtilByteToken -Value 27.0 -Unit "MB") | Should -Be ([long](27.0 * 1MB))
        (ConvertFrom-WinUtilByteToken -Value 1.5 -Unit "GB") | Should -Be ([long](1.5 * 1GB))

        Initialize-WinUtilConPtyType | Should -BeTrue
        $vtScreen = [WinUtilConPtyScreen]::new()
        try {
            $esc = [string][char]0x1B
            $bell = [string][char]0x07
            $vtScreen.Feed("${esc}[2J${esc}[1;1HDownloading https://example.com/app.exe`r`n")
            $vtScreen.Feed("${esc}[2;1H  27.0 MB / 415 MB${esc}]9;4;1;6${bell}")
            $lines = @($vtScreen.GetScreenLines())
            ($lines -join "`n") | Should -Match '27\.0 MB / 415 MB'
            $vtScreen.OscState | Should -Be 1
            $vtScreen.OscPercent | Should -Be 6
        } finally {
            $vtScreen.Dispose()
        }
    }

    It "accepts upgrade_all with bulk or package IDs, exposes GET /api/app-updates, and streams per-app progress" {
        Mock Get-WinUtilAvailableAppUpdates {
            return @(
                [pscustomobject]@{ id = "Google.Antigravity"; name = "Antigravity 2.39.0"; currentVersion = "2.39.0"; availableVersion = "2.40.0"; source = "winget"; manager = "winget" },
                [pscustomobject]@{ id = "Ventoy.Ventoy"; name = "Ventoy"; currentVersion = "1.1.17"; availableVersion = "1.1.18"; source = "winget"; manager = "winget" }
            )
        }

        $availPayload = Get-WinUtilRemoteAppUpdatesPayload
        $availPayload.updates.Count | Should -Be 2
        $availPayload.updates[0].id | Should -Be "Google.Antigravity"

        $acceptedAll = Invoke-WinUtilRemoteActionHandler -RawBody (@{ type = "upgrade_all"; keys = @() } | ConvertTo-Json)
        $acceptedAll.StatusCode | Should -Be 202
        $acceptedAll.Body.job.type | Should -Be "upgrade_all"
        $acceptedAll.Body.job.keys | Should -Contain "WPFInstallUpgrade"

        $acceptedTargeted = Invoke-WinUtilRemoteActionHandler -RawBody (@{ type = "upgrade_all"; keys = @("Google.Antigravity", "Ventoy.Ventoy") } | ConvertTo-Json)
        $acceptedTargeted.StatusCode | Should -Be 202
        $acceptedTargeted.Body.job.keys.Count | Should -Be 2

        $rejected = Invoke-WinUtilRemoteActionHandler -RawBody (@{ type = "upgrade_all"; keys = @("BadKey") } | ConvertTo-Json)
        $rejected.StatusCode | Should -Be 400
        $rejected.ErrorCode | Should -Be "INVALID_KEY"

        $job = [pscustomobject]@{
            jobId           = $acceptedAll.Body.job.jobId
            type            = "upgrade_all"
            keys            = @("WPFInstallUpgrade")
            completed       = 0
            total           = 1
            currentItem     = $null
            cancelRequested = $false
        }
        $outcome = Invoke-WinUtilRemoteDryRunJob -Job $job
        $outcome.Status | Should -Be "completed"
        $outcome.Succeeded | Should -Contain "Google.Antigravity"
        $outcome.Succeeded | Should -Contain "Ventoy.Ventoy"
        $job.total | Should -Be 2
        @($script:sync.Remote.EventBuffer | Where-Object { $_.Event -eq "job_progress" }).Count | Should -BeGreaterOrEqual 4
    }

    It "mirrors desktop-started jobs and progress to SSE events when Remote is running" {
        $script:sync.Remote.Running = $true
        $jobId = Register-WinUtilRemoteDesktopJob -Name "Upgrade all Applications" -Description "Upgrading" -Parameters @{ ManagerPreference = "Winget" }
        $jobId | Should -Match '^job_\d+$'
        $script:sync.Remote.ActiveJobId | Should -Be $jobId
        $script:sync.Remote.ActiveJobSource | Should -Be "desktop"

        Update-WinUtilRemoteDesktopProgress -JobId $jobId -Status "Upgrading packages" -Percent 50
        Add-WinUtilRemoteLogLine -JobId $jobId -Stream "stdout" -Line "[Install] Upgrading all WinGet packages."
        Complete-WinUtilRemoteDesktopJob -JobId $jobId -Status "completed" -DurationMs 250

        $script:sync.Remote.ActiveJobId | Should -BeNullOrEmpty
        $events = @($script:sync.Remote.EventBuffer | ForEach-Object { $_.Event })
        $events | Should -Contain "job_queued"
        $events | Should -Contain "job_started"
        $events | Should -Contain "job_progress"
        $events | Should -Contain "log_chunk"
        $events | Should -Contain "job_completed"
    }

    It "preserves skipped and failure item details for remote upgrade_all and desktop item outcomes" {
        Mock Install-WinUtilWinget { }
        Mock Resolve-WinUtilRemoteUpgradeTargets {
            return @(
                [pscustomobject]@{ id = "pnpm.pnpm"; name = "pnpm"; currentVersion = "12.26.0"; availableVersion = "12.29.0"; source = "winget"; manager = "winget" },
                [pscustomobject]@{ id = "T3Tools.T3Code"; name = "T3 Code"; currentVersion = "0.1.15"; availableVersion = "0.1.16"; source = "winget"; manager = "winget" }
            )
        }
        Mock Invoke-WinUtilWingetUpgradeLive {
            param($PackageId)
            if ($PackageId -eq "pnpm.pnpm") {
                return [pscustomobject]@{ Package = $PackageId; Manager = "winget"; Action = "Upgrade"; ExitCode = -1978335107; Outcome = "Skipped"; Detail = "user-scoped installation cannot be modified from elevated session" }
            }
            return [pscustomobject]@{ Package = $PackageId; Manager = "winget"; Action = "Upgrade"; ExitCode = 1; Outcome = "Failed"; Detail = "WinGet exit 0x00000001 (Download hash mismatch)" }
        }

        $job = [pscustomobject]@{
            jobId           = "job_0099"
            type            = "upgrade_all"
            keys            = @("pnpm.pnpm", "T3Tools.T3Code")
            status          = "running"
            requiresApproval = $false
            completed       = 0
            total           = 2
            currentItem     = $null
            itemStatuses    = [ordered]@{}
            itemDetails     = [ordered]@{}
            skipped         = @()
            errorMessage    = $null
            cancelRequested = $false
        }

        $outcome = Invoke-WinUtilRemoteRealJob -Job $job
        $outcome.Skipped | Should -Contain "pnpm.pnpm"
        $outcome.Failed | Should -Contain "T3Tools.T3Code"
        $outcome.ItemStatuses["pnpm.pnpm"] | Should -Be "Skipped"
        $outcome.ItemDetails["pnpm.pnpm"] | Should -Be "user-scoped installation cannot be modified from elevated session"
        $outcome.ItemDetails["T3Tools.T3Code"] | Should -Match 'Download hash mismatch'
        $outcome.ErrorMessage | Should -Match 'user-scoped installation cannot be modified from elevated session'

        $dto = ConvertTo-WinUtilRemoteJobDto -Job $job
        $dto.itemDetails["pnpm.pnpm"] | Should -Be "user-scoped installation cannot be modified from elevated session"
        $dto.skipped | Should -Contain "pnpm.pnpm"
    }
}
