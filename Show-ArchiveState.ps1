<#
.SYNOPSIS
    Read-only survey of a gogcli archive folder. Changes nothing, downloads
    nothing, deletes nothing. Run this before pointing Update-GogArchive.ps1 at
    an archive it has never touched.

.DESCRIPTION
    The question this exists to answer first: whose GOG account does this folder
    authenticate as? gogcli has no login command. It reads a file named "cookie"
    from the working directory, so a folder copied from another archive carries
    the original owner's session. Generating a manifest there would describe the
    WRONG library, and applying it would delete every game the real owner has
    that the cookie's owner does not.

    -CompareWith answers that offline by hashing both cookie files. Identical
    hashes mean the same account, with no network call and no ambiguity.

    After that it reports what the folder holds: gogcli, a manifest and what is
    in it (games, installers, extras, patches), the files on disk, and whether a
    protected-files.tsv from a different archive was copied in.

.EXAMPLE
    .\Show-ArchiveState.ps1
    Survey the folder this script sits in.

.EXAMPLE
    .\Show-ArchiveState.ps1 -CompareWith 'D:\GOG\Other Archive'
    Same, plus a definitive same-account-or-not check against another archive.

.EXAMPLE
    .\Show-ArchiveState.ps1 -SkipStorageScan
    Skip the on-disk file walk when the drive is slow or asleep.
