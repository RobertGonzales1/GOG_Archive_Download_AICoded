<#
.SYNOPSIS
    Refreshes the GOG archive: every owned game, extras included, patches excluded.
    Safe to run interactively or on a schedule.

.DESCRIPTION
    Wraps the gogcli generate -> plan -> apply -> execute cycle and adds the
    safety checks that cycle does not perform for you.

    The hazard being defended against: "manifest generate" defaults to
    --tolerate-dangles=true and --tolerate-bad-metadata=true, so a run hit by
    GOG API errors, rate limiting or timeouts still completes successfully and
    writes a manifest that is quietly missing real files. "storage apply
    manifest" then treats that thinner manifest as the desired state, and
    "execute-actions" deletes the difference from your archive. A partial
    generate looks exactly like a good one unless something checks.

    Protections, in the order they fire:

      1. Lock          - refuses to start if another run is still going.
      2. Transcript    - the whole run is logged to logs\ for later inspection.
      3. Backup        - manifest.json is copied aside before it is overwritten.
      4. Fresh warnings- stale warning files are cleared so any found are new.
      5. Warning gate  - files that failed to resolve during generation are
                         reported; they are absent from the manifest and would
                         be deleted.
      6. Delta gate    - game count and total size compared against the previous
                         manifest. Missing games or an unexpected shrink block.
      7. Deletion audit- the plan in actions.json is parsed. Every removal is
                         classified: a patch file (expected), a version bump
                         (same GOG url slot re-added with a new file), or a
                         NET LOSS (installer/extra removed with nothing taking
                         its place). Net loss and whole-game removals block.
      8. Protection    - with -ProtectNetLoss, net-loss files are marked
                         protected in the storage manifest via gogcli, the plan
                         is regenerated, and the audit re-run.
      9. Written record- the deletion list is saved to a timestamped report.
     10. Confirmation  - a typed YES is required, unless -Force.

    Exit codes (Task Scheduler shows these as the last result):
      0  completed, or a clean -PlanOnly run
      1  an error occurred; storage may need "storage plan" to inspect
      2  blocked by a safety check; needs a human
      3  another run holds the lock

.PARAMETER Force
    Skip the typed confirmation. Required for scheduled runs. Safety gates
    still apply, so a scheduled run proceeds on routine updates and stops with
    exit code 2 on anything unusual.

.PARAMETER AcceptShrink
    Proceed despite a blocking check. Use interactively, once you know why it
    fired. Do NOT put this in a scheduled task.

.PARAMETER ProtectNetLoss
    For every non-patch file the plan would delete without replacement, run
    "gogcli storage add-file-protection" so it is kept, then re-plan. Marks
    metadata in the storage manifest only; no game files are touched. Reverse
    a protection with "gogcli storage remove-file-protection".

.PARAMETER PlanOnly
    Generate, plan and audit, then stop. Game files are never modified.
    Combines with -ProtectNetLoss (which still writes protection metadata).

.PARAMETER NoUpdate
    Don't look for a newer gogcli first.

.PARAMETER MaxDeletions
    Block if the plan would delete more than this many files.

.EXAMPLE
    .\Update-GogArchive.ps1 -PlanOnly
    Full dry run.

.EXAMPLE
    .\Update-GogArchive.ps1 -PlanOnly -ProtectNetLoss
    Dry run that also protects anything about to be lost, then re-plans.

.EXAMPLE
    .\Update-GogArchive.ps1 -Force
    Scheduled mode: proceeds unattended on routine updates, stops on anything odd.
