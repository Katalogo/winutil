function Update-WinUtilRemoteUIStatus {
    <#
        .SYNOPSIS
            Updates the header Mobile Remote status dot and tooltip on the WPF UI thread.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    param()
    if (-not (Test-WinUtilUIAlive)) {
        return
    }

    $remote = $sync.Remote
    if ($null -eq $remote) {
        return
    }

    $running = [bool]$remote.Running
    $pairedDevice = $remote.PairedDeviceName
    $dryRun = [bool]$remote.DryRun

    Invoke-WPFUIThread -Async -Parameters @{
        Running      = $running
        PairedDevice = $pairedDevice
        DryRun       = $dryRun
    } -ScriptBlock {
        param($Running, $PairedDevice, $DryRun)

        if ($null -eq $sync.WPFMobileRemoteStatusDot) {
            return
        }

        $resourceKey = if (-not $Running) {
            "ToggleButtonOffColor"
        } elseif (-not [string]::IsNullOrWhiteSpace($PairedDevice)) {
            "ProgressBarForegroundColor"
        } else {
            "ToggleButtonOnColor"
        }

        $sync.WPFMobileRemoteStatusDot.SetResourceReference([System.Windows.Shapes.Shape]::FillProperty, $resourceKey)

        if ($null -ne $sync.WPFMobileRemoteButton) {
            $modeSuffix = if ($DryRun) { " (Dry-Run)" } else { "" }
            $sync.WPFMobileRemoteButton.ToolTip = if (-not $Running) {
                "Mobile Remote (Off) - Click to start and pair"
            } elseif (-not [string]::IsNullOrWhiteSpace($PairedDevice)) {
                "Mobile Remote Connected: $PairedDevice$modeSuffix"
            } else {
                "Mobile Remote Listening$modeSuffix - Waiting for pairing"
            }
        }
    }
}

function Invoke-WPFMobileRemote {
    <#
        .SYNOPSIS
            Starts the WinUtil Remote server (if not running) and opens the QR pairing modal.
    #>
    $remote = Initialize-WinUtilRemoteState
    if (-not $remote.Running) {
        try {
            $null = Start-WinUtilRemoteServer
        } catch {
            Write-WinUtilErrorRecord -ErrorRecord $_ -Component "Remote" -Context "Starting remote host server"
            Show-WinUtilMessage -Message "Unable to start WinUtil Remote server: $($_.Exception.Message)" -Title "Mobile Remote" -Button "OK" -Icon "Error" | Out-Null
            return
        }
    }

    Update-WinUtilRemoteUIStatus
    Show-WinUtilRemoteModal
}

