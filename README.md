# GOG Archive Download (PowerShell wrappers for gogcli)

PowerShell scripts that keep a local backup of your [GOG.com](https://www.gog.com)
game library up to date, built on top of
[gogcli](https://github.com/Magnitus-/gogcli). They add the safety checks that
gogcli's `generate -> plan -> apply -> execute` cycle does not do on its own,
so a bad run can't quietly delete games from your archive.

> **Note:** these scripts were written with help from an AI assistant
> ("vibe coded"). They have been used on real archives, but read what a script
> does before running it, and always start with a dry run (`-PlanOnly` / `-WhatIf`).

## Why this exists

`gogcli manifest generate` tolerates GOG API errors, rate limits and timeouts
by default. A run that hits them still "succeeds" and writes a manifest that is
missing real files. `storage apply manifest` then treats that thinner manifest
as the desired state, and `execute-actions` **deletes the difference from your
archive**. A partial generate looks exactly like a good one unless something
checks. `Update-GogArchive.ps1` is that something.

## Features

- **Patches skipped, extras kept.** Downloads every owned game in your chosen
  languages/OSes, with extras, and without patch files.
- **Safety gates before anything is deleted:**
  - lock file, so two runs never overlap
  - full transcript in `logs\`
  - backup of the previous `manifest.json`
  - generation-warning check (files that failed to resolve)
  - game-count and total-size delta against the previous manifest
  - deletion audit: every planned removal classified as *patch*,
    *superseded by a newer version*, or **net loss**
  - optional protection of net-loss files (`-ProtectNetLoss`)
  - written deletion report and a typed `YES` confirmation
- **Keeps gogcli up to date.** GOG changes its site now and then, and an old
  gogcli then stops working. Every run first checks GitHub for a newer release.
  It is installed only if it matches the checksum GitHub publishes and starts
  correctly. Otherwise the run carries on with the copy you have.
- **Scheduler friendly.** `-Force` runs unattended but still stops (exit code 2)
  on anything unusual.
- **Read-only helper reports** for checking an archive before you touch it.

## Scripts

| Script | What it does | Changes anything? |
| --- | --- | --- |
| `Update-GogArchive.ps1` | Main script. Generate, plan, audit, confirm, apply, download. | Yes (after gates and confirmation) |
| `Show-ArchiveState.ps1` | Survey a folder: which GOG account the cookie belongs to, manifest contents, protection list, files on disk. Run this first on a new folder. | No |
| `Show-ProtectedContext.ps1` | For every protected file, compares its build against what the manifest still has and says whether it is redundant or the only copy. | No |
| `Remove-RedundantProtection.ps1` | Un-protects files the above judges redundant (never ones newer than the manifest). Backs up `protected-files.tsv` first. | Protection metadata only, no game files |
| `Show-BitnessReport.ps1` | Classifies installers as 32-bit / 64-bit / unmarked and lists games that ship both. | Writes `skip-32bit-urls.txt` only |

## Requirements

- Windows with **PowerShell 5.1** (built in) or **PowerShell 7+**
- **gogcli** — download a release for your platform from
  <https://github.com/Magnitus-/gogcli/releases>. Use **0.25.0 or newer**: older
  versions stop with `cannot unmarshal number into Go struct field
  tag.Tags.ProductCount`
- A GOG account and a browser where you are logged into it
- Plenty of disk space (a full library can be several TB)

## Installation

1. **Create an archive folder**, e.g. `D:\GOG\My Archive`. Each archive gets its
   own folder; the scripts always act on the folder they sit in.

2. **Download the scripts** into that folder, either with git:

   ```powershell
   git clone https://github.com/RobertGonzales1/GOG_Archive_Download_AICoded.git "D:\GOG\My Archive"
   ```

   or with **Code -> Download ZIP** on GitHub and extract the `.ps1` files into
   the folder.

3. **Put `gogcli.exe` in the same folder.** The scripts look for it next to
   themselves.

4. **Add your GOG login cookie.** gogcli has no login command; it reads a file
   named exactly `cookie` (no extension) from the archive folder. Log into
   gog.com in your browser, export the session cookie as described in the
   [gogcli README](https://github.com/Magnitus-/gogcli), and save it as
   `cookie` in the archive folder.

   > **Keep `cookie` private.** It is your logged-in GOG session. It is listed
   > in `.gitignore`, but never upload, share or commit it. If you copy an
   > archive folder for a different person, replace the cookie with theirs —
   > see `Show-ArchiveState.ps1 -CompareWith`.

5. **Allow the scripts to run** (once per machine, if you haven't already):

   ```powershell
   Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
   ```

   If you downloaded a ZIP, Windows may mark the files as blocked:

   ```powershell
   Get-ChildItem "D:\GOG\My Archive\*.ps1" | Unblock-File
   ```

## Usage

Open PowerShell in the archive folder.

### 1. Check the folder

```powershell
.\Show-ArchiveState.ps1
```

Confirms the cookie works and shows which account it logs in as. Use
`-SkipAccountCheck` to avoid printing account details, `-CompareWith <other folder>`
to verify two archives are not using the same account, and `-SkipStorageScan`
on slow drives.

### 2. Dry run

```powershell
.\Update-GogArchive.ps1 -PlanOnly
```

Generates the manifest, plans, audits and stops. No game files are touched.
Read the `deletion-report-*.txt` it writes.

If the audit reports **NET LOSS** files (files that would be deleted with
nothing replacing them — often a real installer GOG serves from a "patch" URL),
protect them:

```powershell
.\Update-GogArchive.ps1 -PlanOnly -ProtectNetLoss
```

Protections are recorded in `protected-files.tsv` and re-applied before every
plan.

### 3. Real run

```powershell
.\Update-GogArchive.ps1
```

Same steps, then asks you to type `YES` before deleting or downloading. If you
abort at the prompt, `-SkipGenerate` retries without regenerating the manifest.

### Common options for `Update-GogArchive.ps1`

| Option | Default | Meaning |
| --- | --- | --- |
| `-Languages` | `english` | Languages to download, e.g. `-Languages english,french` |
| `-Oses` | `windows` | Operating systems, e.g. `-Oses windows,linux` |
| `-Concurrency` | `1` | Parallel downloads |
| `-MaxDeletions` | `250` | Block if the plan deletes more files than this |
| `-ShrinkTolerancePercent` | `5.0` | Block if the archive shrinks more than this |
| `-KeepLogs` | `30` | Transcripts kept in `logs\` |
| `-PlanOnly` | | Dry run |
| `-ProtectNetLoss` | | Protect files that would be lost with no replacement |
| `-Force` | | Skip the `YES` prompt (for scheduled runs) |
| `-AcceptShrink` | | Override blocking checks. Interactive use only |
| `-SkipGenerate` | | Reuse the existing `manifest.json` |
| `-NoUpdate` | | Don't look for a newer gogcli first |
| `-NoSpinner` | | Plain output, no progress spinner |
| `-Root` | script folder | Act on a different archive folder |

Run `Get-Help .\Update-GogArchive.ps1 -Full` for the full documentation of any script.

### Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Completed, or a clean `-PlanOnly` run |
| 1 | Error; run `gogcli storage plan --empty-checksum` to inspect |
| 2 | Blocked by a safety check; needs a human |
| 3 | Another run holds the lock |

### Managing protected files

```powershell
.\Show-ProtectedContext.ps1            # which protections are still needed
.\Remove-RedundantProtection.ps1 -WhatIf
.\Remove-RedundantProtection.ps1       # then re-run Update-GogArchive.ps1 -PlanOnly
```

### Dropping 32-bit installers where 64-bit exists

```powershell
.\Show-BitnessReport.ps1
```

Writes `skip-32bit-urls.txt`, a list of URL patterns usable with
`gogcli manifest generate --skip-url`.

### gogcli updates

- The version installed by the script is noted in `gogcli-version.txt`. Without
  that file, the first run downloads the newest release once.
- The copy it replaced stays as `gogcli-previous.exe`. To go back, rename it to
  `gogcli.exe` and run with `-NoUpdate`.
- A dry run (`-PlanOnly`) also checks for updates. Add `-NoUpdate` to prevent that.
- The check contacts only GitHub, and sends no GOG account details.

## Scheduling (optional)

Create a weekly task in Task Scheduler with:

- **Program:** `powershell.exe`
- **Arguments:** `-NoProfile -ExecutionPolicy Bypass -File "D:\GOG\My Archive\Update-GogArchive.ps1" -Force`
- **Start in:** `D:\GOG\My Archive`

Do **not** add `-AcceptShrink` to a scheduled task. A blocked run shows exit
code 2 as its last result; run it by hand to see why.

## Files created in the archive folder

These are personal to your archive and are excluded by `.gitignore`:

`cookie`, `gogcli.exe`, `gogcli-previous.exe`, `gogcli-version.txt`, `manifest.json`, `manifest-backup-*.json`,
`manifest-generation-warnings.json`, `actions.json`, `protected-files.tsv`,
`deletion-report-*.txt`, `skip-32bit-urls.txt`, `logs\`.

## Security

- These scripts contain **no** API keys, passwords or account details. Your
  only credential is the `cookie` file, which stays on your machine.
- `Show-ArchiveState.ps1` calls `gogcli gog-api user-info`, which prints your
  GOG username/email to the console and log. Use `-SkipAccountCheck` if you
  will share the output.
- Before posting logs or reports in an issue, check them for personal details.

## Contributing

Issues and pull requests are welcome. Please test changes with `-PlanOnly`
against a real archive before submitting, and keep scripts compatible with
Windows PowerShell 5.1.

## Disclaimer

Not affiliated with GOG.com or CD PROJEKT. Use at your own risk; these scripts
delete files from your archive when you confirm a plan. Keep backups of anything
you can't re-download.

## License

[MIT](LICENSE)
