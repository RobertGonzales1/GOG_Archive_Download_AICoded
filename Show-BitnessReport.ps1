<#
.SYNOPSIS
    Classify every installer in the manifest as 32-bit, 64-bit or unmarked, and
    report which games ship both. Read-only apart from the pattern file.

.DESCRIPTION
    The policy is: keep 64-bit, keep 32-bit only where nothing else exists.
    This answers how much work that actually is.

    Categories:
      BOTH      - the game has 32-bit and 64-bit installers. The 32-bit ones
                  are the ones to drop. This is the actionable list.
      ONLY 32   - 32-bit is all GOG offers. Keep. Most pre-2010 catalogue.
      ONLY 64   - nothing to do.
      UNMARKED  - filename carries no (32bit)/(64bit) tag. Usually classics
                  with a single installer. Keep; counted so nothing is silently
                  assumed.

    For every 32-bit file in a BOTH game it writes an anchored url regex to
    skip-32bit-urls.txt, ready to feed to "manifest generate --skip-url".
    Writing that file is the only thing this script changes.

    Sizes come from VerifiedSize when it holds a real byte count, otherwise
    from parsing the EstimatedSize text GOG supplies ("1.5 GB"). The header
    line states which source was used, so a zero total is never mistaken for
    "these files are small".

.EXAMPLE
    .\Show-BitnessReport.ps1
