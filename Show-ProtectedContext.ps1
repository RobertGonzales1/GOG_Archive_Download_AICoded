<#
.SYNOPSIS
    For every file in protected-files.tsv, show what the manifest still carries
    for that game, and judge whether the protected copy is redundant or is the
    only good copy. Read-only.

.DESCRIPTION
    Protected files are invisible to the manifest by design: they exist only
    because a --skip-url patch filter dropped them, so nothing in the manifest
    describes them. That makes them easy to misjudge. This script puts the
    protected copy and the surviving manifest copy side by side.

    The comparison is on GOG build number, the trailing parenthesised integer in
    the filename, e.g. "(86191)". Build numbers are monotonic per game, so:

      manifest build >  protected build   the protected copy is OLDER; dropping
                                          it loses nothing
      manifest build == protected build   same build, different variant (almost
                                          always 32-bit vs 64-bit); redundant
                                          under a 64-bit-preferred policy
      manifest build <  protected build   the protected copy is NEWER and is the
                                          ONLY copy of it. Keep it. This is the
                                          case that is unrecoverable if deleted.
      no build number                     cannot judge automatically; shown for
                                          a human to read

    Nothing is changed. To act on a redundant verdict, un-protect the file with
    "gogcli storage remove-file-protection", remove its line from
    protected-files.tsv, then re-plan.

.EXAMPLE
    .\Show-ProtectedContext.ps1

.EXAMPLE
    .\Show-ProtectedContext.ps1 -Root 'D:\GOG\My Archive'