function Show-WinUtilRemoteModal {
    <#
        .SYNOPSIS
            Displays a lightweight WPF modal with a locally rendered QR code, 5-min countdown, and session controls.
    #>
    $remote = Initialize-WinUtilRemoteState

    if ($null -ne $remote.ModalWindow) {
        try {
            $remote.ModalWindow.Activate() | Out-Null
            return
        } catch {
            $remote.ModalWindow = $null
        }
    }

    $res = $sync.Form.Resources
    $dialog = New-Object Windows.Window
    $dialog.Title = "WinUtil Mobile Remote"
    $dialog.Width = 440
    $dialog.SizeToContent = [Windows.SizeToContent]::Height
    $dialog.WindowStyle = [Windows.WindowStyle]::None
    $dialog.ResizeMode = [Windows.ResizeMode]::NoResize
    $dialog.WindowStartupLocation = [Windows.WindowStartupLocation]::CenterOwner
    if ($null -ne $sync.Form) {
        $dialog.Owner = $sync.Form
    }
    $dialog.Foreground = $res.MainForegroundColor
    $dialog.Background = $res.MainBackgroundColor
    $dialog.FontFamily = $res.FontFamily
    $dialog.FontSize = $res.CustomDialogFontSize

    $border = New-Object Windows.Controls.Border
    $border.BorderBrush = $res.BorderColor
    $border.BorderThickness = New-Object Windows.Thickness(1)
    $border.CornerRadius = New-Object Windows.CornerRadius(10)
    $border.Padding = New-Object Windows.Thickness(16)
    $dialog.Content = $border

    $root = New-Object Windows.Controls.StackPanel
    $border.Child = $root

    # Header row
    $headerGrid = New-Object Windows.Controls.Grid
    $headerGrid.Margin = New-Object Windows.Thickness(0, 0, 0, 10)
    $titleStack = New-Object Windows.Controls.StackPanel
    $titleStack.Orientation = [Windows.Controls.Orientation]::Horizontal
    $titleStack.VerticalAlignment = [Windows.VerticalAlignment]::Center
    $titleStack.Children.Add((Invoke-WinUtilAssets -Type "logo" -Size 24)) | Out-Null

    $titleText = New-Object Windows.Controls.TextBlock
    $titleText.Text = if ($remote.DryRun) { "Mobile Remote (Dry-Run)" } else { "Mobile Remote" }
    $titleText.FontSize = 16
    $titleText.FontWeight = [Windows.FontWeights]::Bold
    $titleText.Foreground = $res.MainForegroundColor
    $titleText.VerticalAlignment = [Windows.VerticalAlignment]::Center
    $titleText.Margin = New-Object Windows.Thickness(8, 0, 0, 0)
    $titleStack.Children.Add($titleText) | Out-Null
    $headerGrid.Children.Add($titleStack) | Out-Null

    $closeX = New-Object Windows.Controls.Button
    $closeX.Content = [string][char]0xE8BB
    $closeX.FontFamily = "Segoe MDL2 Assets"
    $closeX.FontSize = 12
    $closeX.Width = 28
    $closeX.Height = 28
    $closeX.HorizontalAlignment = [Windows.HorizontalAlignment]::Right
    $closeX.Background = [Windows.Media.Brushes]::Transparent
    $closeX.BorderThickness = New-Object Windows.Thickness(0)
    $closeX.Foreground = $res.MainForegroundColor
    $closeX.Cursor = [Windows.Input.Cursors]::Hand
    $closeX.Add_Click({ $dialog.Close() })
    $headerGrid.Children.Add($closeX) | Out-Null
    $root.Children.Add($headerGrid) | Out-Null

    # Connection status badge
    $statusBadge = New-Object Windows.Controls.Border
    $statusBadge.CornerRadius = New-Object Windows.CornerRadius(6)
    $statusBadge.Padding = New-Object Windows.Thickness(10, 6, 10, 6)
    $statusBadge.Margin = New-Object Windows.Thickness(0, 0, 0, 12)
    $statusBadge.BorderBrush = $res.BorderColor
    $statusBadge.BorderThickness = New-Object Windows.Thickness(1)
    $statusBadge.Background = $res.SurfaceBackgroundColor

    $statusText = New-Object Windows.Controls.TextBlock
    $statusText.FontSize = 12
    $statusText.FontWeight = [Windows.FontWeights]::SemiBold
    $statusText.TextWrapping = [Windows.TextWrapping]::Wrap
    $statusBadge.Child = $statusText
    $root.Children.Add($statusBadge) | Out-Null

    # QR code plate (white background for reliable camera scanning regardless of theme)
    $qrBorder = New-Object Windows.Controls.Border
    $qrBorder.Background = [Windows.Media.Brushes]::White
    $qrBorder.CornerRadius = New-Object Windows.CornerRadius(8)
    $qrBorder.Padding = New-Object Windows.Thickness(10)
    $qrBorder.HorizontalAlignment = [Windows.HorizontalAlignment]::Center
    $qrBorder.Margin = New-Object Windows.Thickness(0, 0, 0, 10)

    $qrImage = New-Object Windows.Controls.Image
    $qrImage.Width = 285
    $qrImage.Height = 285
    $qrImage.Stretch = [Windows.Media.Stretch]::Uniform
    [Windows.Media.RenderOptions]::SetBitmapScalingMode($qrImage, [Windows.Media.BitmapScalingMode]::NearestNeighbor)
    $qrBorder.Child = $qrImage
    $root.Children.Add($qrBorder) | Out-Null

    # Countdown label
    $countdownText = New-Object Windows.Controls.TextBlock
    $countdownText.HorizontalAlignment = [Windows.HorizontalAlignment]::Center
    $countdownText.FontWeight = [Windows.FontWeights]::SemiBold
    $countdownText.FontSize = 13
    $countdownText.Margin = New-Object Windows.Thickness(0, 0, 0, 6)
    $root.Children.Add($countdownText) | Out-Null

    # Endpoints label
    $urlsText = New-Object Windows.Controls.TextBlock
    $urlsText.Text = "Listening: $(($remote.BaseUrls) -join ', ')"
    $urlsText.FontSize = 11
    $urlsText.Opacity = 0.85
    $urlsText.TextWrapping = [Windows.TextWrapping]::Wrap
    $urlsText.HorizontalAlignment = [Windows.HorizontalAlignment]::Center
    $urlsText.TextAlignment = [Windows.TextAlignment]::Center
    $urlsText.Margin = New-Object Windows.Thickness(0, 0, 0, 10)
    $root.Children.Add($urlsText) | Out-Null

    # Public Wi-Fi profile warning & one-click switch to Private
    $endpointInfo = Get-WinUtilRemoteEndpointInfo -Port $remote.Port
    $publicAliases = @($endpointInfo.PublicLanAliases)
    if ($publicAliases.Count -gt 0) {
        $warnBorder = New-Object Windows.Controls.Border
        $warnBorder.CornerRadius = New-Object Windows.CornerRadius(6)
        $warnBorder.Padding = New-Object Windows.Thickness(10, 8, 10, 8)
        $warnBorder.Margin = New-Object Windows.Thickness(0, 0, 0, 12)
        $warnBorder.BorderBrush = $res.ProgressBarWarningColor
        $warnBorder.BorderThickness = New-Object Windows.Thickness(1)
        $warnBorder.Background = $res.SurfaceBackgroundColor

        $warnStack = New-Object Windows.Controls.StackPanel
        $warnText = New-Object Windows.Controls.TextBlock
        $warnText.Text = "Adapter '$($publicAliases -join ', ')' is set to Public. Windows Firewall blocks LAN connections on Public networks."
        $warnText.Foreground = $res.ProgressBarWarningColor
        $warnText.FontSize = 11
        $warnText.TextWrapping = [Windows.TextWrapping]::Wrap
        $warnStack.Children.Add($warnText) | Out-Null

        $setPrivateBtn = New-Object Windows.Controls.Button
        $setPrivateBtn.Content = "Set Network to Private"
        $setPrivateBtn.Padding = New-Object Windows.Thickness(10, 4, 10, 4)
        $setPrivateBtn.Margin = New-Object Windows.Thickness(0, 6, 0, 0)
        $setPrivateBtn.HorizontalAlignment = [Windows.HorizontalAlignment]::Left
        $setPrivateBtn.Background = $res.ButtonBackgroundColor
        $setPrivateBtn.Foreground = $res.ButtonForegroundColor
        $setPrivateBtn.BorderBrush = $res.BorderColor
        $setPrivateBtn.Cursor = [Windows.Input.Cursors]::Hand
        $setPrivateBtn.Tag = @{ Aliases = $publicAliases; Border = $warnBorder }
        $setPrivateBtn.Add_Click({
            $info = $this.Tag
            try {
                $switchedAny = $false
                if (Get-Command Get-CimInstance -ErrorAction SilentlyContinue) {
                    $allCimProfiles = @(Get-CimInstance -Namespace "root\StandardCimv2" -ClassName "MSFT_NetConnectionProfile" -ErrorAction Stop)
                    foreach ($alias in $info.Aliases) {
                        $matched = @($allCimProfiles | Where-Object { $_.InterfaceAlias -eq $alias })
                        foreach ($m in $matched) {
                            $m | Set-CimInstance -Property @{ NetworkCategory = [uint32]1 } -ErrorAction Stop
                            $switchedAny = $true
                        }
                    }
                }
                if (-not $switchedAny) {
                    foreach ($alias in $info.Aliases) {
                        Set-NetConnectionProfile -InterfaceAlias $alias -NetworkCategory Private -ErrorAction Stop
                    }
                }
                $info.Border.Visibility = [Windows.Visibility]::Collapsed
                Write-WinUtilLog -Component "Remote" -Message "Switched network adapter(s) [$($info.Aliases -join ', ')] to Private profile."
            } catch {
                Show-WinUtilMessage -Message "Could not switch network profile: $($_.Exception.Message)" -Title "Mobile Remote" -Button "OK" -Icon "Warning" | Out-Null
            }
        })
        $warnStack.Children.Add($setPrivateBtn) | Out-Null
        $warnBorder.Child = $warnStack
        $root.Children.Add($warnBorder) | Out-Null
    }

    # Action buttons row
    $btnRow = New-Object Windows.Controls.StackPanel
    $btnRow.Orientation = [Windows.Controls.Orientation]::Horizontal
    $btnRow.HorizontalAlignment = [Windows.HorizontalAlignment]::Center

    $regenBtn = New-Object Windows.Controls.Button
    $regenBtn.Content = "Regenerate QR"
    $regenBtn.Padding = New-Object Windows.Thickness(12, 6, 12, 6)
    $regenBtn.Margin = New-Object Windows.Thickness(0, 0, 8, 0)
    $regenBtn.Background = $res.ButtonBackgroundColor
    $regenBtn.Foreground = $res.ButtonForegroundColor
    $regenBtn.BorderBrush = $res.BorderColor
    $regenBtn.Cursor = [Windows.Input.Cursors]::Hand

    $stopBtn = New-Object Windows.Controls.Button
    $stopBtn.Content = "Revoke Session / Stop Remote"
    $stopBtn.Padding = New-Object Windows.Thickness(12, 6, 12, 6)
    $stopBtn.Background = $res.ButtonBackgroundColor
    $stopBtn.Foreground = $res.ProgressBarErrorColor
    $stopBtn.BorderBrush = $res.BorderColor
    $stopBtn.Cursor = [Windows.Input.Cursors]::Hand

    $btnRow.Children.Add($regenBtn) | Out-Null
    $btnRow.Children.Add($stopBtn) | Out-Null
    $root.Children.Add($btnRow) | Out-Null

    $refreshQr = {
        $qrPayload = Get-WinUtilRemoteQrPayload
        $qrImage.Source = New-WinUtilQrBitmapSource -Text $qrPayload -ModulePixels 5 -QuietZoneModules 4
    }

    $refreshStatus = {
        $r = $sync.Remote
        if ($null -eq $r -or -not $r.Running) {
            $statusText.Text = "Remote server is stopped."
            $countdownText.Text = ""
            return
        }

        if (-not [string]::IsNullOrWhiteSpace($r.SessionToken)) {
            $dev = if ($r.PairedDeviceName) { $r.PairedDeviceName } else { "Mobile Device" }
            $ver = if ($r.PairedClientVersion) { " (v$($r.PairedClientVersion))" } else { "" }
            $statusText.Text = "Connected: $dev$ver"
            $statusText.Foreground = $res.ProgressBarForegroundColor
        } else {
            $statusText.Text = "Status: Waiting for pairing - scan QR from WinUtil Remote app"
            $statusText.Foreground = $res.MainForegroundColor
        }

        if ($r.PairTokenConsumed) {
            $countdownText.Text = "Pairing token used - click Regenerate QR to pair another device"
            $countdownText.Foreground = $res.MainForegroundColor
        } elseif ($null -ne $r.PairTokenExpiresAt) {
            $remaining = $r.PairTokenExpiresAt - [DateTime]::UtcNow
            if ($remaining.TotalSeconds -le 0) {
                $countdownText.Text = "QR token expired - click Regenerate QR"
                $countdownText.Foreground = $res.ProgressBarErrorColor
            } else {
                $mins = [int][Math]::Floor($remaining.TotalMinutes)
                $secs = [int]$remaining.Seconds
                $countdownText.Text = ("QR token expires in {0:D2}:{1:D2}" -f $mins, $secs)
                $countdownText.Foreground = $res.MainForegroundColor
            }
        }
    }

    & $refreshQr
    & $refreshStatus

    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromSeconds(1)
    $timer.Add_Tick($refreshStatus)
    $timer.Start()

    $regenBtn.Add_Click({
        $null = New-WinUtilRemotePairToken
        & $refreshQr
        & $refreshStatus
    })

    $stopBtn.Add_Click({
        $timer.Stop()
        Stop-WinUtilRemoteServer -NoWait
        $dialog.Close()
    })

    $dialog.Add_KeyDown({
        if ($_.Key -eq "Escape") {
            $dialog.Close()
        }
    })

    $dialog.Add_Closed({
        $timer.Stop()
        if ($null -ne $sync.Remote) {
            $sync.Remote.ModalWindow = $null
        }
    })

    $remote.ModalWindow = $dialog
    $dialog.ShowDialog() | Out-Null
}