#>
[CmdletBinding()]
param(
    [string] $Root         = '',
    [string] $ManifestFile = 'manifest.json',
    [string] $PatternFile  = 'skip-32bit-urls.txt',
    [int]    $MaxListed    = 40
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Resolved here rather than as a param default: under "powershell.exe -File"
# $PSScriptRoot is still empty when defaults are bound.
if ([string]::IsNullOrWhiteSpace($Root)) { $Root = $PSScriptRoot }
if ([string]::IsNullOrWhiteSpace($Root) -and $MyInvocation.MyCommand.Path) {
    $Root = Split-Path -Parent $MyInvocation.MyCommand.Path
}
if ([string]::IsNullOrWhiteSpace($Root)) {
    throw 'Could not determine the archive folder. Pass -Root "<archive folder>".'
}
if (-not (Test-Path -LiteralPath $Root)) { throw "Archive folder not found: $Root" }

function Test-HasProperty {
    param($Object, [string] $Name)
    if ($null -eq $Object) { return $false }
    if ($Object -is [string] -or $Object -is [valuetype]) { return $false }
    return ($Object.PSObject.Properties.Name -contains $Name)
}

# Measure-Object emits nothing at all for an empty pipeline, so .Sum on its
# result throws under StrictMode. Always go through this.
function Get-Sum {
    param($Items, [string] $Property)
    $arr = @($Items)
    if ($arr.Count -eq 0) { return [double]0 }
    $measured = $arr | Measure-Object -Property $Property -Sum
    if ($null -eq $measured -or $null -eq $measured.Sum) { return [double]0 }
    return [double]$measured.Sum
}

function ConvertFrom-SizeText {
    param([string] $Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return [double]0 }
    $t = $Text.Trim().TrimStart('<', '~', '>').Trim()
    if ($t -match '^([\d.,]+)\s*(TB|GB|MB|KB|B)\b') {
        $n = [double](($matches[1] -replace ',', ''))
        switch ($matches[2].ToUpperInvariant()) {
            'TB' { return $n * 1e12 }
            'GB' { return $n * 1e9 }
            'MB' { return $n * 1e6 }
            'KB' { return $n * 1e3 }
            'B'  { return $n }
        }
    }
    return [double]0
}

function Get-InstallerSize {
    param($Installer)
    if (Test-HasProperty $Installer 'VerifiedSize') {
        $v = $Installer.VerifiedSize
        if ($v -is [valuetype] -and [double]$v -gt 0) { return [double]$v }
    }
    if (Test-HasProperty $Installer 'EstimatedSize') {
        return ConvertFrom-SizeText ([string]$Installer.EstimatedSize)
    }
    return [double]0
}

function Get-Stem {
    param([string] $Name)
    return [regex]::Replace($Name, '(-\d+)?\.(exe|bin)$', '')
}

Push-Location -LiteralPath $Root
try {
    [Environment]::CurrentDirectory = (Get-Location).Path

    if (-not (Test-Path -LiteralPath $ManifestFile)) { throw "Manifest not found: $ManifestFile" }
    $manifest = [System.IO.File]::ReadAllText($ManifestFile) | ConvertFrom-Json
    if (-not (Test-HasProperty $manifest 'Games')) { throw "No Games array in $ManifestFile" }

    # Report the size source once, from a sample, so the totals below are
    # interpretable rather than mysteriously zero.
    $sample = $null
    foreach ($g in @($manifest.Games)) {
        if ((Test-HasProperty $g 'Installers') -and @($g.Installers).Count -gt 0) {
            $sample = @($g.Installers)[0]; break
        }
    }
    if ($null -ne $sample) {
        $verified  = if (Test-HasProperty $sample 'VerifiedSize')  { $sample.VerifiedSize }  else { '(absent)' }
        $estimated = if (Test-HasProperty $sample 'EstimatedSize') { $sample.EstimatedSize } else { '(absent)' }
        $probe     = Get-InstallerSize -Installer $sample
        Write-Host ("sample installer: VerifiedSize='{0}'  EstimatedSize='{1}'  ->  {2:N2} GB" -f `
            $verified, $estimated, ($probe / 1e9)) -ForegroundColor DarkGray
        if ($probe -le 0) {
            Write-Host 'sizes unavailable in this manifest; file counts below are still exact' -ForegroundColor Yellow
        }
    }

    $both = @(); $only32 = @(); $only64 = @(); $unmarked = @()
    $patterns  = New-Object System.Collections.Generic.List[string]
    $total32   = 0
    $total64   = 0
    $totalNone = 0

    foreach ($game in @($manifest.Games)) {
        if (-not (Test-HasProperty $game 'Installers')) { continue }
        $installers = @($game.Installers)
        if ($installers.Count -eq 0) { continue }

        $title = if (Test-HasProperty $game 'Title') { [string]$game.Title } else { '<unknown>' }
        $id    = if (Test-HasProperty $game 'Id')    { [string]$game.Id }    else { '0' }

        $files32 = @(); $files64 = @(); $filesNone = @()
        foreach ($inst in $installers) {
            if (-not (Test-HasProperty $inst 'Name')) { continue }
            $name = [string]$inst.Name
            $row  = [pscustomobject]@{
                Name    = $name
                Stem    = Get-Stem $name
                Url     = if (Test-HasProperty $inst 'Url')     { [string]$inst.Url }     else { '' }
                Version = if (Test-HasProperty $inst 'Version') { [string]$inst.Version } else { '' }
                Bytes   = Get-InstallerSize -Installer $inst
            }
            if     ($name -match '\(32bit\)') { $files32   += $row }
            elseif ($name -match '\(64bit\)') { $files64   += $row }
            else                              { $filesNone += $row }
        }

        $total32   += $files32.Count
        $total64   += $files64.Count
        $totalNone += $filesNone.Count

        $entry = [pscustomobject]@{
            Title   = $title
            Id      = $id
            Files32 = $files32
            Files64 = $files64
            Bytes32 = (Get-Sum -Items $files32 -Property 'Bytes')
        }

        if     ($files32.Count -gt 0 -and $files64.Count -gt 0) { $both     += $entry }
        elseif ($files32.Count -gt 0)                           { $only32   += $entry }
        elseif ($files64.Count -gt 0)                           { $only64   += $entry }
        else                                                    { $unmarked += $entry }
    }

    Write-Host ''
    Write-Host '== Installer counts' -ForegroundColor Cyan
    Write-Host ("    32-bit:   {0}" -f $total32)
    Write-Host ("    64-bit:   {0}" -f $total64)
    Write-Host ("    unmarked: {0}" -f $totalNone)

    Write-Host ''
    Write-Host '== Games by category' -ForegroundColor Cyan
    Write-Host ("    ships BOTH (32-bit droppable): {0}" -f $both.Count) -ForegroundColor $(if ($both.Count -gt 0) { 'Yellow' } else { 'Green' })
    Write-Host ("    only 32-bit  (must keep):      {0}" -f $only32.Count)
    Write-Host ("    only 64-bit:                   {0}" -f $only64.Count)
    Write-Host ("    unmarked     (must keep):      {0}" -f $unmarked.Count)

    if ($both.Count -gt 0) {
        $dropBytes = Get-Sum -Items $both -Property 'Bytes32'
        $dropFiles = 0
        foreach ($e in $both) { $dropFiles += $e.Files32.Count }

        Write-Host ''
        Write-Host ("== 32-bit files to drop: {0} file(s){1}" -f $dropFiles,
            $(if ($dropBytes -gt 0) { ', {0:N2} GB' -f ($dropBytes / 1e9) } else { '' })) -ForegroundColor Yellow

        $shown = 0
        foreach ($e in ($both | Sort-Object -Property Bytes32 -Descending)) {
            if ($shown -ge $MaxListed) { break }
            $shown++
            $v32 = @($e.Files32 | Where-Object { $_.Version }) | Select-Object -First 1
            $v64 = @($e.Files64 | Where-Object { $_.Version }) | Select-Object -First 1
            Write-Host ("    {0}  (id {1})" -f $e.Title, $e.Id)
            Write-Host ("        drop {0,3} x 32-bit{1}   keep {2,3} x 64-bit{3}   {4}" -f `
                $e.Files32.Count, $(if ($v32) { " [$($v32.Version)]" } else { '' }),
                $e.Files64.Count, $(if ($v64) { " [$($v64.Version)]" } else { '' }),
                $(if ($e.Bytes32 -gt 0) { '{0:N2} GB' -f ($e.Bytes32 / 1e9) } else { '' })) -ForegroundColor DarkGray
        }
        if ($both.Count -gt $shown) {
            Write-Host ("    ... and {0} more game(s) not listed here; all of them are in {1}" -f ($both.Count - $shown), $PatternFile)
        }

        foreach ($e in $both) {
            foreach ($f in $e.Files32) {
                if (-not $f.Url) { continue }
                $patterns.Add('^' + [regex]::Escape($f.Url) + '$')
            }
        }
        $unique = @($patterns | Sort-Object -Unique)
        [System.IO.File]::WriteAllLines((Join-Path (Get-Location).Path $PatternFile), $unique)

        Write-Host ''
        Write-Host ("    wrote {0} url pattern(s) to {1}" -f $unique.Count, $PatternFile) -ForegroundColor Cyan
        if ($unique.Count -lt $dropFiles) {
            Write-Host ("    note: {0} file(s) had no url in the manifest and produced no pattern" -f ($dropFiles - $unique.Count)) -ForegroundColor Yellow
        }
        $cmdLen = ($unique | ForEach-Object { $_.Length + 14 } | Measure-Object -Sum).Sum
        Write-Host ("    as --skip-url flags that is roughly {0:N0} characters (Windows caps a command line near 32,000)" -f $cmdLen) -ForegroundColor DarkGray
    } else {
        Write-Host ''
        Write-Host '    No game ships both. The policy is already satisfied; nothing to change.' -ForegroundColor Green
    }

    if ($only32.Count -gt 0) {
        Write-Host ''
        Write-Host '== Games where 32-bit is the only option (kept)' -ForegroundColor Cyan
        $shown = 0
        foreach ($e in $only32) {
            if ($shown -ge 15) { break }
            $shown++
            Write-Host ("    {0}  ({1} file(s))" -f $e.Title, $e.Files32.Count) -ForegroundColor DarkGray
        }
        if ($only32.Count -gt $shown) { Write-Host ("    ... and {0} more" -f ($only32.Count - $shown)) -ForegroundColor DarkGray }
    }
} finally {
    Pop-Location
}