#>
[CmdletBinding()]
param(
    [string]   $Root                   = '',
    [string[]] $Languages              = @('english'),
    [string[]] $Oses                   = @('windows'),
    [int]      $Concurrency            = 1,
    [int]      $MaxDeletions           = 250,
    [double]   $ShrinkTolerancePercent = 5.0,
    [int]      $KeepLogs               = 30,
    [switch]   $PlanOnly,
    [switch]   $Force,
    [switch]   $AcceptShrink,
    [switch]   $ProtectNetLoss,
    [switch]   $NoSpinner,
    [switch]   $SkipGenerate,
    [switch]   $NoUpdate
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Root defaults to the folder this script lives in, deliberately. Several archives
# on one machine can share these scripts by each holding their own copy, and each copy
# must act on its own folder. A hardcoded default would let a copy placed in one
# archive plan deletions against the other.
#
# This must be resolved HERE and not as a param default: under
# "powershell.exe -File" - which is how Task Scheduler runs it - $PSScriptRoot
# is still empty when defaults are bound, so a default of $PSScriptRoot yields
# an empty string and the script dies before it can even open its transcript.
# In the body it is always populated.
if ([string]::IsNullOrWhiteSpace($Root)) { $Root = $PSScriptRoot }
if ([string]::IsNullOrWhiteSpace($Root) -and $MyInvocation.MyCommand.Path) {
    $Root = Split-Path -Parent $MyInvocation.MyCommand.Path
}
if ([string]::IsNullOrWhiteSpace($Root)) {
    throw 'Could not determine the archive folder. Pass -Root "<archive folder>".'
}
if (-not (Test-Path -LiteralPath $Root)) { throw "Archive folder not found: $Root" }

# Matches GOG patch download urls: two-letter language code, digit, "patch",
# digit. Same pattern "gogcli manifest trim-patches" builds internally, applied
# library-wide rather than per game id. Note this is a URL pattern: GOG
# occasionally serves a full "setup_" installer from a patch url slot, and the
# filter will drop those too. The deletion audit flags that case.
$PatchUrlRegex = '[a-z]{2}[0-9]patch[0-9]'

$ManifestFile    = 'manifest.json'
$WarningsFile    = 'manifest-generation-warnings.json'
$ActionsFile     = 'actions.json'
$ProtectListFile = 'protected-files.tsv'
$LockFile        = '.update-gog-archive.lock'
$LogDir          = 'logs'

# Width of the transient progress line currently on screen, so it can be
# overwritten or erased cleanly. See Write-Tick.
$script:TickLen = 0

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

function Resolve-Gogcli {
    param([string] $Directory)
    foreach ($name in @('gogcli.exe', 'gogcli')) {
        $candidate = Join-Path $Directory $name
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    throw "gogcli not found in $Directory"
}

# Installs a newer gogcli when GitHub has one. GOG changes its site now and then, and
# an old gogcli then stops working (0.24.1 and older stopped when GOG changed a field).
# The download must match the checksum GitHub publishes, and the new copy must start.
# The copy it replaces stays as gogcli-previous.exe. A problem in here never stops the
# run: it carries on with the gogcli already in the folder. Skip it with -NoUpdate.
function Update-Gogcli {
    $versionFile = 'gogcli-version.txt'
    $work = Join-Path (Get-Location).Path '.gogcli-update'
    try {
        if ((Split-Path -Leaf $script:Gog) -ne 'gogcli.exe') { return }   # only the Windows build
        Write-Step 'Checking for a newer gogcli'
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $ProgressPreference = 'SilentlyContinue'
        $release = Invoke-RestMethod -UseBasicParsing -TimeoutSec 30 -Uri 'https://api.github.com/repos/Magnitus-/gogcli/releases/latest'
        $tag = [string]$release.tag_name
        if ($tag -notmatch '^v\d+\.\d+\.\d+$') { throw "unexpected version '$tag'" }
        $have = 'v0.0.0'
        if (Test-Path -LiteralPath $versionFile) { $have = ([string](Get-Content -LiteralPath $versionFile -TotalCount 1)).Trim() }
        if ($have -notmatch '^v\d+\.\d+\.\d+$') { $have = 'v0.0.0' }
        if ([version]$tag.Substring(1) -le [version]$have.Substring(1)) {
            Write-Host "    $have is the newest"
            return
        }

        $asset = @($release.assets | Where-Object { $_.name -eq 'windows-amd64.zip' })
        if ($asset.Count -ne 1) { throw "$tag has no windows-amd64.zip" }
        if ([string]$asset[0].digest -notmatch '^sha256:([0-9a-f]{64})$') { throw "GitHub gives no checksum for $tag" }
        $want = $Matches[1]

        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
        New-Item -ItemType Directory -Path $work | Out-Null
        $zip = Join-Path $work 'gogcli.zip'
        Invoke-WebRequest -UseBasicParsing -TimeoutSec 300 -Uri $asset[0].browser_download_url -OutFile $zip
        if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $want) { throw "the $tag download does not match its checksum" }
        Expand-Archive -LiteralPath $zip -DestinationPath (Join-Path $work 'new')
        $exe = @(Get-ChildItem -LiteralPath (Join-Path $work 'new') -Recurse -File -Filter 'gogcli.exe')
        if ($exe.Count -ne 1) { throw "no gogcli.exe in the $tag download" }
        & $exe[0].FullName manifest generate --help | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "gogcli $tag does not start" }

        Copy-Item -LiteralPath $script:Gog -Destination 'gogcli-previous.exe' -Force
        try { Copy-Item -LiteralPath $exe[0].FullName -Destination $script:Gog -Force }
        catch {
            Copy-Item -LiteralPath 'gogcli-previous.exe' -Destination $script:Gog -Force
            throw
        }
        Set-Content -LiteralPath $versionFile -Value $tag -Encoding ASCII
        Write-Host "    updated from $have to $tag"
    } catch {
        Write-Warning "gogcli was not updated: $($_.Exception.Message). Carrying on with the copy already here."
    } finally {
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# One-line transient progress for loops that make many quick gogcli calls.
# Those loops finish too fast for a background job to be worth it, but slow
# enough in aggregate to look hung. Call with '' to erase the line.
#
# Drawn with [Console]::Write for the same reason as the main spinner:
# Start-Transcript captures Write-Host, and a line per file would bury the log.
function Write-Tick {
    param([string] $Text = '')

    if ($NoSpinner -or -not [Environment]::UserInteractive) { return }

    if ([string]::IsNullOrEmpty($Text)) {
        if ($script:TickLen -gt 0) {
            try { [Console]::Write("`r" + (' ' * $script:TickLen) + "`r") } catch { }
            $script:TickLen = 0
        }
        return
    }

    $line = "    $Text"
    if ($line.Length -lt $script:TickLen) { $line = $line.PadRight($script:TickLen) }
    try { [Console]::Write("`r" + $line); $script:TickLen = $line.Length } catch { }
}

function Invoke-Gog {
    param(
        [Parameter(Mandatory)][string[]] $GogArgs,
        [switch] $Capture
    )
    Write-Host "    gogcli $($GogArgs -join ' ')" -ForegroundColor DarkGray
    if ($Capture) {
        $output = & $script:Gog @GogArgs
        if ($LASTEXITCODE -ne 0) { throw "gogcli $($GogArgs -join ' ') exited with code $LASTEXITCODE" }
        return $output
    }
    & $script:Gog @GogArgs
    if ($LASTEXITCODE -ne 0) { throw "gogcli $($GogArgs -join ' ') exited with code $LASTEXITCODE" }
}

# Same as Invoke-Gog, but for the long silent commands. Runs gogcli in a
# background job and shows a spinner with elapsed time so the script never
# looks hung, while still printing anything gogcli writes as it arrives.
#
# The spinner is drawn with [Console]::Write rather than Write-Host on purpose:
# Start-Transcript captures Write-Host, and four repaints a second would bury
# the log in spinner frames. [Console] bypasses the transcript entirely.
function Invoke-GogWatched {
    param(
        [Parameter(Mandatory)][string[]] $GogArgs,
        [scriptblock] $Detail,
        [switch] $Capture
    )

    # Invoke-Gog prints the command line itself, so delegate before printing to
    # avoid echoing it twice.
    if ($NoSpinner) {
        if ($Capture) { return Invoke-Gog -GogArgs $GogArgs -Capture }
        Invoke-Gog -GogArgs $GogArgs
        return
    }

    Write-Host "    gogcli $($GogArgs -join ' ')" -ForegroundColor DarkGray

    try {
        $job = Start-Job -ScriptBlock {
            param($exe, $a, $wd)
            Set-Location -LiteralPath $wd
            & $exe @a 2>&1 | ForEach-Object { [string]$_ }
            [pscustomobject]@{ GogExitCode = $LASTEXITCODE }
        } -ArgumentList $script:Gog, $GogArgs, (Get-Location).Path
    } catch {
        Write-Warning "Background job unavailable ($($_.Exception.Message)); running in foreground."
        if ($Capture) { return Invoke-Gog -GogArgs $GogArgs -Capture }
        Invoke-Gog -GogArgs $GogArgs
        return
    }

    $frames   = @('|', '/', '-', '\')
    $tick     = 0
    $sw       = [System.Diagnostics.Stopwatch]::StartNew()
    $showSpin = [Environment]::UserInteractive
    $nextBeat = [TimeSpan]::FromSeconds(30)
    $lineLen  = 0
    $exitCode = $null
    $captured = New-Object System.Collections.Generic.List[string]

    try {
        while ($true) {
            # State first, then drain: if the job finishes mid-drain the next
            # pass still collects whatever it emitted on the way out.
            $running = ($job.State -eq 'Running' -or $job.State -eq 'NotStarted')
            $chunk   = @(Receive-Job -Job $job -ErrorAction SilentlyContinue)

            if ($chunk.Count -gt 0) {
                # Only wipe the spinner when something is about to be printed
                # over it. A capturing call prints nothing, so leaving the line
                # alone keeps it spinning smoothly.
                if ($lineLen -gt 0 -and -not $Capture) {
                    try { [Console]::Write("`r" + (' ' * $lineLen) + "`r") } catch { }
                    $lineLen = 0
                }
                foreach ($item in $chunk) {
                    if ($null -eq $item) { continue }
                    if (Test-HasProperty $item 'GogExitCode') { $exitCode = [int]$item.GogExitCode; continue }
                    $text = [string]$item
                    if ($Capture) { $captured.Add($text); continue }
                    if ($text.Trim()) { Write-Host "      $text" }
                }
            }

            if (-not $running) { break }

            $detailText = ''
            if ($Detail) { try { $detailText = [string](& $Detail) } catch { $detailText = '' } }
            $suffix = if ($detailText) { "   $detailText" } else { '' }

            if ($showSpin) {
                $line = "    {0}  {1:hh\:mm\:ss} elapsed{2}" -f $frames[$tick % 4], $sw.Elapsed, $suffix
                if ($line.Length -lt $lineLen) { $line = $line.PadRight($lineLen) }
                try { [Console]::Write("`r" + $line); $lineLen = $line.Length } catch { $showSpin = $false }
            } elseif ($sw.Elapsed -ge $nextBeat) {
                Write-Host ("    still running, {0:hh\:mm\:ss} elapsed{1}" -f $sw.Elapsed, $suffix) -ForegroundColor DarkGray
                $nextBeat = $sw.Elapsed.Add([TimeSpan]::FromSeconds(60))
            }

            $tick++
            Start-Sleep -Milliseconds 250
        }
    } finally {
        if ($lineLen -gt 0) { try { [Console]::Write("`r" + (' ' * $lineLen) + "`r") } catch { } }
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    }

    Write-Host ("    finished in {0:hh\:mm\:ss}" -f $sw.Elapsed) -ForegroundColor DarkGray

    if ($null -eq $exitCode) {
        throw "gogcli $($GogArgs -join ' ') ended without reporting an exit code (job state: $($job.State))"
    }
    if ($exitCode -ne 0) {
        throw "gogcli $($GogArgs -join ' ') exited with code $exitCode"
    }

    if ($Capture) { return $captured.ToArray() }
}

# Liveness detail for the generate step. gogcli writes its resume progress to
# manifest-generation-progress.json as it sweeps the library, so a growing file
# means real work. Returns empty if gogcli is not writing one.
function Get-GenerateProgressDetail {
    $pf = 'manifest-generation-progress.json'
    if (-not (Test-Path -LiteralPath $pf)) { return '' }
    try {
        $item = Get-Item -LiteralPath $pf
        $age  = [int]((Get-Date) - $item.LastWriteTime).TotalSeconds
        return ('progress file {0:N1} MB, updated {1}s ago' -f ($item.Length / 1MB), $age)
    } catch {
        return ''
    }
}

function Get-ManifestSummary {
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $lines = Invoke-GogWatched -GogArgs @('manifest', 'summary', '-m', $Path) -Capture
        return ($lines -join "`n") | ConvertFrom-Json
    } catch {
        Write-Warning "Could not summarize ${Path}: $($_.Exception.Message)"
        return $null
    }
}

function Test-HasProperty {
    param($Object, [string] $Name)
    if ($null -eq $Object) { return $false }
    if ($Object -is [string] -or $Object -is [valuetype]) { return $false }
    return ($Object.PSObject.Properties.Name -contains $Name)
}

# actions.json is a map of game id -> GameAction. Rather than hardcode that
# shape, walk the tree until the objects carrying an "Action" field turn up,
# so a future gogcli change to the wrapper cannot silently yield zero removals
# (which would read as "nothing will be deleted").
function Get-GameActions {
    param($Node, [int] $Depth = 0)
    if ($null -eq $Node -or $Depth -gt 4) { return @() }

    if ($Node -is [System.Array]) {
        return @($Node | Where-Object { Test-HasProperty $_ 'Action' })
    }
    if ($Node -is [string] -or $Node -is [valuetype]) { return @() }

    $props  = @($Node.PSObject.Properties)
    $direct = @($props | Where-Object { Test-HasProperty $_.Value 'Action' } | ForEach-Object { $_.Value })
    if ($direct.Count -gt 0) { return $direct }

    foreach ($p in $props) {
        $nested = Get-GameActions -Node $p.Value -Depth ($Depth + 1)
        if ($nested.Count -gt 0) { return $nested }
    }
    return @()
}

# Classify every planned removal. A removed file is:
#   patch    - its name starts with "patch_"; deleting it is the point.
#   replaced - some file is being ADDED for the same game at the same GOG url
#              slot (e.g. /downloads/<slug>/en1installer0). GOG keeps the slot
#              stable across versions and changes the filename, so this is a
#              version bump and the old file is superseded.
#   netloss  - anything else. Nothing is taking its place; deleting it loses
#              the only copy.
function Get-PlannedRemovals {
    param([string] $Path)

    $result = [pscustomobject]@{
        Parsed        = $false
        FileCount     = 0
        AddCount      = 0
        PatchCount    = 0
        ReplacedCount = 0
        NetLossCount  = 0
        WholeGames    = @()
        NetLossGames  = @()
        Games         = @()
    }
    if (-not (Test-Path -LiteralPath $Path)) { return $result }

    try {
        # ConvertFrom-Json on a large plan is a single blocking call, so it
        # cannot be animated. Naming the file and its size at least makes the
        # pause legible rather than looking like a hang.
        Write-Tick ("parsing {0} ({1:N1} MB)" -f (Split-Path -Leaf $Path),
                    ((Get-Item -LiteralPath $Path).Length / 1MB))
        $raw = [System.IO.File]::ReadAllText($Path)
        if ([string]::IsNullOrWhiteSpace($raw)) { Write-Tick ''; $result.Parsed = $true; return $result }
        $tree = $raw | ConvertFrom-Json
        Write-Tick ''
    } catch {
        Write-Tick ''
        Write-Warning "Could not parse ${Path}: $($_.Exception.Message)"
        return $result
    }

    $gameActions   = Get-GameActions -Node $tree
    $result.Parsed = $true

    $games = @()
    foreach ($ga in $gameActions) {
        $removed = @()
        $added   = @()
        foreach ($setName in @('InstallerActions', 'ExtraActions')) {
            if (-not (Test-HasProperty $ga $setName)) { continue }
            $set = $ga.$setName
            if ($null -eq $set) { continue }
            $defaultKind = if ($setName -eq 'ExtraActions') { 'extra' } else { 'installer' }
            foreach ($fp in @($set.PSObject.Properties)) {
                $fa = $fp.Value
                if (-not (Test-HasProperty $fa 'Action')) { continue }
                $entry = [pscustomobject]@{
                    Name  = [string]$fp.Name
                    Url   = if (Test-HasProperty $fa 'Url')  { [string]$fa.Url }  else { '' }
                    Kind  = if (Test-HasProperty $fa 'Kind') { [string]$fa.Kind } else { $defaultKind }
                    Class = ''
                    UrlIsPatchSlot = $false
                }
                switch ([string]$fa.Action) {
                    'remove' { $removed += $entry }
                    'add'    { $added   += $entry }
                }
            }
        }

        $addedUrls = @{}
        foreach ($a in $added) { if ($a.Url) { $addedUrls[$a.Url] = $true } }

        foreach ($r in $removed) {
            $r.UrlIsPatchSlot = [bool]($r.Url -match $PatchUrlRegex)
            if ($r.Name -like 'patch_*')                        { $r.Class = 'patch' }
            elseif ($r.Url -and $addedUrls.ContainsKey($r.Url)) { $r.Class = 'replaced' }
            else                                                { $r.Class = 'netloss' }
        }

        $isWholeGame = (Test-HasProperty $ga 'Action') -and ($ga.Action -eq 'remove')
        if ($removed.Count -gt 0 -or $isWholeGame) {
            $title = if (Test-HasProperty $ga 'Title') { [string]$ga.Title } else { '<unknown>' }
            $id    = if (Test-HasProperty $ga 'Id')    { [string]$ga.Id }    else { '0' }
            $netLossFiles = @($removed | Where-Object { $_.Class -eq 'netloss' })
            $games += [pscustomobject]@{
                Title        = $title
                Id           = $id
                WholeGame    = $isWholeGame
                Files        = $removed
                Added        = $added
                NetLossFiles = $netLossFiles
                NetLoss      = ($netLossFiles.Count -gt 0)
            }
            $result.FileCount     += $removed.Count
            $result.AddCount      += $added.Count
            $result.PatchCount    += @($removed | Where-Object { $_.Class -eq 'patch' }).Count
            $result.ReplacedCount += @($removed | Where-Object { $_.Class -eq 'replaced' }).Count
            $result.NetLossCount  += $netLossFiles.Count
            if ($isWholeGame)             { $result.WholeGames   += $title }
            if ($netLossFiles.Count -gt 0) { $result.NetLossGames += $title }
        }
    }

    $result.Games = @($games | Sort-Object -Property `
        @{Expression = 'WholeGame'; Descending = $true}, `
        @{Expression = 'NetLoss';   Descending = $true}, `
        @{Expression = {$_.Files.Count}; Descending = $true})
    return $result
}

# Id -> list of installer names still present in the freshly generated
# manifest. Used to show, for a net-loss game, what would remain.
function Get-ManifestInstallerIndex {
    param([string] $Path)
    $index = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $index }
    try {
        $m = [System.IO.File]::ReadAllText($Path) | ConvertFrom-Json
    } catch {
        Write-Warning "Could not parse $Path for the remaining-files view: $($_.Exception.Message)"
        return $index
    }
    if (-not (Test-HasProperty $m 'Games')) { return $index }
    foreach ($g in @($m.Games)) {
        if (-not (Test-HasProperty $g 'Id')) { continue }
        $names = @()
        if (Test-HasProperty $g 'Installers') {
            foreach ($i in @($g.Installers)) {
                if ($null -eq $i -or -not (Test-HasProperty $i 'Name')) { continue }
                $n = [string]$i.Name
                $v = if (Test-HasProperty $i 'Version') { [string]$i.Version } else { '' }
                $names += $(if ($v) { "$n   [version $v]" } else { $n })
            }
        }
        $index[[string]$g.Id] = $names
    }
    return $index
}

function Format-Size {
    param([double] $Bytes)
    return '{0:N2} TB' -f ($Bytes / 1e12)
}

# Signed delta as a string. Composite formatting has no way to force a leading
# "+" via the alignment component, so build the sign explicitly.
function Format-Delta {
    param([double] $Value, [string] $NumberFormat = '0')
    $sign = if ($Value -ge 0) { '+' } else { '-' }
    return '{0}{1}' -f $sign, ([math]::Abs($Value).ToString($NumberFormat))
}

function Write-Step {
    param([string] $Text)
    Write-Host ''
    Write-Host "== $Text" -ForegroundColor Cyan
}

# ---------------------------------------------------------------------------
# Plan + audit. Called once normally, twice when -ProtectNetLoss changes the
# plan. Returns the parsed removals object.
# ---------------------------------------------------------------------------

function Invoke-PlanAndAudit {
    param([string] $Stamp, [int] $Pass)

    $label = if ($Pass -gt 1) { " (pass $Pass, after protection)" } else { '' }
    Write-Step "Planning storage actions$label (dry run, nothing deleted yet)"
    if (Test-Path -LiteralPath $ActionsFile) { Remove-Item -LiteralPath $ActionsFile -Force }
    Invoke-GogWatched -GogArgs @('storage', 'plan', '--empty-checksum')

    Write-Step "Auditing planned deletions$label"
    $removals = Get-PlannedRemovals -Path $ActionsFile
    if (-not $removals.Parsed) {
        Write-Warning "Unable to audit $ActionsFile. Treating as unsafe."
        return $removals
    }

    Write-Host ("    {0} file(s) would be deleted across {1} game(s)" -f $removals.FileCount, $removals.Games.Count)
    Write-Host ("      {0,5} patch files          (expected)"                     -f $removals.PatchCount)
    Write-Host ("      {0,5} superseded by newer   (same url slot re-added)"      -f $removals.ReplacedCount)
    Write-Host ("      {0,5} NET LOSS              (nothing replaces them)"        -f $removals.NetLossCount)
    Write-Host ("    {0} file(s) would be downloaded" -f $removals.AddCount)

    if ($removals.Games.Count -eq 0) { return $removals }

    $netLoss   = @($removals.Games | Where-Object { $_.NetLoss })
    $remaining = @{}
    if ($netLoss.Count -gt 0) { $remaining = Get-ManifestInstallerIndex -Path $ManifestFile }

    $suffix     = if ($Pass -gt 1) { "-pass$Pass" } else { '' }
    $reportPath = "deletion-report-$Stamp$suffix.txt"
    $report = New-Object System.Collections.Generic.List[string]
    $report.Add("Planned deletions - $Stamp$suffix")
    $report.Add("Removals: $($removals.FileCount) across $($removals.Games.Count) game(s)")
    $report.Add("  patch files:          $($removals.PatchCount)")
    $report.Add("  superseded by newer:  $($removals.ReplacedCount)")
    $report.Add("  NET LOSS:             $($removals.NetLossCount)")
    $report.Add("Additions: $($removals.AddCount)")
    $report.Add('')
    $report.Add('Markers on file lines:   (none) patch    =  superseded    !  NET LOSS')
    $report.Add('[patch-slot url] means the --skip-url filter dropped it, not GOG.')
    $report.Add('')

    if ($netLoss.Count -gt 0) {
        $report.Add('=== NET LOSS: files removed with nothing replacing them ===')
        $report.Add('')
        foreach ($g in $netLoss) {
            $report.Add("$($g.Title) (id $($g.Id)) - $($g.NetLossFiles.Count) file(s) lost, $($g.Added.Count) added")
            foreach ($f in $g.NetLossFiles) {
                $slot = if ($f.UrlIsPatchSlot) { '  [patch-slot url]' } else { '' }
                $report.Add("  ! $($f.Name)")
                $report.Add("      url: $($f.Url)$slot")
            }
            $keep = @()
            if ($remaining.ContainsKey($g.Id)) { $keep = $remaining[$g.Id] }
            if ($keep.Count -gt 0) {
                $report.Add("    installers that would REMAIN for this game ($($keep.Count)):")
                foreach ($k in $keep) { $report.Add("      $k") }
            } else {
                $report.Add('    installers that would REMAIN for this game: NONE')
            }
            $report.Add('')
        }
        $report.Add('=== Everything else ===')
        $report.Add('')
    }

    foreach ($g in $removals.Games) {
        $tag = if ($g.WholeGame) { '  [ENTIRE GAME REMOVED]' } else { '' }
        $report.Add("$($g.Title) (id $($g.Id)) - $($g.Files.Count) removed, $($g.Added.Count) added$tag")
        foreach ($f in $g.Files) {
            $mark = switch ($f.Class) { 'patch' { '    ' } 'replaced' { '  = ' } default { '  ! ' } }
            $report.Add("$mark$($f.Name)")
        }
        $report.Add('')
    }
    [System.IO.File]::WriteAllLines((Join-Path (Get-Location).Path $reportPath), $report)
    Write-Host "    full list written to $reportPath"

    if ($netLoss.Count -gt 0) {
        Write-Host '    NET LOSS - files with no replacement:' -ForegroundColor Red
        foreach ($g in $netLoss) {
            $keepCount = if ($remaining.ContainsKey($g.Id)) { $remaining[$g.Id].Count } else { 0 }
            $slots     = @($g.NetLossFiles | Where-Object { $_.UrlIsPatchSlot }).Count
            Write-Host ("      {0,-45} {1,3} lost   {2,3} via patch-slot url   {3,3} installer(s) would remain" -f `
                $g.Title, $g.NetLossFiles.Count, $slots, $keepCount) -ForegroundColor Red
        }
    }
    return $removals
}

