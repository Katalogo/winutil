function New-WinUtilQrMatrix {
    <#
        .SYNOPSIS
            Generates an ISO/IEC 18004 QR Code matrix (Byte mode, Error Correction Level L, Versions 1-20).

        .DESCRIPTION
            Pure PowerShell implementation with zero external dependencies. Returns a PSCustomObject
            containing Version, Size, MaskPattern, and a jagged boolean array Matrix[row][col]
            where $true represents a dark module.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    param(
        [Parameter(Mandatory)]
        [string]$Text
    )

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)

    # Version table for EC Level L: TotalCodewords, EcPerBlock, G1Blocks, G1Data, G2Blocks, G2Data, AlignmentCenters
    $versionTable = @(
        $null,
        @{ Total = 26;   Ec = 7;  G1B = 1; G1D = 19;  G2B = 0; G2D = 0;   Align = @() },
        @{ Total = 44;   Ec = 10; G1B = 1; G1D = 34;  G2B = 0; G2D = 0;   Align = @(6, 18) },
        @{ Total = 70;   Ec = 15; G1B = 1; G1D = 55;  G2B = 0; G2D = 0;   Align = @(6, 22) },
        @{ Total = 100;  Ec = 20; G1B = 1; G1D = 80;  G2B = 0; G2D = 0;   Align = @(6, 26) },
        @{ Total = 134;  Ec = 26; G1B = 1; G1D = 108; G2B = 0; G2D = 0;   Align = @(6, 30) },
        @{ Total = 172;  Ec = 18; G1B = 2; G1D = 68;  G2B = 0; G2D = 0;   Align = @(6, 34) },
        @{ Total = 196;  Ec = 20; G1B = 2; G1D = 78;  G2B = 0; G2D = 0;   Align = @(6, 22, 38) },
        @{ Total = 242;  Ec = 24; G1B = 2; G1D = 97;  G2B = 0; G2D = 0;   Align = @(6, 24, 42) },
        @{ Total = 292;  Ec = 30; G1B = 2; G1D = 116; G2B = 0; G2D = 0;   Align = @(6, 26, 46) },
        @{ Total = 346;  Ec = 18; G1B = 2; G1D = 68;  G2B = 2; G2D = 69;  Align = @(6, 28, 50) },
        @{ Total = 404;  Ec = 20; G1B = 4; G1D = 81;  G2B = 0; G2D = 0;   Align = @(6, 30, 54) },
        @{ Total = 466;  Ec = 24; G1B = 2; G1D = 92;  G2B = 2; G2D = 93;  Align = @(6, 32, 58) },
        @{ Total = 532;  Ec = 26; G1B = 4; G1D = 107; G2B = 0; G2D = 0;   Align = @(6, 34, 62) },
        @{ Total = 581;  Ec = 30; G1B = 3; G1D = 115; G2B = 1; G2D = 116; Align = @(6, 26, 46, 66) },
        @{ Total = 655;  Ec = 22; G1B = 5; G1D = 87;  G2B = 1; G2D = 88;  Align = @(6, 26, 48, 70) },
        @{ Total = 733;  Ec = 24; G1B = 5; G1D = 98;  G2B = 1; G2D = 99;  Align = @(6, 26, 50, 74) },
        @{ Total = 815;  Ec = 28; G1B = 1; G1D = 107; G2B = 5; G2D = 108; Align = @(6, 30, 54, 78) },
        @{ Total = 901;  Ec = 30; G1B = 5; G1D = 120; G2B = 1; G2D = 121; Align = @(6, 30, 56, 82) },
        @{ Total = 991;  Ec = 28; G1B = 3; G1D = 113; G2B = 4; G2D = 114; Align = @(6, 30, 58, 86) },
        @{ Total = 1085; Ec = 28; G1B = 3; G1D = 107; G2B = 5; G2D = 108; Align = @(6, 34, 62, 90) }
    )

    $selectedVersion = 0
    for ($v = 1; $v -le 20; $v++) {
        $spec = $versionTable[$v]
        $dataCodewords = ($spec.G1B * $spec.G1D) + ($spec.G2B * $spec.G2D)
        $countBits = if ($v -le 9) { 8 } else { 16 }
        $requiredBits = 4 + $countBits + ($bytes.Length * 8)
        if ($requiredBits -le ($dataCodewords * 8)) {
            $selectedVersion = $v
            break
        }
    }

    if ($selectedVersion -eq 0) {
        throw "QR payload is too large ($($bytes.Length) bytes; maximum supported is 858 bytes)."
    }

    $spec = $versionTable[$selectedVersion]
    $totalDataCodewords = ($spec.G1B * $spec.G1D) + ($spec.G2B * $spec.G2D)
    $countBits = if ($selectedVersion -le 9) { 8 } else { 16 }

    # Build bit buffer: Mode (0100) + Length + Data + Terminator + Pad
    $bits = [System.Collections.Generic.List[int]]::new(($totalDataCodewords * 8) + 16)
    $appendBits = {
        param([int]$Value, [int]$BitCount)
        for ($i = $BitCount - 1; $i -ge 0; $i--) {
            $bits.Add((($Value -shr $i) -band 1))
        }
    }

    & $appendBits 4 4
    & $appendBits $bytes.Length $countBits
    foreach ($b in $bytes) {
        & $appendBits ([int]$b) 8
    }

    $capacityBits = $totalDataCodewords * 8
    $terminatorLen = [Math]::Min(4, $capacityBits - $bits.Count)
    for ($i = 0; $i -lt $terminatorLen; $i++) { $bits.Add(0) }
    while (($bits.Count % 8) -ne 0) { $bits.Add(0) }

    $padBytes = @(0xEC, 0x11)
    $padIdx = 0
    while ($bits.Count -lt $capacityBits) {
        & $appendBits $padBytes[$padIdx] 8
        $padIdx = 1 - $padIdx
    }

    $dataBytes = [byte[]]::new($totalDataCodewords)
    for ($i = 0; $i -lt $totalDataCodewords; $i++) {
        $val = 0
        for ($b = 0; $b -lt 8; $b++) {
            $val = ($val -shl 1) -bor $bits[($i * 8) + $b]
        }
        $dataBytes[$i] = [byte]$val
    }

    # GF(256) log/antilog tables with primitive polynomial 0x11D
    $gfExp = [int[]]::new(512)
    $gfLog = [int[]]::new(256)
    $x = 1
    for ($i = 0; $i -lt 255; $i++) {
        $gfExp[$i] = $x
        $gfLog[$x] = $i
        $x = $x -shl 1
        if ($x -ge 256) { $x = $x -bxor 0x11D }
    }
    for ($i = 255; $i -lt 512; $i++) {
        $gfExp[$i] = $gfExp[$i - 255]
    }

    # Generator polynomial for Ec codewords
    $ecCount = $spec.Ec
    $gen = [int[]]::new($ecCount + 1)
    $gen[0] = 1
    for ($i = 0; $i -lt $ecCount; $i++) {
        $next = [int[]]::new($ecCount + 1)
        for ($j = 0; $j -le $i; $j++) {
            $next[$j] = $next[$j] -bxor $gen[$j]
            if ($gen[$j] -ne 0) {
                $next[$j + 1] = $next[$j + 1] -bxor $gfExp[$gfLog[$gen[$j]] + $i]
            }
        }
        $gen = $next
    }

    $computeEc = {
        param([byte[]]$Block)
        $rem = [int[]]::new($Block.Length + $ecCount)
        for ($i = 0; $i -lt $Block.Length; $i++) {
            $rem[$i] = [int]$Block[$i]
        }
        for ($i = 0; $i -lt $Block.Length; $i++) {
            $coef = $rem[$i]
            if ($coef -ne 0) {
                $logCoef = $gfLog[$coef]
                for ($j = 0; $j -le $ecCount; $j++) {
                    if ($gen[$j] -ne 0) {
                        $rem[$i + $j] = $rem[$i + $j] -bxor $gfExp[$logCoef + $gfLog[$gen[$j]]]
                    }
                }
            }
        }
        $out = [byte[]]::new($ecCount)
        for ($i = 0; $i -lt $ecCount; $i++) {
            $out[$i] = [byte]$rem[$Block.Length + $i]
        }
        return ,$out
    }

    $dataBlocks = [System.Collections.Generic.List[byte[]]]::new()
    $ecBlocks = [System.Collections.Generic.List[byte[]]]::new()
    $offset = 0
    for ($b = 0; $b -lt $spec.G1B; $b++) {
        $blk = [byte[]]::new($spec.G1D)
        [Array]::Copy($dataBytes, $offset, $blk, 0, $spec.G1D)
        $offset += $spec.G1D
        $dataBlocks.Add($blk)
        $ecBlocks.Add((& $computeEc $blk))
    }
    for ($b = 0; $b -lt $spec.G2B; $b++) {
        $blk = [byte[]]::new($spec.G2D)
        [Array]::Copy($dataBytes, $offset, $blk, 0, $spec.G2D)
        $offset += $spec.G2D
        $dataBlocks.Add($blk)
        $ecBlocks.Add((& $computeEc $blk))
    }

    $interleaved = [System.Collections.Generic.List[byte]]::new($spec.Total)
    $maxDataLen = [Math]::Max($spec.G1D, $spec.G2D)
    for ($i = 0; $i -lt $maxDataLen; $i++) {
        foreach ($blk in $dataBlocks) {
            if ($i -lt $blk.Length) { $interleaved.Add($blk[$i]) }
        }
    }
    for ($i = 0; $i -lt $ecCount; $i++) {
        foreach ($blk in $ecBlocks) {
            $interleaved.Add($blk[$i])
        }
    }

    $size = ($selectedVersion * 4) + 17
    $modules = New-Object 'bool[][]' $size
    $isFunction = New-Object 'bool[][]' $size
    for ($r = 0; $r -lt $size; $r++) {
        $modules[$r] = [bool[]]::new($size)
        $isFunction[$r] = [bool[]]::new($size)
    }

    $setFn = {
        param([int]$Row, [int]$Col, [bool]$Dark)
        $modules[$Row][$Col] = $Dark
        $isFunction[$Row][$Col] = $true
    }

    $drawFinder = {
        param([int]$Top, [int]$Left)
        for ($dr = -1; $dr -le 7; $dr++) {
            for ($dc = -1; $dc -le 7; $dc++) {
                $rr = $Top + $dr
                $cc = $Left + $dc
                if ($rr -lt 0 -or $rr -ge $size -or $cc -lt 0 -or $cc -ge $size) { continue }
                $dist = [Math]::Max([Math]::Abs($dr - 3), [Math]::Abs($dc - 3))
                $dark = ($dist -ne 2 -and $dist -ne 4)
                & $setFn $rr $cc $dark
            }
        }
    }

    & $drawFinder 0 0
    & $drawFinder 0 ($size - 7)
    & $drawFinder ($size - 7) 0

    # Timing patterns
    for ($i = 8; $i -lt ($size - 8); $i++) {
        $dark = (($i % 2) -eq 0)
        if (-not $isFunction[6][$i]) { & $setFn 6 $i $dark }
        if (-not $isFunction[$i][6]) { & $setFn $i 6 $dark }
    }

    # Alignment patterns
    $align = $spec.Align
    for ($i = 0; $i -lt $align.Length; $i++) {
        for ($j = 0; $j -lt $align.Length; $j++) {
            if (($i -eq 0 -and $j -eq 0) -or
                ($i -eq 0 -and $j -eq ($align.Length - 1)) -or
                ($i -eq ($align.Length - 1) -and $j -eq 0)) {
                continue
            }
            $cr = $align[$i]
            $cc = $align[$j]
            for ($dr = -2; $dr -le 2; $dr++) {
                for ($dc = -2; $dc -le 2; $dc++) {
                    $dist = [Math]::Max([Math]::Abs($dr), [Math]::Abs($dc))
                    & $setFn ($cr + $dr) ($cc + $dc) ($dist -ne 1)
                }
            }
        }
    }

    # Reserve format info & dark module
    for ($i = 0; $i -le 8; $i++) {
        if (-not $isFunction[8][$i]) { & $setFn 8 $i $false }
        if (-not $isFunction[$i][8]) { & $setFn $i 8 $false }
    }
    for ($i = 0; $i -lt 8; $i++) {
        & $setFn 8 ($size - 1 - $i) $false
    }
    for ($i = 0; $i -lt 7; $i++) {
        & $setFn ($size - 1 - $i) 8 $false
    }
    & $setFn ($size - 8) 8 $true

    # Version info (versions 7..20)
    if ($selectedVersion -ge 7) {
        $rem = $selectedVersion
        for ($i = 0; $i -lt 12; $i++) {
            $rem = ($rem -shl 1) -bxor ((($rem -shr 11) -band 1) * 0x1F25)
        }
        $vBits = ($selectedVersion -shl 12) -bor $rem
        for ($i = 0; $i -lt 18; $i++) {
            $bit = (($vBits -shr $i) -band 1) -eq 1
            $a = $size - 11 + ($i % 3)
            $b = [int][Math]::Floor($i / 3)
            & $setFn $a $b $bit
            & $setFn $b $a $bit
        }
    }

    # Place data bits in zig-zag order
    $bitIdx = 0
    $totalBits = $interleaved.Count * 8
    $upward = $true
    for ($right = $size - 1; $right -ge 1; $right -= 2) {
        if ($right -eq 6) { $right = 5 }
        for ($vert = 0; $vert -lt $size; $vert++) {
            $r = if ($upward) { $size - 1 - $vert } else { $vert }
            for ($j = 0; $j -lt 2; $j++) {
                $c = $right - $j
                if (-not $isFunction[$r][$c]) {
                    $bit = $false
                    if ($bitIdx -lt $totalBits) {
                        $byteVal = [int]$interleaved[[int][Math]::Floor($bitIdx / 8)]
                        $bit = (($byteVal -shr (7 - ($bitIdx % 8))) -band 1) -eq 1
                        $bitIdx++
                    }
                    $modules[$r][$c] = $bit
                }
            }
        }
        $upward = -not $upward
    }

    $writeFormatInfo = {
        param([bool[][]]$Grid, [int]$Mask)
        # EC Level L = 01 (2 bits) -> data = (1 << 3) | Mask
        $data = (1 -shl 3) -bor $Mask
        $rem = $data
        for ($i = 0; $i -lt 10; $i++) {
            $rem = ($rem -shl 1) -bxor ((($rem -shr 9) -band 1) * 0x537)
        }
        $fmt = (($data -shl 10) -bor $rem) -bxor 0x5412

        for ($i = 0; $i -le 5; $i++) { $Grid[$i][8] = ((($fmt -shr $i) -band 1) -eq 1) }
        $Grid[7][8] = ((($fmt -shr 6) -band 1) -eq 1)
        $Grid[8][8] = ((($fmt -shr 7) -band 1) -eq 1)
        $Grid[8][7] = ((($fmt -shr 8) -band 1) -eq 1)
        for ($i = 9; $i -lt 15; $i++) { $Grid[8][14 - $i] = ((($fmt -shr $i) -band 1) -eq 1) }

        for ($i = 0; $i -lt 8; $i++) { $Grid[8][$size - 1 - $i] = ((($fmt -shr $i) -band 1) -eq 1) }
        for ($i = 8; $i -lt 15; $i++) { $Grid[$size - 15 + $i][8] = ((($fmt -shr $i) -band 1) -eq 1) }
        $Grid[$size - 8][8] = $true
    }

    $getPenalty = {
        param([bool[][]]$Grid)
        $penalty = 0

        # Rule 1: 5+ consecutive same color in row or col
        for ($r = 0; $r -lt $size; $r++) {
            $runColor = $Grid[$r][0]
            $runLen = 1
            for ($c = 1; $c -lt $size; $c++) {
                if ($Grid[$r][$c] -eq $runColor) {
                    $runLen++
                } else {
                    if ($runLen -ge 5) { $penalty += 3 + ($runLen - 5) }
                    $runColor = $Grid[$r][$c]
                    $runLen = 1
                }
            }
            if ($runLen -ge 5) { $penalty += 3 + ($runLen - 5) }
        }
        for ($c = 0; $c -lt $size; $c++) {
            $runColor = $Grid[0][$c]
            $runLen = 1
            for ($r = 1; $r -lt $size; $r++) {
                if ($Grid[$r][$c] -eq $runColor) {
                    $runLen++
                } else {
                    if ($runLen -ge 5) { $penalty += 3 + ($runLen - 5) }
                    $runColor = $Grid[$r][$c]
                    $runLen = 1
                }
            }
            if ($runLen -ge 5) { $penalty += 3 + ($runLen - 5) }
        }

        # Rule 2: 2x2 blocks
        for ($r = 0; $r -lt ($size - 1); $r++) {
            for ($c = 0; $c -lt ($size - 1); $c++) {
                $val = $Grid[$r][$c]
                if ($Grid[$r][$c + 1] -eq $val -and $Grid[$r + 1][$c] -eq $val -and $Grid[$r + 1][$c + 1] -eq $val) {
                    $penalty += 3
                }
            }
        }

        # Rule 3: finder-like patterns 1011101 + 4 zeros either side
        for ($r = 0; $r -lt $size; $r++) {
            for ($c = 0; $c -le ($size - 11); $c++) {
                $rowArr = $Grid[$r]
                $isPattern1 = ($rowArr[$c] -and -not $rowArr[$c+1] -and $rowArr[$c+2] -and $rowArr[$c+3] -and $rowArr[$c+4] -and -not $rowArr[$c+5] -and $rowArr[$c+6] -and -not $rowArr[$c+7] -and -not $rowArr[$c+8] -and -not $rowArr[$c+9] -and -not $rowArr[$c+10])
                $isPattern2 = (-not $rowArr[$c] -and -not $rowArr[$c+1] -and -not $rowArr[$c+2] -and -not $rowArr[$c+3] -and $rowArr[$c+4] -and -not $rowArr[$c+5] -and $rowArr[$c+6] -and $rowArr[$c+7] -and $rowArr[$c+8] -and -not $rowArr[$c+9] -and $rowArr[$c+10])
                if ($isPattern1 -or $isPattern2) { $penalty += 40 }
            }
        }
        for ($c = 0; $c -lt $size; $c++) {
            for ($r = 0; $r -le ($size - 11); $r++) {
                $isPattern1 = ($Grid[$r][$c] -and -not $Grid[$r+1][$c] -and $Grid[$r+2][$c] -and $Grid[$r+3][$c] -and $Grid[$r+4][$c] -and -not $Grid[$r+5][$c] -and $Grid[$r+6][$c] -and -not $Grid[$r+7][$c] -and -not $Grid[$r+8][$c] -and -not $Grid[$r+9][$c] -and -not $Grid[$r+10][$c])
                $isPattern2 = (-not $Grid[$r][$c] -and -not $Grid[$r+1][$c] -and -not $Grid[$r+2][$c] -and -not $Grid[$r+3][$c] -and $Grid[$r+4][$c] -and -not $Grid[$r+5][$c] -and $Grid[$r+6][$c] -and $Grid[$r+7][$c] -and $Grid[$r+8][$c] -and -not $Grid[$r+9][$c] -and $Grid[$r+10][$c])
                if ($isPattern1 -or $isPattern2) { $penalty += 40 }
            }
        }

        # Rule 4: dark ratio
        $darkCount = 0
        for ($r = 0; $r -lt $size; $r++) {
            for ($c = 0; $c -lt $size; $c++) {
                if ($Grid[$r][$c]) { $darkCount++ }
            }
        }
        $totalModules = $size * $size
        $k = [Math]::Abs([int][Math]::Floor(($darkCount * 20) / $totalModules) - 10)
        $penalty += $k * 10
        return $penalty
    }

    $bestMask = 0
    $bestPenalty = [int]::MaxValue
    $bestGrid = $null

    for ($mask = 0; $mask -lt 8; $mask++) {
        $candidate = New-Object 'bool[][]' $size
        for ($r = 0; $r -lt $size; $r++) {
            $candidate[$r] = [bool[]]::new($size)
            for ($c = 0; $c -lt $size; $c++) {
                $val = $modules[$r][$c]
                if (-not $isFunction[$r][$c]) {
                    $invert = switch ($mask) {
                        0 { (($r + $c) % 2) -eq 0 }
                        1 { ($r % 2) -eq 0 }
                        2 { ($c % 3) -eq 0 }
                        3 { (($r + $c) % 3) -eq 0 }
                        4 { (([Math]::Floor($r / 2) + [Math]::Floor($c / 3)) % 2) -eq 0 }
                        5 { (($r * $c) % 2 + ($r * $c) % 3) -eq 0 }
                        6 { ((($r * $c) % 2 + ($r * $c) % 3) % 2) -eq 0 }
                        7 { ((($r + $c) % 2 + ($r * $c) % 3) % 2) -eq 0 }
                    }
                    if ($invert) { $val = -not $val }
                }
                $candidate[$r][$c] = $val
            }
        }

        & $writeFormatInfo $candidate $mask
        $p = & $getPenalty $candidate
        if ($p -lt $bestPenalty) {
            $bestPenalty = $p
            $bestMask = $mask
            $bestGrid = $candidate
        }
    }

    return [pscustomobject]@{
        Version     = $selectedVersion
        Size        = $size
        MaskPattern = $bestMask
        Matrix      = $bestGrid
    }
}

