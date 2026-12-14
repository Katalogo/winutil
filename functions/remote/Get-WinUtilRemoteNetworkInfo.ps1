function Test-WinUtilTailscaleIpAddress {
    <#
        .SYNOPSIS
            Returns $true if an IPv4 address falls inside Tailscale's CGNAT range (100.64.0.0/10).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$IpAddress
    )

    $parsed = $null
    if (-not [System.Net.IPAddress]::TryParse($IpAddress, [ref]$parsed)) {
        return $false
    }
    if ($parsed.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
        return $false
    }
    $bytes = $parsed.GetAddressBytes()
    return ($bytes[0] -eq 100 -and $bytes[1] -ge 64 -and $bytes[1] -le 127)
}

function Test-WinUtilPrivateLanIpAddress {
    <#
        .SYNOPSIS
            Returns $true if an IPv4 address is an RFC1918 private LAN address (10/8, 172.16/12, 192.168/16).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$IpAddress
    )

    $parsed = $null
    if (-not [System.Net.IPAddress]::TryParse($IpAddress, [ref]$parsed)) {
        return $false
    }
    if ($parsed.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
        return $false
    }
    $bytes = $parsed.GetAddressBytes()
    if ($bytes[0] -eq 10) { return $true }
    if ($bytes[0] -eq 172 -and $bytes[1] -ge 16 -and $bytes[1] -le 31) { return $true }
    if ($bytes[0] -eq 192 -and $bytes[1] -eq 168) { return $true }
    return $false
}

function Get-WinUtilRemoteEndpointInfo {
    <#
        .SYNOPSIS
            Discovers RFC1918 Private LAN and Tailscale IPv4 base URLs and HttpListener prefixes for WinUtil Remote.
    #>
    param(
        [int]$Port = 48720
    )

    $privateProfileLanUrls = [System.Collections.Generic.List[string]]::new()
    $otherLanUrls = [System.Collections.Generic.List[string]]::new()
    $tailscaleUrls = [System.Collections.Generic.List[string]]::new()
    $prefixes = [System.Collections.Generic.List[string]]::new()
    $publicLanAliases = [System.Collections.Generic.List[string]]::new()

    $prefixes.Add("http://127.0.0.1:$Port/")
    $prefixes.Add("http://localhost:$Port/")

    $profileByAlias = @{}
    $queriedProfiles = $false
    if (Get-Command Get-CimInstance -ErrorAction SilentlyContinue) {
        try {
            $profiles = @(Get-CimInstance -Namespace "root\StandardCimv2" -ClassName "MSFT_NetConnectionProfile" -ErrorAction Stop)
            foreach ($netProfile in $profiles) {
                if (-not [string]::IsNullOrWhiteSpace($netProfile.InterfaceAlias)) {
                    $rawCategory = [string]$netProfile.NetworkCategory
                    $mappedCategory = switch ($rawCategory) {
                        "0" { "Public" }
                        "1" { "Private" }
                        "2" { "DomainAuthenticated" }
                        default { $rawCategory }
                    }
                    $profileByAlias[$netProfile.InterfaceAlias] = $mappedCategory
                }
            }
            $queriedProfiles = $true
        } catch {
            Write-WinUtilLog -Level "WARN" -Component "Remote" -Message "Could not query CIM network profiles: $($_.Exception.Message)"
        }
    }
    if (-not $queriedProfiles -and (Get-Command Get-NetConnectionProfile -ErrorAction SilentlyContinue)) {
        try {
            $profiles = @(Get-NetConnectionProfile -ErrorAction Stop)
            foreach ($netProfile in $profiles) {
                if (-not [string]::IsNullOrWhiteSpace($netProfile.InterfaceAlias)) {
                    $profileByAlias[$netProfile.InterfaceAlias] = [string]$netProfile.NetworkCategory
                }
            }
        } catch {
            Write-WinUtilLog -Level "WARN" -Component "Remote" -Message "Could not query network profiles: $($_.Exception.Message)"
        }
    }

    try {
        $interfaces = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()
        foreach ($nic in $interfaces) {
            if ($nic.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) {
                continue
            }
            if ($nic.NetworkInterfaceType -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Loopback) {
                continue
            }

            $ipProps = $nic.GetIPProperties()
            if ($null -eq $ipProps) { continue }

            $isTailscaleAdapter = ($nic.Name -like "*Tailscale*" -or $nic.Description -like "*Tailscale*")
            $isVirtualSwitch = ($nic.Name -like "vEthernet*" -or $nic.Description -like "*Hyper-V*" -or $nic.Description -like "*WSL*" -or $nic.Description -like "*Virtual*")
            $category = if ($profileByAlias.ContainsKey($nic.Name)) { $profileByAlias[$nic.Name] } else { "" }
            $isPrivateCategory = ($category -in @("Private", "DomainAuthenticated"))

            foreach ($uni in $ipProps.UnicastAddresses) {
                if ($uni.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
                    continue
                }
                $ip = $uni.Address.ToString()
                if ($ip -like "127.*" -or $ip -like "169.254.*") {
                    continue
                }

                $url = "http://${ip}:$Port"
                $prefix = "$url/"

                if ((Test-WinUtilTailscaleIpAddress -IpAddress $ip) -or $isTailscaleAdapter) {
                    if (-not $tailscaleUrls.Contains($url)) { $tailscaleUrls.Add($url) }
                    if (-not $prefixes.Contains($prefix)) { $prefixes.Add($prefix) }
                } elseif (Test-WinUtilPrivateLanIpAddress -IpAddress $ip) {
                    if (-not $prefixes.Contains($prefix)) { $prefixes.Add($prefix) }
                    if ($isPrivateCategory) {
                        if (-not $privateProfileLanUrls.Contains($url)) { $privateProfileLanUrls.Add($url) }
                    } elseif (-not $isVirtualSwitch) {
                        if (-not $otherLanUrls.Contains($url)) { $otherLanUrls.Add($url) }
                        if ($category -eq "Public" -and -not $publicLanAliases.Contains($nic.Name)) {
                            $publicLanAliases.Add($nic.Name)
                        }
                    }
                }
            }
        }
    } catch {
        Write-WinUtilLog -Level "WARN" -Component "Remote" -Message "Could not enumerate network interfaces: $($_.Exception.Message)"
    }

    # Private-profile LAN first, then RFC1918 physical LAN (even if Windows defaulted Wi-Fi to Public), then Tailscale
    $lanUrls = [System.Collections.Generic.List[string]]::new()
    foreach ($u in $privateProfileLanUrls) { if (-not $lanUrls.Contains($u)) { $lanUrls.Add($u) } }
    foreach ($u in $otherLanUrls) { if (-not $lanUrls.Contains($u)) { $lanUrls.Add($u) } }

    $baseUrls = [System.Collections.Generic.List[string]]::new()
    foreach ($u in $lanUrls) { $baseUrls.Add($u) }
    foreach ($u in $tailscaleUrls) { if (-not $baseUrls.Contains($u)) { $baseUrls.Add($u) } }
    if ($baseUrls.Count -eq 0) {
        $baseUrls.Add("http://127.0.0.1:$Port")
    }

    return [pscustomobject]@{
        BaseUrls         = @($baseUrls)
        LanUrls          = @($lanUrls)
        TailscaleUrls    = @($tailscaleUrls)
        Prefixes         = @($prefixes)
        PublicLanAliases = @($publicLanAliases)
    }
}