# Protections stored in the storage manifest have not proven durable across a
# "storage apply manifest" - a run that planned with 0 net loss came back with
# every protection missing after the apply. So the authoritative record is a
# plain file here, re-applied before every plan. add-file-protection is
# idempotent, so re-applying an existing protection is harmless.
function Restore-Protections {
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }

    $entries = @()
    foreach ($line in @([System.IO.File]::ReadAllLines($Path))) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line.TrimStart().StartsWith('#'))   { continue }
        $parts = $line -split "`t"
        if ($parts.Count -lt 2) { continue }
        $entries += [pscustomobject]@{
            Id   = $parts[0].Trim()
            Name = $parts[1].Trim()
            Kind = if ($parts.Count -ge 3 -and $parts[2].Trim()) { $parts[2].Trim() } else { 'installer' }
        }
    }
    if ($entries.Count -eq 0) { return 0 }

    Write-Step "Re-applying $($entries.Count) durable protection(s) from $Path"
    $ok = 0; $failed = 0
    $frames = @('|', '/', '-', '\')
    $sw     = [System.Diagnostics.Stopwatch]::StartNew()
    $n      = 0
    foreach ($e in $entries) {
        $n++
        Write-Tick ("{0}  {1:hh\:mm\:ss} elapsed   {2}/{3} re-applied" -f $frames[$n % 4], $sw.Elapsed, $n, $entries.Count)
        & $script:Gog storage add-file-protection --game-id $e.Id --file-name $e.Name --file-type $e.Kind 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) { $ok++ } else {
            $failed++
            Write-Tick ''
            Write-Warning "Could not protect $($e.Name)"
        }
    }
    Write-Tick ''
    Write-Host ("    applied {0}, failed {1} in {2:hh\:mm\:ss}" -f $ok, $failed, $sw.Elapsed) -ForegroundColor DarkGray
    return $ok
}