function New-WinUtilQrBitmapSource {
    <#
        .SYNOPSIS
            Renders a QR payload string into a crisp WPF WriteableBitmap with a 4-module quiet zone.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute("PSUseShouldProcessForStateChangingFunctions", "")]
    param(
        [Parameter(Mandatory)]
        [string]$Text,

        [int]$ModulePixels = 5,

        [int]$QuietZoneModules = 4
    )

    Add-Type -AssemblyName PresentationCore -ErrorAction SilentlyContinue
    $qr = New-WinUtilQrMatrix -Text $Text
    $totalModules = $qr.Size + ($QuietZoneModules * 2)
    $pixelSize = $totalModules * $ModulePixels

    $bitmap = [System.Windows.Media.Imaging.WriteableBitmap]::new(
        $pixelSize,
        $pixelSize,
        96,
        96,
        [System.Windows.Media.PixelFormats]::Bgra32,
        $null
    )

    $stride = $pixelSize * 4
    $buffer = [byte[]]::new($stride * $pixelSize)
    for ($i = 0; $i -lt $buffer.Length; $i++) {
        $buffer[$i] = 255
    }

    for ($r = 0; $r -lt $qr.Size; $r++) {
        for ($c = 0; $c -lt $qr.Size; $c++) {
            if (-not $qr.Matrix[$r][$c]) { continue }
            $py0 = ($r + $QuietZoneModules) * $ModulePixels
            $px0 = ($c + $QuietZoneModules) * $ModulePixels
            for ($dy = 0; $dy -lt $ModulePixels; $dy++) {
                $rowBase = ($py0 + $dy) * $stride
                for ($dx = 0; $dx -lt $ModulePixels; $dx++) {
                    $idx = $rowBase + (($px0 + $dx) * 4)
                    $buffer[$idx] = 0
                    $buffer[$idx + 1] = 0
                    $buffer[$idx + 2] = 0
                    $buffer[$idx + 3] = 255
                }
            }
        }
    }

    $rect = [System.Windows.Int32Rect]::new(0, 0, $pixelSize, $pixelSize)
    $bitmap.WritePixels($rect, $buffer, $stride, 0)
    $bitmap.Freeze()
    return $bitmap
}
