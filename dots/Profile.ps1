function Get-FolderSize {
    param(
        [Parameter(Position=0)]
        [string]$Path = ".",
        [switch]$IncludeFiles
    )

    $root = (Get-Item -LiteralPath $Path -Force).FullName.TrimEnd('\') + '\'
    $sizes = @{}
    $total = 0L

    Get-ChildItem -LiteralPath $Path -Directory -Force | ForEach-Object {
        $sizes[$_.Name] = 0L
    }

    $items = @(
        Get-ChildItem -LiteralPath $Path -File -Recurse -Force | ForEach-Object {
            $bytes = $_.Length
            $total += $bytes
            $relative = $_.FullName.Substring($root.Length)
            $sep = $relative.IndexOf('\')

            if ($sep -ge 0) {
                $sizes[$relative.Substring(0, $sep)] += $bytes
            } elseif ($IncludeFiles -and $bytes -ge 1GB) {
                [PSCustomObject]@{
                    Name = $_.Name
                    Bytes = $bytes
                }
            }
        }

        foreach ($entry in $sizes.GetEnumerator()) {
            [PSCustomObject]@{
                Name = $entry.Key
                Bytes = $entry.Value
            }
        }
    )

    Write-Host ("Total: {0:F2} MiB" -f ($total / 1MB))

    $items | Sort-Object Bytes -Descending |
        Format-Table @{Label="Size(MiB)"; Expression={$_.Bytes / 1MB}; Width=14; Alignment="Right"; FormatString="F2"}, Name
}

Set-Alias _size Get-FolderSize

function _sizewfiles {
    param([string]$Path = ".")
    Get-FolderSize $Path -IncludeFiles
}

function _time($__time_cmd) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        & $__time_cmd @args
    } finally {
        Write-Host ("Elapsed: {0:N3}s" -f $sw.Elapsed.TotalSeconds)
    }
}