#>
[CmdletBinding()]
param(
    [string] $Root         = '',
    [string] $ManifestFile = 'manifest.json',
    [string] $CompareWith  = '',
    [switch] $SkipAccountCheck,
    [switch] $SkipStorageScan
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

# Same URL pattern Update-GogArchive.ps1 filters on, repeated here so this
# script stays standalone and can be dropped into a folder on its own.
$PatchUrlRegex = '[a-z]{2}[0-9]patch[0-9]'

function Test-HasProperty {
    param($Object, [string] $Name)
    if ($null -eq $Object) { return $false }
    if ($Object -is [string] -or $Object -is [valuetype]) { return $false }
    return ($Object.PSObject.Properties.Name -contains $Name)
}

# Measure-Object emits nothing at all for an empty pipeline, so reading .Sum on
# its result throws under StrictMode. Always go through this.
function Get-Sum {
    param($Items, [string] $Property)
    $arr = @($Items)
    if ($arr.Count -eq 0) { return [double]0 }
    $measured = $arr | Measure-Object -Property $Property -Sum
    if ($null -eq $measured -or $null -eq $measured.Sum) { return [double]0 }
    return [double]$measured.Sum
}

function Format-Size {
    param([double] $Bytes)
    if ($Bytes -ge 1e12) { return '{0:N2} TB' -f ($Bytes / 1e12) }
    if ($Bytes -ge 1e9)  { return '{0:N2} GB' -f ($Bytes / 1e9) }
    if ($Bytes -ge 1e6)  { return '{0:N2} MB' -f ($Bytes / 1e6) }
    return '{0:N0} bytes' -f $Bytes
}

function Write-Section {
    param([string] $Title)
    Write-Host ''
    Write-Host "== $Title" -ForegroundColor Cyan
}

function Get-FileSize {
    param($Entry)
    if (Test-HasProperty $Entry 'VerifiedSize') {
        $v = $Entry.VerifiedSize
        if ($v -is [valuetype] -and [double]$v -gt 0) { return [double]$v }
    }
    if (Test-HasProperty $Entry 'EstimatedSize') {
        $t = ([string]$Entry.EstimatedSize).Trim().TrimStart('<', '~', '>').Trim()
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
    }
    return [double]0
}

function Get-CookieFile {
    param([string] $Directory)
    # gogcli reads a file named exactly "cookie" from its working directory.
    $exact = Join-Path $Directory 'cookie'
    if (Test-Path -LiteralPath $exact) { return $exact }
    return $null
}

Write-Host ''
Write-Host "Archive: $Root" -ForegroundColor White

# ---------------------------------------------------------------------------
# 1. Identity. Everything else is meaningless if this is the wrong account.
# ---------------------------------------------------------------------------
Write-Section 'Account (the check that matters most)'

$cookie = Get-CookieFile -Directory $Root
if ($null -eq $cookie) {
    Write-Host '    no "cookie" file in this folder' -ForegroundColor Red
    Write-Host '    gogcli cannot authenticate here. Nothing may be generated or applied until' -ForegroundColor Red
    Write-Host '    this folder has its OWN cookie, exported from a browser logged into ITS account.' -ForegroundColor Red
} else {
    $ck = Get-Item -LiteralPath $cookie
    $ckHash = (Get-FileHash -LiteralPath $cookie -Algorithm SHA256).Hash
    Write-Host ("    cookie file : {0} bytes, modified {1:yyyy-MM-dd HH:mm}" -f $ck.Length, $ck.LastWriteTime)
    Write-Host ("    sha256      : {0}" -f $ckHash) -ForegroundColor DarkGray

    if (-not [string]::IsNullOrWhiteSpace($CompareWith)) {
        $otherCookie = Get-CookieFile -Directory $CompareWith
        if ($null -eq $otherCookie) {
            Write-Host ("    compare     : no cookie file found in {0}" -f $CompareWith) -ForegroundColor Yellow
        } else {
            $otherHash = (Get-FileHash -LiteralPath $otherCookie -Algorithm SHA256).Hash
            if ($otherHash -eq $ckHash) {
                Write-Host ''
                Write-Host '    STOP - this cookie is byte-identical to the one in:' -ForegroundColor Red
                Write-Host ("           {0}" -f $CompareWith) -ForegroundColor Red
                Write-Host '    Both folders authenticate as the SAME GOG account. A generate run here would' -ForegroundColor Red
                Write-Host '    describe that account library, and applying it would delete this one.' -ForegroundColor Red
                Write-Host '    Replace this cookie with one exported from a browser logged into THIS account.' -ForegroundColor Red
            } else {
                Write-Host '    compare     : different from the other archive cookie (separate accounts)' -ForegroundColor Green
            }
        }
    }
}

$gogcli = $null
foreach ($n in @('gogcli.exe', 'gogcli')) {
    $c = Join-Path $Root $n
    if (Test-Path -LiteralPath $c) { $gogcli = $c; break }
}

if ($null -eq $gogcli) {
    Write-Host '    gogcli      : NOT FOUND in this folder' -ForegroundColor Red
} else {
    Write-Host ("    gogcli      : {0}" -f (Split-Path -Leaf $gogcli))
    if ($SkipAccountCheck) {
        # The hash comparison above already establishes same-account-or-not
        # without disclosing anything. This call is the only step that puts real
        # account details (username, email) on screen, so it is skippable.
        Write-Host '    user-info   : skipped (-SkipAccountCheck)' -ForegroundColor DarkGray
    } elseif ($null -ne $cookie) {
        Push-Location -LiteralPath $Root
        try {
            [Environment]::CurrentDirectory = (Get-Location).Path
            Write-Host '    querying GOG for the account this cookie belongs to...' -ForegroundColor DarkGray
            $info = & $gogcli gog-api user-info 2>&1
            if ($LASTEXITCODE -eq 0) {
                foreach ($line in @($info)) {
                    $t = [string]$line
                    if (-not [string]::IsNullOrWhiteSpace($t)) { Write-Host ("      $t") -ForegroundColor Green }
                }
                Write-Host '    ^ confirm this is the right person before running anything else.' -ForegroundColor Yellow
            } else {
                Write-Host ("    user-info failed (exit {0}). The cookie is probably expired." -f $LASTEXITCODE) -ForegroundColor Red
                foreach ($line in @($info)) {
                    $t = [string]$line
                    if (-not [string]::IsNullOrWhiteSpace($t)) { Write-Host ("      $t") -ForegroundColor DarkGray }
                }
            }
        } catch {
            Write-Host ("    user-info could not run: {0}" -f $_.Exception.Message) -ForegroundColor Red
        } finally {
            Pop-Location
            [Environment]::CurrentDirectory = (Get-Location).Path
        }
    }
}

# ---------------------------------------------------------------------------
# 2. Manifest contents
# ---------------------------------------------------------------------------
Write-Section 'Manifest'

$manifestPath = Join-Path $Root $ManifestFile
if (-not (Test-Path -LiteralPath $manifestPath)) {
    Write-Host ("    {0} not present - nothing has been generated here yet" -f $ManifestFile) -ForegroundColor Yellow
} else {
    $mi = Get-Item -LiteralPath $manifestPath
    Write-Host ("    file        : {0}, {1}, modified {2:yyyy-MM-dd HH:mm}" -f `
        $ManifestFile, (Format-Size $mi.Length), $mi.LastWriteTime)

    $manifest = [System.IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
    if (-not (Test-HasProperty $manifest 'Games')) {
        Write-Host '    no Games array - this is not a gogcli manifest' -ForegroundColor Red
    } else {
        $games          = @($manifest.Games)
        $instCount      = 0; $instBytes      = [double]0
        $extraCount     = 0; $extraBytes     = [double]0
        $patchNameCount = 0; $patchNameBytes = [double]0
        $patchUrlCount  = 0
        $protectedCount = 0
        $gamesWithExtras = 0

        foreach ($g in $games) {
            if (Test-HasProperty $g 'Installers') {
                foreach ($i in @($g.Installers)) {
                    $instCount++
                    $b = Get-FileSize -Entry $i
                    $instBytes += $b
                    $nm = if (Test-HasProperty $i 'Name') { [string]$i.Name } else { '' }
                    $ur = if (Test-HasProperty $i 'Url')  { [string]$i.Url }  else { '' }
                    if ($nm -like 'patch_*')          { $patchNameCount++; $patchNameBytes += $b }
                    if ($ur -match $PatchUrlRegex)    { $patchUrlCount++ }
                    # Protection flag name is not documented; count any truthy
                    # property whose name mentions protection rather than guess.
                    foreach ($p in $i.PSObject.Properties) {
                        if ($p.Name -match 'protect' -and $p.Value) { $protectedCount++; break }
                    }
                }
            }
            if (Test-HasProperty $g 'Extras') {
                $ex = @($g.Extras)
                if ($ex.Count -gt 0) { $gamesWithExtras++ }
                foreach ($e in $ex) {
                    $extraCount++
                    $extraBytes += Get-FileSize -Entry $e
                }
            }
        }

        Write-Host ("    games       : {0}" -f $games.Count)
        Write-Host ("    installers  : {0}  ({1})" -f $instCount, (Format-Size $instBytes))
        Write-Host ("    extras      : {0}  ({1})  across {2} game(s)" -f $extraCount, (Format-Size $extraBytes), $gamesWithExtras)
        Write-Host ("    total       : {0}" -f (Format-Size ($instBytes + $extraBytes)))

        Write-Host ''
        if ($patchUrlCount -gt 0) {
            Write-Host ("    {0} installer entr(ies) still come from patch urls, {1} of them named patch_*" -f `
                $patchUrlCount, $patchNameCount) -ForegroundColor Yellow
            Write-Host ("    roughly {0} of patch files by name" -f (Format-Size $patchNameBytes)) -ForegroundColor Yellow
            Write-Host '    => this manifest was generated WITHOUT the --skip-url patch filter' -ForegroundColor Yellow
            Write-Host ("    => of the {0} patch-url entries, the {1} NOT named patch_* are the trap:" -f `
                $patchUrlCount, ($patchUrlCount - $patchNameCount)) -ForegroundColor Yellow
            Write-Host '       real installers GOG serves from a patch slot, which the filter also drops' -ForegroundColor Yellow
        } else {
            Write-Host '    no patch-url entries - already generated with the patch filter' -ForegroundColor Green
        }

        if ($extraCount -eq 0) {
            Write-Host ''
            Write-Host '    no extras at all. If extras are wanted, the first filtered run will' -ForegroundColor Yellow
            Write-Host '    queue a large download on top of the deletions. Check the plan add count.' -ForegroundColor Yellow
        }

        if ($protectedCount -gt 0) {
            Write-Host ("    protected installer entries carried in the manifest: {0}" -f $protectedCount) -ForegroundColor DarkGray
        }
    }
}

# ---------------------------------------------------------------------------
# 3. A protection list copied from somewhere else is worse than none
# ---------------------------------------------------------------------------
Write-Section 'Protection list'

$tsv = Join-Path $Root 'protected-files.tsv'
if (-not (Test-Path -LiteralPath $tsv)) {
    Write-Host '    no protected-files.tsv (expected for an archive not yet audited)' -ForegroundColor DarkGray
} else {
    $rows = @(Get-Content -LiteralPath $tsv | Where-Object { $_ -and $_ -notmatch '^\s*#' })
    Write-Host ("    protected-files.tsv holds {0} entr(ies)" -f $rows.Count)
    if (Test-Path -LiteralPath $manifestPath) {
        $ids = @{}
        foreach ($g in @($manifest.Games)) {
            if (Test-HasProperty $g 'Id') { $ids[[string]$g.Id] = $true }
        }
        $foreign = @($rows | Where-Object {
            $parts = $_ -split "`t"
            $parts.Count -ge 1 -and -not $ids.ContainsKey($parts[0].Trim())
        })
        if ($foreign.Count -gt 0) {
            Write-Host ("    {0} entr(ies) name game ids this library does not own." -f $foreign.Count) -ForegroundColor Red
            Write-Host '    This list was copied from a different archive. Delete it and build this' -ForegroundColor Red
            Write-Host '    archive its own, from its own -PlanOnly -ProtectNetLoss audit.' -ForegroundColor Red
            foreach ($f in ($foreign | Select-Object -First 5)) {
                Write-Host ("      {0}" -f $f) -ForegroundColor DarkGray
            }
        } else {
            Write-Host '    every entry matches a game in this manifest' -ForegroundColor Green
        }
    }
}

# ---------------------------------------------------------------------------
# 4. What is actually on disk
# ---------------------------------------------------------------------------
Write-Section 'Files on disk'

if ($SkipStorageScan) {
    Write-Host '    skipped (-SkipStorageScan)' -ForegroundColor DarkGray
} else {
    Write-Host '    walking the folder, this can take a minute on a large archive...' -ForegroundColor DarkGray
    $all = @(Get-ChildItem -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue |
             Where-Object { -not $_.PSIsContainer })
    $patches = @($all | Where-Object { $_.Name -like 'patch_*' })

    Write-Host ("    files       : {0}  ({1})" -f $all.Count, (Format-Size (Get-Sum -Items $all -Property 'Length')))
    if ($patches.Count -gt 0) {
        Write-Host ("    patch_* files: {0}  ({1})  <- recoverable by dropping patches" -f `
            $patches.Count, (Format-Size (Get-Sum -Items $patches -Property 'Length'))) -ForegroundColor Yellow
    } else {
        Write-Host '    patch_* files: 0' -ForegroundColor Green
    }
}

Write-Host ''
Write-Host 'Read-only survey complete. Nothing was changed.' -ForegroundColor Cyan
Write-Host ''