#>
[CmdletBinding()]
param(
    [string] $Root            = '',
    [string] $ManifestFile    = 'manifest.json',
    [string] $ProtectListFile = 'protected-files.tsv'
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

# The build number is the LAST parenthesised run of digits in the name. Version
# strings earlier in the name ("1.0.3", "4016.1-20260702-1655") must not match,
# hence anchoring to the end rather than taking the first group.
function Get-Build {
    param([string] $Name)
    $m = [regex]::Match($Name, '\((\d+)\)(?:-\d+)?\.(?:exe|bin)$')
    if ($m.Success) { return [int]$m.Groups[1].Value }
    return $null
}

function Get-Bitness {
    param([string] $Name)
    if ($Name -match '\(32bit\)') { return '32bit' }
    if ($Name -match '\(64bit\)') { return '64bit' }
    return '  -  '
}

Push-Location -LiteralPath $Root
try {
    [Environment]::CurrentDirectory = (Get-Location).Path

    if (-not (Test-Path -LiteralPath $ProtectListFile)) {
        Write-Host ''
        Write-Host "No $ProtectListFile in $Root - nothing is protected here." -ForegroundColor Green
        Write-Host ''
        return
    }
    if (-not (Test-Path -LiteralPath $ManifestFile)) { throw "Manifest not found: $ManifestFile" }

    $manifest = [System.IO.File]::ReadAllText($ManifestFile) | ConvertFrom-Json
    if (-not (Test-HasProperty $manifest 'Games')) { throw "No Games array in $ManifestFile" }

    $byId = @{}
    foreach ($g in @($manifest.Games)) {
        if (Test-HasProperty $g 'Id') { $byId[[string]$g.Id] = $g }
    }

    $rows = @(Get-Content -LiteralPath $ProtectListFile |
              Where-Object { $_ -and $_ -notmatch '^\s*#' })

    $groups = @{}
    foreach ($r in $rows) {
        $parts = $r -split "`t"
        if ($parts.Count -lt 2) { continue }
        $id   = $parts[0].Trim()
        $name = $parts[1].Trim()
        if (-not $groups.ContainsKey($id)) { $groups[$id] = New-Object System.Collections.ArrayList }
        [void]$groups[$id].Add($name)
    }

    Write-Host ''
    Write-Host ("Archive: {0}" -f (Get-Location).Path) -ForegroundColor White
    Write-Host ("{0} protected file(s) across {1} game(s)" -f $rows.Count, $groups.Keys.Count) -ForegroundColor White

    $keep = @(); $redundant = @(); $unknown = @()

    foreach ($id in ($groups.Keys | Sort-Object)) {
        $names = @($groups[$id])
        $game  = if ($byId.ContainsKey($id)) { $byId[$id] } else { $null }
        $title = if ($null -ne $game -and (Test-HasProperty $game 'Title')) { [string]$game.Title } else { '<not in this manifest>' }

        Write-Host ''
        Write-Host ("{0}  (id {1})" -f $title, $id) -ForegroundColor Cyan

        # Protected side, collapsed to one line per (bitness, build) so a ten
        # part .bin set does not bury the comparison.
        $pGroups = @{}
        foreach ($n in $names) {
            $k = '{0}|{1}' -f (Get-Bitness $n), $(if ($null -ne (Get-Build $n)) { Get-Build $n } else { 'none' })
            if (-not $pGroups.ContainsKey($k)) { $pGroups[$k] = New-Object System.Collections.ArrayList }
            [void]$pGroups[$k].Add($n)
        }
        Write-Host '    protected (patch-slot only, absent from the manifest):'
        $maxProtBuild = $null
        foreach ($k in ($pGroups.Keys | Sort-Object)) {
            $parts = $k -split '\|'
            $files = @($pGroups[$k])
            if ($parts[1] -ne 'none') {
                $b = [int]$parts[1]
                if ($null -eq $maxProtBuild -or $b -gt $maxProtBuild) { $maxProtBuild = $b }
            }
            Write-Host ("        {0}  build {1,-8} {2,3} file(s)   {3}" -f `
                $parts[0], $parts[1], $files.Count, $files[0]) -ForegroundColor DarkGray
        }

        # Manifest side.
        $maxManBuild = $null
        if ($null -eq $game -or -not (Test-HasProperty $game 'Installers')) {
            Write-Host '    in the manifest: NO INSTALLERS AT ALL' -ForegroundColor Red
        } else {
            $inst = @($game.Installers)
            if ($inst.Count -eq 0) {
                Write-Host '    in the manifest: NO INSTALLERS AT ALL' -ForegroundColor Red
            } else {
                $mGroups = @{}
                foreach ($i in $inst) {
                    if (-not (Test-HasProperty $i 'Name')) { continue }
                    $n   = [string]$i.Name
                    $ver = if (Test-HasProperty $i 'Version') { [string]$i.Version } else { '' }
                    $bld = Get-Build $n
                    if ($null -ne $bld -and ($null -eq $maxManBuild -or $bld -gt $maxManBuild)) { $maxManBuild = $bld }
                    $k = '{0}|{1}|{2}' -f (Get-Bitness $n), $(if ($null -ne $bld) { $bld } else { 'none' }), $ver
                    if (-not $mGroups.ContainsKey($k)) { $mGroups[$k] = New-Object System.Collections.ArrayList }
                    [void]$mGroups[$k].Add($n)
                }
                Write-Host '    in the manifest (these survive):'
                foreach ($k in ($mGroups.Keys | Sort-Object)) {
                    $parts = $k -split '\|'
                    $files = @($mGroups[$k])
                    Write-Host ("        {0}  build {1,-8} {2,3} file(s)   version {3}" -f `
                        $parts[0], $parts[1], $files.Count, $(if ($parts[2]) { $parts[2] } else { '(none)' })) -ForegroundColor DarkGray
                }
            }
        }

        # Verdict.
        if ($null -eq $maxProtBuild -or $null -eq $maxManBuild) {
            Write-Host '    VERDICT: cannot compare builds automatically - read the two lists above' -ForegroundColor Yellow
            $unknown += $title
        } elseif ($maxManBuild -lt $maxProtBuild) {
            Write-Host ("    VERDICT: KEEP PROTECTED. Protected build {0} is NEWER than the manifest's {1}." -f `
                $maxProtBuild, $maxManBuild) -ForegroundColor Red
            Write-Host '             Deleting this would be unrecoverable; GOG serves it only here.' -ForegroundColor Red
            $keep += $title
        } elseif ($maxManBuild -eq $maxProtBuild) {
            Write-Host ("    VERDICT: redundant. Same build {0}; the manifest copy is the other variant." -f $maxManBuild) -ForegroundColor Green
            $redundant += $title
        } else {
            Write-Host ("    VERDICT: redundant. Protected build {0} is OLDER than the manifest's {1}." -f `
                $maxProtBuild, $maxManBuild) -ForegroundColor Green
            $redundant += $title
        }
    }

    Write-Host ''
    Write-Host '== Summary' -ForegroundColor Cyan
    Write-Host ("    must keep protected : {0}" -f $keep.Count)       -ForegroundColor $(if ($keep.Count)    { 'Red' }    else { 'Gray' })
    Write-Host ("    redundant           : {0}" -f $redundant.Count)  -ForegroundColor $(if ($redundant.Count) { 'Green' } else { 'Gray' })
    Write-Host ("    needs a human       : {0}" -f $unknown.Count)    -ForegroundColor $(if ($unknown.Count) { 'Yellow' } else { 'Gray' })
    foreach ($t in $keep)    { Write-Host ("      KEEP      {0}" -f $t) -ForegroundColor Red }
    foreach ($t in $unknown) { Write-Host ("      REVIEW    {0}" -f $t) -ForegroundColor Yellow }
    Write-Host ''
    Write-Host 'Read-only. Nothing was changed.' -ForegroundColor Cyan
    Write-Host ''
} finally {
    Pop-Location
    [Environment]::CurrentDirectory = (Get-Location).Path
}