# Mark every net-loss file protected AND record it in the durable list, so the
# protection survives the next apply.
function Protect-NetLossFiles {
    param($Removals, [string] $ListPath)
    $ok = 0; $failed = 0
    $newLines = New-Object System.Collections.Generic.List[string]

    foreach ($g in ($Removals.Games | Where-Object { $_.NetLoss })) {
        foreach ($f in $g.NetLossFiles) {
            $kind = if ($f.Kind -eq 'extra') { 'extra' } else { 'installer' }
            try {
                Invoke-Gog -GogArgs @('storage', 'add-file-protection',
                                      '--game-id', $g.Id, '--file-name', $f.Name, '--file-type', $kind)
                $ok++
                $newLines.Add(("{0}`t{1}`t{2}" -f $g.Id, $f.Name, $kind))
            } catch {
                $failed++
                Write-Warning "Could not protect $($f.Name): $($_.Exception.Message)"
            }
        }
    }

    if ($newLines.Count -gt 0) {
        $existing = @()
        if (Test-Path -LiteralPath $ListPath) { $existing = @([System.IO.File]::ReadAllLines($ListPath)) }
        $merged = @($existing) + @($newLines | Where-Object { $existing -notcontains $_ })
        [System.IO.File]::WriteAllLines((Join-Path (Get-Location).Path $ListPath), $merged)
        Write-Host "    recorded in $ListPath so it survives the next apply" -ForegroundColor DarkGray
    }
    return @{ Ok = $ok; Failed = $failed }
}

