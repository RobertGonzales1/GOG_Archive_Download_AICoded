<#
.SYNOPSIS
    Un-protect files that Show-ProtectedContext.ps1 judges redundant, and drop
    their lines from protected-files.tsv. Files whose protected copy is NEWER
    than anything in the manifest are never touched.

.DESCRIPTION
    This replaces per-archive hardcoded lists. It recomputes the verdict from
    the manifest at run time, so it is safe in any archive: a game is eligible
    only when the manifest still carries a build number greater than or equal to
    the protected copy's. Anything newer, unjudgeable, or missing from the
    manifest is left alone and reported.

    Both halves matter. Calling "gogcli storage remove-file-protection" alone is
    not enough, because Update-GogArchive.ps1 re-applies every line of
    protected-files.tsv before each plan - the file would simply be protected
    again on the next run. The .tsv is backed up before being rewritten.

    No game files are deleted here. The next Update-GogArchive run will plan
    those deletions, show them in the audit, and still ask before executing.

.PARAMETER WhatIf
    List what would be un-protected and stop. Nothing is changed.

.EXAMPLE
    .\Remove-RedundantProtection.ps1 -WhatIf

.EXAMPLE
    .\Remove-RedundantProtection.ps1
#>
[CmdletBinding()]
param(
    [string] $Root            = '',
    [string] $ManifestFile    = 'manifest.json',
    [string] $ProtectListFile = 'protected-files.tsv',
    [switch] $WhatIf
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

# Last parenthesised digit run before the extension. Anchored to the end so a
# version string earlier in the name cannot be mistaken for the build.
function Get-Build {
    param([string] $Name)
    $m = [regex]::Match($Name, '\((\d+)\)(?:-\d+)?\.(?:exe|bin)$')
    if ($m.Success) { return [int]$m.Groups[1].Value }
    return $null
}

function Resolve-Gogcli {
    param([string] $Directory)
    foreach ($name in @('gogcli.exe', 'gogcli')) {
        $candidate = Join-Path $Directory $name
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    throw "gogcli not found in $Directory"
}

$gog = Resolve-Gogcli -Directory $Root

Push-Location -LiteralPath $Root
try {
    [Environment]::CurrentDirectory = (Get-Location).Path

    if (-not (Test-Path -LiteralPath $ProtectListFile)) {
        Write-Host "No $ProtectListFile here - nothing is protected." -ForegroundColor Green
        return
    }
    if (-not (Test-Path -LiteralPath $ManifestFile)) { throw "Manifest not found: $ManifestFile" }

    $manifest = [System.IO.File]::ReadAllText($ManifestFile) | ConvertFrom-Json
    if (-not (Test-HasProperty $manifest 'Games')) { throw "No Games array in $ManifestFile" }

    # Highest build the manifest still carries, per game id.
    $maxManBuild = @{}
    $titles      = @{}
    foreach ($g in @($manifest.Games)) {
        if (-not (Test-HasProperty $g 'Id')) { continue }
        $id = [string]$g.Id
        if (Test-HasProperty $g 'Title') { $titles[$id] = [string]$g.Title }
        if (-not (Test-HasProperty $g 'Installers')) { continue }
        foreach ($i in @($g.Installers)) {
            if (-not (Test-HasProperty $i 'Name')) { continue }
            $b = Get-Build ([string]$i.Name)
            if ($null -eq $b) { continue }
            if (-not $maxManBuild.ContainsKey($id) -or $b -gt $maxManBuild[$id]) { $maxManBuild[$id] = $b }
        }
    }

    $allLines = @(Get-Content -LiteralPath $ProtectListFile)

    # Highest protected build per game, so one game is judged as a unit. A .bin
    # set must never be split: dropping half of a multi-part installer leaves an
    # unusable remainder that still looks present.
    $maxProtBuild = @{}
    foreach ($line in $allLines) {
        if (-not $line -or $line -match '^\s*#') { continue }
        $parts = $line -split "`t"
        if ($parts.Count -lt 2) { continue }
        $id = $parts[0].Trim()
        $b  = Get-Build ($parts[1].Trim())
        if ($null -eq $b) { continue }
        if (-not $maxProtBuild.ContainsKey($id) -or $b -gt $maxProtBuild[$id]) { $maxProtBuild[$id] = $b }
    }

    $eligible = @{}
    $skipped  = New-Object System.Collections.ArrayList
    foreach ($id in $maxProtBuild.Keys) {
        $title = if ($titles.ContainsKey($id)) { $titles[$id] } else { "<id $id not in manifest>" }
        if (-not $maxManBuild.ContainsKey($id)) {
            [void]$skipped.Add("$title - no comparable build in the manifest")
            continue
        }
        if ($maxManBuild[$id] -lt $maxProtBuild[$id]) {
            [void]$skipped.Add("$title - protected build $($maxProtBuild[$id]) is NEWER than manifest $($maxManBuild[$id])")
            continue
        }
        $eligible[$id] = $true
    }

    $toRemove = New-Object System.Collections.ArrayList
    foreach ($line in $allLines) {
        if (-not $line -or $line -match '^\s*#') { continue }
        $parts = $line -split "`t"
        if ($parts.Count -lt 3) { continue }
        $id = $parts[0].Trim()
        if (-not $eligible.ContainsKey($id)) { continue }
        [void]$toRemove.Add([pscustomobject]@{
            Line = $line
            Id   = $id
            Name = $parts[1].Trim()
            Type = $parts[2].Trim()
        })
    }

    Write-Host ''
    Write-Host ("Archive: {0}" -f (Get-Location).Path) -ForegroundColor White
    if ($skipped.Count -gt 0) {
        Write-Host ''
        Write-Host '== Left protected' -ForegroundColor Cyan
        foreach ($s in $skipped) { Write-Host ("    {0}" -f $s) -ForegroundColor Red }
    }

    if ($toRemove.Count -eq 0) {
        Write-Host ''
        Write-Host 'Nothing is redundant. No changes.' -ForegroundColor Green
        return
    }

    Write-Host ''
    Write-Host ("== To un-protect: {0} file(s) across {1} game(s)" -f $toRemove.Count, $eligible.Keys.Count) -ForegroundColor Cyan
    foreach ($t in $toRemove) {
        $title = if ($titles.ContainsKey($t.Id)) { $titles[$t.Id] } else { $t.Id }
        Write-Host ("    {0,-34} {1}" -f $title, $t.Name) -ForegroundColor DarkGray
    }

    if ($WhatIf) {
        Write-Host ''
        Write-Host 'WhatIf: nothing changed. Re-run without -WhatIf to apply.' -ForegroundColor Yellow
        return
    }

    $stamp  = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backup = "$ProtectListFile.backup-$stamp"
    Copy-Item -LiteralPath $ProtectListFile -Destination $backup
    Write-Host ''
    Write-Host ("    list backed up as {0}" -f $backup) -ForegroundColor DarkGray

    $ok = 0; $failed = 0
    $failedLines = @{}
    foreach ($t in $toRemove) {
        & $gog storage remove-file-protection --game-id $t.Id --file-name $t.Name --file-type $t.Type
        if ($LASTEXITCODE -eq 0) {
            $ok++
        } else {
            $failed++
            $failedLines[$t.Line] = $true
            Write-Warning "remove-file-protection failed for $($t.Name) (exit $LASTEXITCODE)"
        }
    }

    # Keep comments, keep everything not un-protected, and keep any line whose
    # gogcli call failed - a .tsv entry with no matching protection is harmless,
    # but dropping a line whose protection still stands is not.
    $removedSet = @{}
    foreach ($t in $toRemove) { if (-not $failedLines.ContainsKey($t.Line)) { $removedSet[$t.Line] = $true } }
    $kept = @($allLines | Where-Object { -not $removedSet.ContainsKey($_) })
    [System.IO.File]::WriteAllLines((Join-Path (Get-Location).Path $ProtectListFile), $kept)

    Write-Host ''
    Write-Host ("un-protected {0}, failed {1}" -f $ok, $failed) -ForegroundColor Cyan
    Write-Host ("{0} now holds {1} line(s)" -f $ProtectListFile, $kept.Count) -ForegroundColor DarkGray
    Write-Host ''
    Write-Host 'Next: .\Update-GogArchive.ps1 -PlanOnly   to see them appear as planned deletions.' -ForegroundColor Cyan
    Write-Host '      Do NOT pass -ProtectNetLoss on that run, or they will be protected again.' -ForegroundColor Yellow
    Write-Host ''
} finally {
    Pop-Location
    [Environment]::CurrentDirectory = (Get-Location).Path
}
