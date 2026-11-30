# TiaArchiveSync

Watches folders for new TIA Portal project archives (`.zap18`), for example a SharePoint
folder synced with OneDrive. Every new archive is exported with
[TiaPortalExport](https://github.com/jhoonas/TiaPortalExport) and committed to a git
repository (one per machine), which is pushed to a git server such as Bitbucket. There you
can open a commit, or compare two tags, and read line by line what changed between two
archived versions.

For each new archive:

1. copy it to a local work folder
2. export it with `TiaPortalExport.exe`: blocks, PLC data types, tag tables, hardware, and
   with `"Hmi": true` the WinCC Unified HMI (screens, HMI tags, alarms, ...)
3. remove what changes on every export although the project didn't change: the export
   time in every XML file, the random IDs in `Hardware.aml`, the export log; sort `index.csv`.
   Then write the readable Markdown documents (`TiaPortalExport.exe docs --markdown`, FBD
   and LAD networks as SCL-like text, FBD networks also as diagrams in `Markdown/diagrams`);
   made after this step, they don't show the export time.
4. replace the repository content with the export, commit, tag with the archive name, push

The commit message lists the changed blocks, data types, tag tables, hardware and HMI
screens, and the lines added to `ChangeLog.txt` in the same folder. The commit date is the
archive's date.

TiaPortalExport only reads the archive: it is retrieved into a temporary folder and closed
without saving. Nothing goes online or to a PLC.

## Requirements

- Windows with TIA Portal V18 and TIA Portal Openness, and your Windows user in the
  "Siemens TIA Openness" group (see TiaPortalExport)
- [TiaPortalExport](https://github.com/jhoonas/TiaPortalExport), built
- [Git for Windows](https://git-scm.com/downloads/win); to push, an empty repository per
  machine on your git server (Git Credential Manager remembers the login)
- Windows PowerShell 5.1 (part of Windows; no modules needed)

## Installation

1. Put this folder somewhere on the PC, for example `C:\Tools\TiaArchiveSync`.
2. Copy `config.example.json` to `config.json` and edit it (see "Settings").
3. Run `update-exporter.cmd`. It copies your TiaPortalExport build (`ExporterBuild`) to the
   exporter that TiaArchiveSync runs (`Exporter`, see "TIA Portal asks ..." below).
4. Set up each machine (see "Setting up a machine"), then run `install-task.cmd` once.

## Files

| File | |
|---|---|
| `TiaArchiveSync.ps1` | the program |
| `config.json` | your settings; start from `config.example.json` (not in git) |
| `sync.cmd` | run once in the cmd window (options below) |
| `install-task.cmd` | create the scheduled task (every 10 minutes and after logon) |
| `uninstall-task.cmd` | remove the scheduled task |
| `update-exporter.cmd` | copy the current TiaPortalExport build for TiaArchiveSync (see below) |

`sync.cmd` options: `-List` only shows what would be exported; `-Backfill` also exports the
older archives (see below); `-Project Machine1` only this machine; `-BatchSize 200` archives
per TIA Portal session for `-Backfill`; `-Reexport` exports the archive of the last commit
again and commits the differences (see "HMI" and "TIA Portal asks ..." below).

Work folder, logs and state: `%LOCALAPPDATA%\TiaArchiveSync` (`logs\sync-<month>.log`,
`logs\export-*.log` with the TiaPortalExport output of each run).

## Settings (config.json)

```json
{
    "ExporterBuild": "C:\\Tools\\TiaPortalExport\\bin\\Release\\net48\\TiaPortalExport.exe",
    "Projects": [
        {
            "Name": "Machine1",
            "Source": "C:\\Users\\<you>\\<OneDrive folder>\\Machine1",
            "BackfillFolders": [ "Archive" ],
            "Repo": "C:\\git\\Machine1",
            "Remote": "https://bitbucket.org/<workspace>/<repository>.git"
        }
    ]
}
```

Backslashes are written twice in JSON. One entry per machine:

| Setting | |
|---|---|
| `Name` | name used in the log and with `-Project`; default: the name of the `Source` folder |
| `Source` | folder that is watched (only `.zap18` files directly in it) |
| `BackfillFolders` | subfolders with older archives, used only by `-Backfill` |
| `Exclude` | archive names to leave out, wildcards allowed, e.g. `[ "*_Mistake.zap18" ]` |
| `Enabled` | `false` = left out of the regular runs (e.g. until the history is filled in) |
| `Hmi` | `true` = also export the WinCC Unified HMI devices (see "HMI" below); default `false` |
| `Repo` | local clone; created (cloned from `Remote`) on the first run |
| `Remote` | repository URL; empty = commit locally only |
| `Branch` | default `main` |
| `Push` | `false` = commit but don't push |
| `Subfolder` | put the export into a subfolder of the repository instead of its root |
| `CommitName`, `CommitEmail` | commit author for this repository; default: your git settings |

Other settings:

| Setting | |
|---|---|
| `ExporterBuild` | the TiaPortalExport.exe that `update-exporter.cmd` copies |
| `Exporter` | the copy that TiaArchiveSync runs; default `exporter\TiaArchiveExport.exe` next to `config.json` |
| `Markdown` | write the Markdown documents; default `true` |
| `WorkFolder` | default `%LOCALAPPDATA%\TiaArchiveSync` |
| `ExportTimeoutMinutes` | per archive, default 60 |
| `BackfillBatchSize` | archives per TIA Portal session with `-Backfill`, default 4 |

## Setting up a machine

1. On your git server, create an **empty** repository (no README, no .gitignore).
2. Add the machine to `config.json` with `"Enabled": false`, so the scheduled task doesn't
   commit the current archive before the history is filled in.
3. In cmd, in this folder, fill in the history from the older archives, oldest first, all
   in one TIA Portal session (one "Yes" in TIA Portal; about 2 minutes per archive without
   HMI):
   ```
   sync.cmd -Backfill -Project Machine1 -BatchSize 200
   ```
   The first push asks you to log in to the git server; git remembers it.
4. Remove `"Enabled": false`. The scheduled task (`install-task.cmd`, once per PC) then
   watches the machine's folder.

Tip: set the machine folders to "Always keep on this device" in OneDrive, so new archives
are downloaded by OneDrive itself. If Windows says that an app is downloading files from
OneDrive, don't block it (to undo: Settings > Privacy & security > Automatic file downloads >
Allow).

## HMI

With `"Hmi": true` for a machine, TiaPortalExport also exports its WinCC Unified HMI
(`--hmi`) into `HMI/` in the repository: every screen with its items, tag connections,
events and scripts (JSON), the HMI tag tables (TIA Portal's own export), alarms, logs,
connections and the faceplate types of the project library. The Markdown documents then
have a page per screen and a page of HMI tags, and each data block page lists the screens
that show its data. The commit message lists changed screens and HMI tag tables like blocks.
Two exports of the same archive give the same HMI files, apart from TIA Portal's
`NameData.yml` files, which are not committed (see "Normalization").

Switching it on for a machine that already has a history:

1. Add `"Hmi": true` to the machine in `config.json`.
2. Right away, export its current archive again, so the HMI is added in a commit of its
   own and not mixed into the changes of the next archive (one "Yes" in TIA Portal):
   ```
   sync.cmd -Reexport -Project Machine1
   ```

Switching it off again works the same way: `"Hmi": false`, then `-Reexport`. That commit
removes `HMI/` (one line "deleted HMI" in the commit message); the history keeps the HMI of
the earlier commits.

The HMI adds about 10 minutes per HMI device with a couple of hundred screens to each
archive. WinCC Unified PC runtimes and Unified Comfort Panels (MTP...) are exported; classic
HMI devices (Comfort/Advanced panels with WinCC Comfort/Advanced) are not. TIA Portal's
hardware export leaves the panels out of `Hardware.aml`; `HMI/<name>/Device.json` names the
device each HMI runs on.

Some details make TIA Portal V18 stop when they are read; TiaPortalExport skips the known
ones. If it stops on a new one, TiaPortalExport starts TIA Portal again and goes on without
that detail. TIA Portal then asks again whether the program may connect: answer "Yes" again.
The commit message lists the details that were left out; report them to TiaPortalExport,
so they can be skipped from the start. If nobody answers, or the HMI export of an archive is
incomplete for another reason (`FAIL` lines in the export log), the HMI files it couldn't
write keep their previous version, and the commit message lists them.

## TIA Portal asks whether the program may connect

TIA Portal asks this every time a program starts it through Openness, unless the program
is in its whitelist. "Yes" allows it once; "Yes to all" adds it to the whitelist, which needs
administrator rights. Without the whitelist, every new archive brings up the question, and
an export that isn't allowed within a minute or two fails and is tried again later.

The whitelist entry is tied to the exact program file (SHA-256). So that rebuilding
TiaPortalExport doesn't invalidate it, TiaArchiveSync runs its own copy (`Exporter`, by
default `exporter\TiaArchiveExport.exe`), made with `update-exporter.cmd`. If your PC only
lets programs run from certain folders, set `Exporter` to a path in one of them. Update the
copy only on purpose: a different exporter version may change the Markdown of every block.
After updating it, run `sync.cmd -Reexport -Project <machine>` for each machine, so those
changes get a commit of their own instead of appearing in the next archive's commit.

## How it behaves

- Archives already in the repository are recognised by their SHA-256 (commit trailer
  `Archive-SHA256`), so moving the previous archive into `Archive` exports nothing.
  The same archive under a new name is not exported again either.
- A new archive is copied first; if it changes while being copied (still syncing), it is
  tried again in the next run.
- If the export fails, the archive is tried again after 15 min, 30 min, 1 h, ... and then
  once a day. Newer archives wait for it, so the history stays in order, but only for
  its first 3 attempts. Errors are in `logs\sync-<month>.log`.
- TIA can't export blocks that are inconsistent in the archive (changed but not compiled
  before archiving). For those, the repository keeps the previous version's files instead
  of showing them as deleted (and added again in the next archive); the commit message lists
  them and `index.csv` shows them as `failed`. The next compiled archive shows their changes.
- If the Markdown documents can't be made for an archive, `Markdown/` keeps the previous
  ones and the commit message says so.
- `-Reexport` makes a commit "<archive> exported again", dated now and without a tag; if
  nothing differs, it commits nothing.
- With the HMI export, TIA Portal leaves a helper (`ItLikeEs.Server.exe`) running after it
  closes, holding the export log and work folder; TiaArchiveSync stops it after each export.
  Only helpers working in its own work folder are stopped, never one of a TIA Portal you
  are working in.
- Know-how protected blocks are listed in `index.csv` but not exported.
- If the push fails (no network, login expired), the commits stay local and are pushed in
  the next run.
- The task runs only while you are logged on (TIA Portal Openness and OneDrive need your
  session). Archives added while the PC is off are picked up after logon.
- Only one run at a time; a run that starts while another one is busy exits.
- With `-Backfill`, if one archive fails in a TIA Portal session, the archives exported
  before it are committed, the failed one is tried once more in a new session and then
  skipped, and the rest continue. If TIA Portal doesn't start or refuses the connection,
  the run stops.
- Starting TIA Portal in the background takes a minute or two and uses memory, also while
  you are working in TIA Portal yourself.

## Normalization

`TiaArchiveSync.ps1 -Normalize <export folder>` applies step 3 to an existing export
folder. Two exports of the same project are byte-identical after it.

| What | Why it differs between exports | What is done |
|---|---|---|
| `<Created>` in every SimaticML file | export time | line removed |
| `LastWritingDateTime` in Hardware.aml | export time | line removed |
| `ID="..."` in Hardware.aml | new random GUID on every export | replaced with a GUID made from the element's path of names; references use the same value |
| `Hardware_export.log` | time stamps | not committed |
| `NameData.yml` next to HMI tag tables | TIA's internal ID table, written for some tables only, in a different order each time | not committed |
| row order in `index.csv` | a re-created block moves | rows sorted |

## License and disclaimer

MIT, see [LICENSE](LICENSE).

TiaArchiveSync is not affiliated with or endorsed by Siemens AG. TIA Portal, SIMATIC and
WinCC are trademarks of Siemens AG. It only reads project archives and never changes a
project or a PLC; it is provided as is, without warranty.