# ---------------------------------------------------------------------------
# Main body. Returns the process exit code.
# ---------------------------------------------------------------------------

function Invoke-ArchiveUpdate {
    $stamp   = Get-Date -Format 'yyyyMMdd-HHmmss'
    $blocked = @()

    # -- Baseline -----------------------------------------------------------
    Write-Step 'Baseline'
    $baseline = Get-ManifestSummary -Path $ManifestFile
    if ($null -ne $baseline) {
        $backup = "manifest-backup-$stamp.json"
        Copy-Item -LiteralPath $ManifestFile -Destination $backup
        Write-Host ("    {0} games, {1} files, {2}" -f $baseline.Games, $baseline.Files, (Format-Size $baseline.Size))
        Write-Host "    previous manifest saved as $backup"
    } else {
        Write-Host '    no existing manifest, this is a first run'
    }

    # -- Generate -----------------------------------------------------------
    if ($SkipGenerate) {
        Write-Step 'Skipping generate (-SkipGenerate)'
        Write-Host '    reusing the existing manifest.json as-is' -ForegroundColor Yellow
        Write-Host '    only do this when a generate from this session already succeeded' -ForegroundColor Yellow
    } else {
        if (Test-Path -LiteralPath $WarningsFile) { Remove-Item -LiteralPath $WarningsFile -Force }

        Write-Step 'Generating manifest (extras kept, patches skipped)'
        $genArgs = @(
            'manifest', 'generate',
            '--manifest-file', $ManifestFile,
            '--extras=true',
            '--skip-url', $PatchUrlRegex
        )
        foreach ($lang in $Languages) { $genArgs += @('--lang', $lang) }
        foreach ($os   in $Oses)      { $genArgs += @('--os',   $os) }
        Invoke-GogWatched -GogArgs $genArgs -Detail ${function:Get-GenerateProgressDetail}
    }

    # -- Generation warnings ------------------------------------------------
    Write-Step 'Checking for generation warnings'
    $foundWarnings = $false
    if (Test-Path -LiteralPath $WarningsFile) {
        $raw = [System.IO.File]::ReadAllText($WarningsFile).Trim()
        if ($raw -and $raw -notin @('[]', '{}', 'null')) {
            $foundWarnings = $true
            $blocked += 'files failed to resolve during generation'
            Write-Warning "Files failed to resolve. See $WarningsFile."
            Write-Warning 'They are absent from the new manifest and would be deleted from storage.'
        }
    }
    if (-not $foundWarnings) {
        Write-Host $(if ($SkipGenerate) { '    none (from the previous generate)' } else { '    none' })
    }

    # -- New manifest and delta --------------------------------------------
    Write-Step 'New manifest'
    $current = Get-ManifestSummary -Path $ManifestFile
    if ($null -eq $current) { throw 'Generated manifest could not be summarized; aborting before touching storage.' }
    Write-Host ("    {0} games, {1} files ({2} installers, {3} extras), {4}" -f `
        $current.Games, $current.Files, $current.Installers, $current.Extras, (Format-Size $current.Size))

    if ($null -ne $baseline) {
        $gameDelta = $current.Games - $baseline.Games
        $sizeDelta = $current.Size  - $baseline.Size
        $sizePct   = if ($baseline.Size -gt 0) { 100.0 * $sizeDelta / $baseline.Size } else { 0.0 }

        Write-Step 'Delta against previous manifest'
        Write-Host ("    games {0,6}   files {1,8}   size {2,12} GB   ({3,7})" -f `
            (Format-Delta $gameDelta),
            (Format-Delta ($current.Files - $baseline.Files)),
            (Format-Delta ($sizeDelta / 1e9) 'N2'),
            ((Format-Delta $sizePct 'N1') + '%'))

        if ($gameDelta -lt 0) {
            $blocked += "$([math]::Abs($gameDelta)) game(s) vanished from the manifest"
            Write-Warning 'A game only vanishes when it has zero files left: either an extras-only'
            Write-Warning 'product filtered out, or a game gogcli failed to retrieve.'
        }
        if ($sizePct -lt (-1 * $ShrinkTolerancePercent)) {
            $blocked += ('archive shrank {0:N1}%' -f [math]::Abs($sizePct))
        }
    }

    # -- Restore durable protections before planning ------------------------
    # Must happen BEFORE the plan: the planner reads protections when deciding
    # what to remove, and execute-actions just runs whatever the plan said.
    [void](Restore-Protections -Path $ProtectListFile)

    # -- Plan and audit -----------------------------------------------------
    $removals = Invoke-PlanAndAudit -Stamp $stamp -Pass 1

    if ($ProtectNetLoss -and $removals.Parsed -and $removals.NetLossCount -gt 0) {
        Write-Step "Protecting $($removals.NetLossCount) net-loss file(s)"
        $p = Protect-NetLossFiles -Removals $removals -ListPath $ProtectListFile
        Write-Host ("    protected {0}, failed {1}" -f $p.Ok, $p.Failed)
        $removals = Invoke-PlanAndAudit -Stamp $stamp -Pass 2
        if ($removals.Parsed -and $removals.NetLossCount -gt 0) {
            Write-Warning 'Protection did not remove these from the plan. Do not proceed; report this.'
        }
    }

    if (-not $removals.Parsed) {
        $blocked += 'could not read the plan to check what would be deleted'
    } else {
        if ($removals.WholeGames.Count -gt 0) {
            $blocked += "$($removals.WholeGames.Count) game(s) would be removed entirely"
            Write-Warning "Entire games slated for deletion: $($removals.WholeGames -join ', ')"
        }
        if ($removals.NetLossCount -gt 0) {
            $blocked += "$($removals.NetLossCount) file(s) across $($removals.NetLossGames.Count) game(s) would be lost with no replacement"
        }
        if ($removals.FileCount -gt $MaxDeletions) {
            $blocked += "$($removals.FileCount) deletions exceeds the -MaxDeletions limit of $MaxDeletions"
        }
    }

    # -- Gates --------------------------------------------------------------
    if ($PlanOnly) {
        Write-Host ''
        if ($blocked.Count -gt 0) {
            Write-Host 'PlanOnly set. Storage untouched. A real run would be BLOCKED for:' -ForegroundColor Yellow
            foreach ($b in $blocked) { Write-Host "  - $b" -ForegroundColor Yellow }
        } else {
            Write-Host 'PlanOnly set. Storage untouched. A real run would proceed.' -ForegroundColor Yellow
        }
        return 0
    }

    if ($blocked.Count -gt 0 -and -not $AcceptShrink) {
        Write-Host ''
        Write-Host 'BLOCKED. Storage untouched. Reasons:' -ForegroundColor Yellow
        foreach ($b in $blocked) { Write-Host "  - $b" -ForegroundColor Yellow }
        Write-Host ''
        Write-Host 'Review the deletion report. If the only reason is the deletion count,' -ForegroundColor Yellow
        Write-Host 're-run with a higher -MaxDeletions. Net loss: re-run with -ProtectNetLoss.' -ForegroundColor Yellow
        Write-Host '-AcceptShrink overrides everything; use it only when you are sure.' -ForegroundColor Yellow
        return 2
    }

    if (-not $Force) {
        # A scheduled run has no console to prompt on. Never block forever:
        # treat a non-interactive session without -Force as "needs a human".
        if (-not [Environment]::UserInteractive) {
            Write-Host ''
            Write-Host 'Non-interactive session and -Force not set. Not proceeding.' -ForegroundColor Yellow
            Write-Host 'Add -Force to the scheduled task arguments.' -ForegroundColor Yellow
            return 2
        }
        # A keypress made during the multi-minute generate sits in the console
        # input buffer and Read-Host swallows it instantly, turning an idle
        # Enter into a silent abort. Drain the buffer before asking.
        try {
            $drained = 0
            while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true); $drained++ }
            if ($drained -gt 0) {
                Write-Host ''
                Write-Host ("    (discarded {0} keystroke(s) typed while the run was working)" -f $drained) -ForegroundColor DarkGray
            }
        } catch {
            # No console (redirected input); nothing to drain.
        }

        Write-Host ''
        Write-Host ("About to delete {0} file(s) from your archive. Not reversible without re-downloading." -f $removals.FileCount) -ForegroundColor Yellow

        $answer = ''
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            $answer = Read-Host 'Type YES to proceed (anything else aborts)'
            if (-not [string]::IsNullOrWhiteSpace($answer)) { break }
            Write-Host '    blank input - type YES, or Ctrl+C to abort' -ForegroundColor DarkGray
        }

        if ($answer -cne 'YES') {
            Write-Host 'Aborted. Storage untouched.' -ForegroundColor Yellow
            Write-Host 'To retry without the 9-minute regenerate: .\Update-GogArchive.ps1 -SkipGenerate' -ForegroundColor DarkGray
            return 0
        }
    }

    # -- Apply and execute --------------------------------------------------
    Write-Step 'Applying manifest'
    Invoke-GogWatched -GogArgs @('storage', 'apply', 'manifest', '--empty-checksum')

    Write-Step 'Executing actions'
    Invoke-GogWatched -GogArgs @('storage', 'execute-actions', "--concurrency=$Concurrency")

    Write-Step 'Done'
    $final = Get-ManifestSummary -Path $ManifestFile
    if ($null -ne $final) {
        Write-Host ("    {0} games, {1} files, {2}" -f $final.Games, $final.Files, (Format-Size $final.Size))
    }
    return 0
}