function Add-WinUtilRemoteFirewallRule {
    <#
        .SYNOPSIS
            Creates a temporary Private-profile inbound TCP firewall rule for WinUtil Remote.
    #>
    param(
        [int]$Port = 48720,
        [string]$RuleName = "WinUtil-Remote-Temp"
    )

    Remove-WinUtilRemoteFirewallRule -RuleName $RuleName

    if (Get-Command New-NetFirewallRule -ErrorAction SilentlyContinue) {
        try {
            New-NetFirewallRule -Name $RuleName -DisplayName $RuleName -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port -Profile Private -Enabled True -ErrorAction Stop | Out-Null
            Write-WinUtilLog -Component "Remote" -Message "Created Private firewall rule '$RuleName' for TCP port $Port."
            return $true
        } catch {
            Write-WinUtilLog -Level "WARN" -Component "Remote" -Message "Could not create firewall rule '$RuleName': $($_.Exception.Message)"
            return $false
        }
    }

    return $false
}

function Remove-WinUtilRemoteFirewallRule {
    <#
        .SYNOPSIS
            Removes the temporary WinUtil Remote firewall rule if present.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$RuleName = "WinUtil-Remote-Temp"
    )

    if (-not $PSCmdlet.ShouldProcess($RuleName, "Remove temporary firewall rule")) {
        return
    }

    if (Get-Command Remove-NetFirewallRule -ErrorAction SilentlyContinue) {
        try {
            $existing = Get-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue
            if ($existing) {
                Remove-NetFirewallRule -Name $RuleName -ErrorAction Stop | Out-Null
                Write-WinUtilLog -Component "Remote" -Message "Removed firewall rule '$RuleName'."
            }
        } catch {
            Write-WinUtilLog -Level "WARN" -Component "Remote" -Message "Could not remove firewall rule '$RuleName': $($_.Exception.Message)"
        }
    }
}