# ---------------------------------------------------------------------------
# Entry point: lock, transcript, run, clean up.
# ---------------------------------------------------------------------------

if (-not (Test-Path -LiteralPath $Root)) { throw "Root directory not found: $Root" }
$script:Gog = Resolve-Gogcli -Directory $Root

$exitCode          = 1
$holdsLock         = $false
$transcriptOn      = $false
$previousDotNetCwd = [Environment]::CurrentDirectory

Push-Location -LiteralPath $Root
try {
    # Push-Location moves PowerShell's location but not the process working
    # directory. .NET APIs such as [System.IO.File] resolve relative paths
    # against the latter, so without this they look in the profile directory
    # while Test-Path is happily finding the file here.
    [Environment]::CurrentDirectory = (Get-Location).Path

    # A full run can take hours once downloads start. Do not let a weekly
    # schedule stack a second run on top of one still working.
    if (Test-Path -LiteralPath $LockFile) {
        $lockPid = ([System.IO.File]::ReadAllText($LockFile)).Trim()
        $alive   = $false
        if ($lockPid -match '^\d+$') {
            $alive = $null -ne (Get-Process -Id ([int]$lockPid) -ErrorAction SilentlyContinue)
        }
        if ($alive) {
            Write-Warning "Another run is in progress (pid $lockPid). Exiting."
            $exitCode = 3
            return
        }
        Write-Warning "Removing stale lock from pid $lockPid."
        Remove-Item -LiteralPath $LockFile -Force
    }
    [System.IO.File]::WriteAllText((Join-Path (Get-Location).Path $LockFile), "$PID")
    $holdsLock = $true

    if (-not (Test-Path -LiteralPath $LogDir)) { New-Item -ItemType Directory -Path $LogDir | Out-Null }
    $logPath = Join-Path $LogDir ("update-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    try {
        Start-Transcript -Path $logPath | Out-Null
        $transcriptOn = $true
    } catch {
        Write-Warning "Could not start transcript: $($_.Exception.Message)"
    }

    if (-not $NoUpdate) { Update-Gogcli }
    $exitCode = Invoke-ArchiveUpdate
} catch {
    Write-Host ''
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host 'Storage may be mid-change. Run "gogcli storage plan --empty-checksum" to inspect.' -ForegroundColor Red
    $exitCode = 1
} finally {
    if ($transcriptOn) { try { Stop-Transcript | Out-Null } catch { } }

    if ($KeepLogs -gt 0 -and (Test-Path -LiteralPath $LogDir)) {
        Get-ChildItem -LiteralPath $LogDir -Filter 'update-*.log' |
            Sort-Object LastWriteTime -Descending |
            Select-Object -Skip $KeepLogs |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }

    if ($holdsLock -and (Test-Path -LiteralPath $LockFile)) {
        Remove-Item -LiteralPath $LockFile -Force -ErrorAction SilentlyContinue
    }
    [Environment]::CurrentDirectory = $previousDotNetCwd
    Pop-Location
}

exit $exitCode
