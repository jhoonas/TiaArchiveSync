<#
TiaArchiveSync: puts every TIA Portal project archive (.zap18) that appears in a folder
into a git repository, so the changes between archived versions can be read line by line
(for example on Bitbucket).

For each new archive in a watched folder (e.g. a SharePoint folder synced by OneDrive):
  1. copy it to a local work folder
  2. export it with TiaPortalExport.exe (blocks, types, tags, hardware; with "Hmi" also
     the WinCC Unified HMI)
  3. remove what changes on every export although nothing changed in the project
     (export time stamps, random hardware IDs, the export log), then write the Markdown
     documents (TiaPortalExport.exe docs --markdown)
  4. replace the repository content with the export, commit, tag and push

Archives already in the repository are recognised by their SHA-256 (commit trailer
"Archive-SHA256"), so a file moved to the Archive subfolder is not exported again.
TiaPortalExport only reads the archive: the project is retrieved into a temporary folder
and closed without saving. Nothing goes online or to a PLC.

Usage (normally started by the scheduled task, see install-task.cmd):
  TiaArchiveSync.ps1                    export and commit new archives in the watched folders
  TiaArchiveSync.ps1 -Backfill          also the older archives in the backfill folders
                                        (e.g. Archive), oldest first
  TiaArchiveSync.ps1 -List              only show which archives would be exported
  TiaArchiveSync.ps1 -Reexport          export the archive of the last commit again and
                                        commit the differences (after switching on "Hmi"
                                        or updating the exporter)
  TiaArchiveSync.ps1 -Normalize <dir>   only normalize an existing export folder (tests)
  -Project <name> limits a run to one machine.

Settings: config.json next to this script (see config.example.json).
#>
[CmdletBinding()]
param(
    [string]$Config = '',
    [switch]$Backfill,
    [switch]$List,
    [switch]$Reexport,
    [string]$Project = '',
    [int]$BatchSize = 0,
    [string]$Normalize
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$Inv = [Globalization.CultureInfo]::InvariantCulture
$GuidPattern = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }  # git output is UTF-8

# ---------------------------------------------------------------------------------------
# Logging

$script:LogFile = $null

function Format-Time([datetime]$Time, [string]$Format = 'yyyy-MM-dd HH:mm:ss') {
    return $Time.ToString($Format, $Inv)
}

function Write-Log([string]$Message, [string]$Level = 'INFO') {
    $line = '{0} {1,-5} {2}' -f (Format-Time (Get-Date)), $Level, $Message
    Write-Host $line
    if ($script:LogFile) { [IO.File]::AppendAllText($script:LogFile, $line + "`r`n", $Utf8NoBom) }
}

# ---------------------------------------------------------------------------------------
# Normalizing an export: remove what differs between two exports of the same project.

function Read-Text([string]$Path) {
    $bytes = [IO.File]::ReadAllBytes($Path)
    $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $start = 0
    if ($bom) { $start = 3 }
    return @{ Text = [Text.Encoding]::UTF8.GetString($bytes, $start, $bytes.Length - $start); Bom = $bom }
}

function Write-Text([string]$Path, [string]$Text, [bool]$Bom) {
    $enc = $Utf8NoBom
    if ($Bom) { $enc = New-Object System.Text.UTF8Encoding($true) }
    [IO.File]::WriteAllText($Path, $Text, $enc)
}

# A GUID made from a text: the same text always gives the same GUID.
function Get-StableGuid([string]$Text) {
    $sha = [Security.Cryptography.SHA1]::Create()
    try { $hash = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)) } finally { $sha.Dispose() }
    $bytes = New-Object byte[] 16
    [Array]::Copy($hash, $bytes, 16)
    return ([guid]::new($bytes)).ToString()
}

# SimaticML files: the <Created> line in <DocumentInfo> is the export time.
function Normalize-SimaticXml([string]$Path) {
    $f = Read-Text $Path
    $end = $f.Text.IndexOf('</DocumentInfo>')
    if ($end -lt 0) { return }
    $m = [regex]::Match($f.Text, '(?m)^[ \t]*<Created>[^<]*</Created>\r?\n')
    if (-not $m.Success -or $m.Index -gt $end) { return }
    Write-Text $Path $f.Text.Remove($m.Index, $m.Length) $f.Bom
}

# Hardware.aml: the writing time, and new random IDs for every element on each export.
# Each element ID is replaced with a GUID made from the element's path of names, and every
# reference to it (e.g. in InternalLink) with the same GUID, so the links stay intact.
function Normalize-Aml([string]$Path) {
    $f = Read-Text $Path
    $text = [regex]::Replace($f.Text, '(?m)^[ \t]*<LastWritingDateTime>[^<]*</LastWritingDateTime>\r?\n', '')

    $doc = New-Object System.Xml.XmlDocument
    $doc.XmlResolver = $null
    $doc.LoadXml($text)
    $map = @{}
    $count = @{}
    foreach ($el in $doc.SelectNodes('//*[@ID]')) {
        $id = $el.GetAttribute('ID')
        if ($id -notmatch "^$GuidPattern$") { continue }
        $parts = New-Object System.Collections.Generic.List[string]
        $n = $el
        while ($n -is [System.Xml.XmlElement]) {
            $parts.Insert(0, $n.LocalName + ':' + $n.GetAttribute('Name'))
            $n = $n.ParentNode
        }
        $key = $parts -join '/'
        if ($count.ContainsKey($key)) { $count[$key]++; $key += '#' + $count[$key] } else { $count[$key] = 0 }
        $map[$id.ToLowerInvariant()] = Get-StableGuid $key
    }
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        $k = $m.Value.ToLowerInvariant()
        if ($map.ContainsKey($k)) { return $map[$k] }
        return $m.Value
    }.GetNewClosure()
    $text = [regex]::Replace($text, $GuidPattern, $evaluator)
    Write-Text $Path $text $f.Bom
}

# index.csv: rows in a fixed order (TIA lists a re-created block in a new place).
function Normalize-Index([string]$Path) {
    $f = Read-Text $Path
    $nl = "`n"
    if ($f.Text.Contains("`r`n")) { $nl = "`r`n" }
    $lines = [regex]::Split($f.Text.TrimEnd("`r", "`n"), '\r?\n')
    if ($lines.Count -lt 3) { return }
    $rows = [string[]]($lines | Select-Object -Skip 1)
    [Array]::Sort($rows, [StringComparer]::Ordinal)
    $text = (@($lines[0]) + $rows) -join $nl
    if ($f.Text.EndsWith("`n")) { $text += $nl }
    Write-Text $Path $text $f.Bom
}

# index.csv rows: every field is quoted ("" inside a field is a quote).
function Split-CsvRow([string]$Line) {
    $fields = New-Object System.Collections.Generic.List[string]
    foreach ($m in [regex]::Matches($Line, '"((?:[^"]|"")*)"')) { $fields.Add($m.Groups[1].Value.Replace('""', '"')) }
    return , $fields.ToArray()
}

function Read-IndexLines([string]$Path) {
    $f = Read-Text $Path
    $lines = [regex]::Split($f.Text.TrimEnd("`r", "`n"), '\r?\n')
    return @{ Lines = $lines; Text = $f.Text; Bom = $f.Bom }
}

# Objects TIA could not export from this archive (typically blocks that were not compiled
# before archiving: "Inconsistent blocks ... cannot be exported"). Their files from the
# previous version are put in their place, so the history doesn't show them as deleted and
# added again. index.csv is temporarily changed so the documents are made from those files;
# Restore-Index puts the real index.csv (status "failed") back afterwards.
function Restore-FailedObjects([string]$Target, [string]$ExportDir) {
    $result = @{ Kept = @(); Missing = @(); Index = $null }
    $indexPath = Join-Path $ExportDir 'index.csv'
    $index = Read-IndexLines $indexPath
    $failed = @{}
    for ($i = 1; $i -lt $index.Lines.Count; $i++) {
        $c = Split-CsvRow $index.Lines[$i]
        if ($c.Count -ge 10 -and $c[7] -eq 'failed') { $failed[($c[0..3] -join "`t")] = $i }
    }
    if ($failed.Count -eq 0) { return $result }

    $prev = @{}
    $prevPath = Join-Path $Target 'index.csv'
    if (Test-Path -LiteralPath $prevPath) {
        $prevLines = (Read-IndexLines $prevPath).Lines
        for ($i = 1; $i -lt $prevLines.Count; $i++) {
            $c = Split-CsvRow $prevLines[$i]
            if ($c.Count -ge 10) { $prev[($c[0..3] -join "`t")] = @{ Line = $prevLines[$i]; Cols = $c } }
        }
    }
    $patched = [string[]]$index.Lines.Clone()
    foreach ($key in ($failed.Keys | Sort-Object)) {
        $k = $key -split "`t"
        $p = $prev[$key]
        $xml = ''; $srcFile = ''
        if ($p -and $p.Cols[8] -and (Test-Path -LiteralPath (Join-Path $Target $p.Cols[8]))) {
            $xml = $p.Cols[8]; $srcFile = $p.Cols[9]
        } else {
            $found = Find-KeptFiles $Target $k
            if ($found) { $xml = $found.Xml; $srcFile = $found.Src }
        }
        if (-not $xml) {
            $result.Missing += ('{0}/{1}/{2}' -f $k[1], $k[2], $k[3]).Replace('//', '/')
            continue
        }
        $row = [string[]](Split-CsvRow $index.Lines[$failed[$key]])
        $row[7] = 'exported'; $row[8] = $xml; $row[9] = $srcFile
        foreach ($rel in @($xml, $srcFile)) {
            if (-not $rel) { continue }
            $src = Join-Path $Target $rel
            if (-not (Test-Path -LiteralPath $src)) { continue }
            $dst = Join-Path $ExportDir $rel
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dst) | Out-Null
            Copy-Item -LiteralPath $src -Destination $dst -Force
        }
        $patched[$failed[$key]] = Join-CsvRow $row
        $result.Kept += (($xml -replace '\\', '/') -replace '\.xml$', '')
    }
    $result.Index = $index
    $nl = "`n"
    if ($index.Text.Contains("`r`n")) { $nl = "`r`n" }
    Write-Text $indexPath (($patched -join $nl) + $nl) $index.Bom
    return $result
}

# File name as TiaPortalExport writes it (characters not allowed in file names become _).
function Get-SafeName([string]$Name) {
    $bad = [IO.Path]::GetInvalidFileNameChars()
    return -join ($Name.ToCharArray() | ForEach-Object { if ($bad -contains $_) { '_' } else { $_ } })
}

# The files of an object that failed in the previous archive too: they are still in the
# repository from an earlier version, but index.csv has no path for them. Names of blocks,
# data types and tag tables are unique within a PLC, so the file is found by its name.
function Find-KeptFiles([string]$Target, [string[]]$Key) {
    $sub = @{ 'Block' = 'Blocks'; 'PLC data type' = 'Types'; 'Tag table' = 'Tags' }[$Key[0]]
    if (-not $sub) { return $null }
    $dir = Join-Path (Join-Path $Target (Get-SafeName $Key[1])) $sub
    if (-not (Test-Path -LiteralPath $dir)) { return $null }
    $name = Get-SafeName $Key[3]
    $hits = @(Get-ChildItem -LiteralPath $dir -Recurse -File -Filter "$name.xml" | Where-Object { $_.Name -eq "$name.xml" })
    if ($hits.Count -ne 1) { return $null }
    $xml = $hits[0].FullName.Substring($Target.Length).TrimStart('\')
    $src = ''
    foreach ($ext in @('.scl', '.awl', '.db', '.udt')) {
        $s = [IO.Path]::ChangeExtension($hits[0].FullName, $ext)
        if (Test-Path -LiteralPath $s) { $src = $s.Substring($Target.Length).TrimStart('\'); break }
    }
    return @{ Xml = $xml; Src = $src }
}

function Join-CsvRow([string[]]$Fields) {
    return (($Fields | ForEach-Object { '"' + $_.Replace('"', '""') + '"' }) -join ',')
}

function Restore-Index([string]$ExportDir, $Restored) {
    if ($Restored.Index) { Write-Text (Join-Path $ExportDir 'index.csv') $Restored.Index.Text $Restored.Index.Bom }
}

# What the export log says about the HMI part (--hmi) of the n-th archive (0-based) of one
# TiaPortalExport run. The HMI is not in index.csv, so this is the only place that tells
# whether it was exported completely: each WinCC Unified device ends with "HMI done in",
# and failures are FAIL lines.
# If TIA Portal stops while the HMI is read, TiaPortalExport starts it again, retrieves the
# same archive again (the same "Retrieving archive" line once more, not a new archive),
# prints the unfinished device again and goes on; the places it then skips are listed as
# "Skipped (reading it stops TIA Portal): ..." (Skipped, Restarts).
function Get-HmiResult([string[]]$LogLines, [int]$Index) {
    $r = @{ Complete = $false; Fails = @(); Skipped = @(); Restarts = 0 }
    $starts = @()
    $prev = $null
    for ($i = 0; $i -lt $LogLines.Count; $i++) {
        if ($LogLines[$i] -match '^(Retrieving archive|Opening) ') {
            if ($LogLines[$i] -ne $prev) { $starts += $i }   # each archive has its own file name
            $prev = $LogLines[$i]
        }
    }
    if ($Index -ge $starts.Count) { $r.Fails = @('the archive was not exported'); return $r }
    $end = $LogLines.Count
    if ($Index + 1 -lt $starts.Count) { $end = $starts[$Index + 1] }
    $started = $false; $current = $null
    $devices = New-Object 'System.Collections.Generic.HashSet[string]'
    $finished = New-Object 'System.Collections.Generic.HashSet[string]'
    for ($i = $starts[$Index]; $i -lt $end; $i++) {
        $l = $LogLines[$i]
        if ($l -eq 'No HMI devices in this project.') { $started = $true }
        elseif ($l -match "^HMI '(.*)' \(WinCC Unified\)$") { $current = $Matches[1]; $null = $devices.Add($current); $started = $true }
        elseif ($l -match "^HMI '.*' \(.*\): only WinCC Unified is supported") { $started = $true }   # classic HMI: not exported
        elseif ($l -match '^  HMI done in ') { if ($current) { $null = $finished.Add($current) } }
        elseif ($l -match '^Starting TIA Portal again') { $r.Restarts++ }
        elseif ($l -match '^Skipped \(reading it stops TIA Portal\): (.+)$') { $r.Skipped += $Matches[1].Trim() }
        elseif ($l.StartsWith('FAIL ') -and ($started -or $l.StartsWith('FAIL HMI'))) { $r.Fails += $l.Trim() }
    }
    $r.Complete = $started -and $finished.Count -eq $devices.Count -and $r.Fails.Count -eq 0
    if (-not $r.Complete -and $r.Fails.Count -eq 0) { $r.Fails = @('the HMI export did not finish') }
    return $r
}

# An incomplete HMI export: the HMI files it doesn't have are taken from the previous
# version, so the history doesn't show them as deleted (and added again next time).
# Returns the kept files, relative to the repository folder.
function Restore-HmiFiles([string]$Target, [string]$ExportDir) {
    $kept = @()
    $prev = Join-Path $Target 'HMI'
    if (-not (Test-Path -LiteralPath $prev)) { return , $kept }
    foreach ($f in Get-ChildItem -LiteralPath $prev -Recurse -File) {
        $rel = $f.FullName.Substring($Target.Length).TrimStart('\')
        $dst = Join-Path $ExportDir $rel
        if (Test-Path -LiteralPath $dst) { continue }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dst) | Out-Null
        Copy-Item -LiteralPath $f.FullName -Destination $dst
        $kept += ($rel -replace '\\', '/')
    }
    return , $kept
}

function Normalize-Export([string]$Dir) {
    $log = Join-Path $Dir 'Hardware_export.log'
    if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log -Force }
    $aml = Join-Path $Dir 'Hardware.aml'
    if (Test-Path -LiteralPath $aml) { Normalize-Aml $aml }
    $index = Join-Path $Dir 'index.csv'
    if (Test-Path -LiteralPath $index) { Normalize-Index $index }
    # NameData.yml next to an HMI tag table: TIA Portal's internal ID table of HMI runtime
    # types, written for some tables only and in a different order each time. Not project data.
    $hmi = Join-Path $Dir 'HMI'
    if (Test-Path -LiteralPath $hmi) {
        Get-ChildItem -LiteralPath $hmi -Recurse -File -Filter 'NameData.yml' | Where-Object { $_.Name -eq 'NameData.yml' } | Remove-Item -Force
    }
    $n = 0
    foreach ($xml in Get-ChildItem -LiteralPath $Dir -Recurse -File -Filter '*.xml') {
        Normalize-SimaticXml $xml.FullName
        $n++
    }
    return $n
}

# ---------------------------------------------------------------------------------------
# git

# Runs git in a folder and returns its output lines; throws on failure unless -AllowFail.
# The exit code is in $script:GitExit.
function Invoke-Git([string]$Repo, [string[]]$GitArgs, [switch]$AllowFail) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'   # git writes progress and hints to stderr
    try { $out = @(& git -C $Repo @GitArgs 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $old }
    $script:GitExit = $LASTEXITCODE
    if ($script:GitExit -ne 0 -and -not $AllowFail) {
        throw ("git {0} failed ({1}): {2}" -f ($GitArgs -join ' '), $script:GitExit, ($out -join ' | '))
    }
    return , $out
}

function Test-GitRef([string]$Repo, [string]$Ref) {
    $null = Invoke-Git $Repo @('rev-parse', '--verify', '-q', $Ref) -AllowFail
    return $script:GitExit -eq 0
}

function Initialize-Repo($P) {
    $repo = $P.Repo
    if (-not (Test-Path -LiteralPath (Join-Path $repo '.git'))) {
        if ((Test-Path -LiteralPath $repo) -and @(Get-ChildItem -LiteralPath $repo -Force).Count -gt 0) {
            throw "The repository folder exists but is not a git repository and is not empty: $repo"
        }
        if ($P.Remote) {
            Write-Log "Cloning $($P.Remote) into $repo"
            $parent = Split-Path -Parent $repo
            New-Item -ItemType Directory -Force -Path $parent | Out-Null
            $null = Invoke-Git $parent @('clone', $P.Remote, $repo)
        } else {
            Write-Log "Creating a new git repository in $repo"
            New-Item -ItemType Directory -Force -Path $repo | Out-Null
            $null = Invoke-Git $repo @('init')
        }
    }
    # Keep the exported files exactly as TIA Portal wrote them.
    $null = Invoke-Git $repo @('config', 'core.autocrlf', 'false')
    $null = Invoke-Git $repo @('config', 'core.quotepath', 'false')
    $null = Invoke-Git $repo @('config', 'core.longpaths', 'true')
    if ($P.CommitName) { $null = Invoke-Git $repo @('config', 'user.name', $P.CommitName) }
    if ($P.CommitEmail) { $null = Invoke-Git $repo @('config', 'user.email', $P.CommitEmail) }
    if (-not (Test-GitRef $repo 'HEAD')) { $null = Invoke-Git $repo @('symbolic-ref', 'HEAD', "refs/heads/$($P.Branch)") }
    if ($P.Remote) {
        $remotes = Invoke-Git $repo @('remote')
        if ($remotes -notcontains 'origin') { $null = Invoke-Git $repo @('remote', 'add', 'origin', $P.Remote) }
    }
}

# SHA-256 of every archive already committed (from the commit trailers).
function Get-CommittedHashes([string]$Repo) {
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    if (-not (Test-GitRef $Repo 'HEAD')) { return , $set }
    $lines = Invoke-Git $Repo @('log', '--format=%(trailers:key=Archive-SHA256,valueonly)')
    foreach ($line in $lines) {
        $v = $line.Trim()
        if ($v) { [void]$set.Add($v) }
    }
    return , $set
}

function Push-Repo($P) {
    if (-not $P.Remote -or -not $P.Push) { return }
    $repo = $P.Repo
    if (-not (Test-GitRef $repo 'HEAD')) { return }
    $local = (Invoke-Git $repo @('rev-parse', 'HEAD'))[0]
    $remoteRef = "refs/remotes/origin/$($P.Branch)"
    if ((Test-GitRef $repo $remoteRef) -and (Invoke-Git $repo @('rev-parse', $remoteRef))[0] -eq $local) { return }
    Write-Log "Pushing to $($P.Remote)"
    $out = Invoke-Git $repo @('push', 'origin', "HEAD:refs/heads/$($P.Branch)", '--tags') -AllowFail
    if ($script:GitExit -ne 0) {
        Write-Log ("Push failed, trying again next time: " + ($out -join ' | ')) 'WARN'
        return
    }
    # Some git versions don't update the remote-tracking branch for a HEAD:<ref> push.
    $null = Invoke-Git $repo @('update-ref', $remoteRef, $local)
    Write-Log 'Pushed.'
}

# ---------------------------------------------------------------------------------------
# Archives

# Local cache of SHA-256 by name, size and time, so files are hashed only once.
function Get-ArchiveHash($File, $Cache) {
    $key = '{0}|{1}|{2}' -f $File.Name, $File.Length, $File.LastWriteTimeUtc.Ticks
    if ($Cache.ContainsKey($key)) { return $Cache[$key] }
    $h = (Get-FileHash -LiteralPath $File.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    $Cache[$key] = $h
    return $h
}

function Get-Candidates($P, [bool]$IncludeBackfill) {
    $folders = @($P.Source)
    if ($IncludeBackfill) {
        foreach ($b in $P.BackfillFolders) { $folders += (Join-Path $P.Source $b) }
    }
    $files = @()
    foreach ($folder in $folders) {
        if (-not (Test-Path -LiteralPath $folder)) { Write-Log "Folder not found: $folder" 'WARN'; continue }
        $files += @(Get-ChildItem -LiteralPath $folder -File -Filter '*.zap18')
    }
    if ($P.Exclude.Count -gt 0) {
        $files = @($files | Where-Object { $f = $_; -not ($P.Exclude | Where-Object { $f.Name -like $_ }) })
    }
    return , @($files | Sort-Object LastWriteTimeUtc, Name)
}

function Get-TagName([string]$Repo, [string]$BaseName) {
    $tag = ($BaseName -replace '[^A-Za-z0-9._-]+', '_').Trim('.', '_', '-')
    if (-not $tag) { $tag = 'archive' }
    $name = $tag
    $i = 2
    while (Test-GitRef $Repo "refs/tags/$name") { $name = "$tag-$i"; $i++ }
    return $name
}

# Runs TiaPortalExport.exe for (archive, output folder) pairs. Returns the exit code.
function Invoke-Exporter($Settings, [object[]]$Pairs, [string]$LogPath, [bool]$Hmi) {
    $argList = @()
    if ($Hmi) { $argList += '--hmi' }
    foreach ($pair in $Pairs) { $argList += ('"' + $pair[0] + '"'); $argList += ('"' + $pair[1] + '"') }
    Write-Log ("Running TiaPortalExport for {0} archive(s); starting TIA Portal takes a minute or two" -f $Pairs.Count)
    $err = $LogPath + '.err'
    $p = Start-Process -FilePath $Settings.Exporter -ArgumentList ($argList -join ' ') -NoNewWindow -PassThru `
        -RedirectStandardOutput $LogPath -RedirectStandardError $err
    $null = $p.Handle   # needed to read ExitCode later in Windows PowerShell
    $timeoutMs = [int]$Settings.ExportTimeoutMinutes * 60000 * $Pairs.Count
    if (-not $p.WaitForExit($timeoutMs)) {
        Write-Log "TiaPortalExport did not finish within the time limit, stopping it" 'ERROR'
        try { $p.Kill() } catch { }
        return -1
    }
    $p.WaitForExit()
    if ((Test-Path -LiteralPath $err) -and (Get-Item -LiteralPath $err).Length -gt 0) {
        [IO.File]::AppendAllText($LogPath, [IO.File]::ReadAllText($err))
    }
    Remove-Item -LiteralPath $err -Force -ErrorAction SilentlyContinue
    return $p.ExitCode
}

# For the HMI tag export, TIA Portal starts ItLikeEs.Server.exe with the export folder as its
# project folder, and leaves it running after TIA Portal has closed. It holds the export log
# open (an inherited handle) and the export folder, so it is stopped after each export. Only
# helpers that work in our own work folder are stopped, never one of a TIA Portal you use.
function Stop-ExportHelpers([string]$Folder) {
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='ItLikeEs.Server.exe'" -ErrorAction SilentlyContinue |
               Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($Folder, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
    foreach ($p in $procs) {
        Write-Log "Stopping ItLikeEs.Server ($($p.ProcessId)), which TIA Portal left running after the HMI tag export"
        try {
            Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop
            Wait-Process -Id $p.ProcessId -Timeout 15 -ErrorAction SilentlyContinue
        } catch { Write-Log "Could not stop it: $($_.Exception.Message)" 'WARN' }
    }
}

# The object an exported file belongs to, as the commit message names it; $null for files
# that are not listed (documents, index.csv, ...). Paths relative to the export, with /.
function Get-ObjectName([string]$Path) {
    if ($Path -eq 'Hardware.aml') { return 'hardware configuration' }
    if ($Path -match '^[^/]+/(Blocks|Types|Tags)/.+\.xml$') { return $Path.Substring(0, $Path.Length - 4) }
    if ($Path -match '^HMI/[^/]+/Tags\.json$') { return $null }       # the same tags as the tag tables
    if ($Path -match '^(HMI/[^/]+/Tags/.+)/[^/]+\.hmi\.yml$') { return $Matches[1] }   # HMI tag table (a folder)
    if ($Path -match '^HMI/.+\.json$') { return $Path.Substring(0, $Path.Length - 5) }   # screen, alarms, ...
    return $null
}

# One line per changed block, data type, tag table, the hardware, and HMI screen, HMI tag
# table and other HMI part.
# $HmiOff: the HMI is not exported (any more); its deleted files are one line, not one per screen.
function Get-ChangeSummary([string]$Repo, [string]$Sub, [bool]$HmiOff = $false) {
    $lines = @()
    $hmiGone = $false
    $scope = '.'
    $prefix = ''
    if ($Sub) { $scope = $Sub; $prefix = ($Sub.TrimEnd('/', '\') -replace '\\', '/') + '/' }
    $status = Invoke-Git $Repo @('diff', '--cached', '--name-status', '-M', '--', $scope)
    $words = @{ 'A' = 'added'; 'D' = 'deleted'; 'M' = 'changed'; 'R' = 'renamed'; 'C' = 'copied'; 'T' = 'changed' }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($s in $status) {
        $cols = $s -split "`t"
        $code = $cols[0].Substring(0, 1)
        $path = $cols[$cols.Count - 1]
        if ($prefix -and $path.StartsWith($prefix)) { $path = $path.Substring($prefix.Length) }
        if ($HmiOff -and $code -eq 'D' -and $path.StartsWith('HMI/')) { $hmiGone = $true; continue }
        $obj = Get-ObjectName $path
        if (-not $obj) { continue }
        if ($code -eq 'R') {
            $from = $cols[1]
            if ($prefix -and $from.StartsWith($prefix)) { $from = $from.Substring($prefix.Length) }
            $from = Get-ObjectName $from
            if ($from -and $from -ne $obj) { $obj = "$from -> $obj" }
        }
        $line = '  {0,-8} {1}' -f $words[$code], $obj
        if ($seen.Add($line)) { $lines += $line }   # an HMI tag table has two files
    }
    if ($hmiGone) { $lines += '  deleted  HMI (the HMI is no longer exported)' }
    return , $lines
}

# Lines added to ChangeLog.txt since the last commit.
function Get-ChangeLogLines([string]$Repo, [string]$RelPath) {
    $out = Invoke-Git $Repo @('diff', '--cached', '--no-color', '-U0', '--', $RelPath) -AllowFail
    $added = New-Object System.Collections.Generic.List[string]
    foreach ($l in $out) {
        if ($l.StartsWith('+') -and -not $l.StartsWith('+++')) { $added.Add(('  ' + $l.Substring(1)).TrimEnd()) }
    }
    while ($added.Count -gt 0 -and $added[0] -eq '') { $added.RemoveAt(0) }
    while ($added.Count -gt 0 -and $added[$added.Count - 1] -eq '') { $added.RemoveAt($added.Count - 1) }
    return , $added.ToArray()
}

# Refuses to mirror into a folder that holds anything but an earlier export, so a wrong
# "Repo" or "Subfolder" setting can't wipe other files.
function Assert-SafeTarget([string]$Target) {
    if (-not (Test-Path -LiteralPath $Target)) { return }
    if (Test-Path -LiteralPath (Join-Path $Target 'Archive.txt')) { return }
    $other = @(Get-ChildItem -LiteralPath $Target -Force | Where-Object { @('.git', 'README.md', '.gitattributes', '.gitignore') -notcontains $_.Name })
    if ($other.Count -gt 0) {
        throw "Refusing to replace the content of $Target`: it has files that are not from TiaArchiveSync (no Archive.txt)."
    }
}

# Puts one normalized export into the repository and commits it.
function Commit-Export($P, $File, [string]$Hash, [string]$ExportDir, $Extra) {
    $repo = $P.Repo
    $sub = $P.Subfolder
    $target = $repo
    if ($sub) { $target = Join-Path $repo $sub }
    Assert-SafeTarget $target
    $firstCommit = -not (Test-GitRef $repo 'HEAD')
    $sourceName = (Split-Path -Leaf (Split-Path -Parent $P.Source)) + '\' + (Split-Path -Leaf $P.Source)

    $attr = Join-Path $repo '.gitattributes'
    if (-not (Test-Path -LiteralPath $attr)) {
        $a = "# Exported TIA Portal files: keep them byte for byte as exported.`r`n* -text`r`n"
        [IO.File]::WriteAllText($attr, $a, $Utf8NoBom)
    }
    $readme = Join-Path $repo 'README.md'
    if (-not (Test-Path -LiteralPath $readme)) {
        $r = @"
# $($P.Name) PLC program history

Every TIA Portal project archive (.zap18) put into the folder ``$sourceName`` is exported
automatically by TiaArchiveSync and committed here: one commit per archive, tagged with the
archive name. Open a commit, or compare two tags, to see what changed.

- ``Archive.txt``: the archive this version was exported from
- ``ChangeLog.txt``: the change log from the same folder, as it was at that time
- ``<PLC>/Blocks``, ``Types``, ``Tags``: blocks, PLC data types and tag tables as XML; SCL and
  STL blocks, global DBs and data types also as source text
- ``Markdown/``: readable documents, with FBD and LAD networks as SCL-like text
- ``Hardware.aml``: hardware configuration
- ``index.csv``: all exported objects

Export time stamps and the random IDs in Hardware.aml are replaced with fixed values, so
only real changes show up. Know-how protected blocks are listed in index.csv but not exported.
"@
        [IO.File]::WriteAllText($readme, ($r -replace "`r?`n", "`r`n"), $Utf8NoBom)
    }
    # With the HMI export, the README gets a line about the HMI folder (also an existing README);
    # when the HMI export is switched off again, the line is removed.
    $hmiLine = "- ``HMI/``: the WinCC Unified HMI: screens with their items, tag connections and scripts`r`n" +
               "  (JSON), HMI tag tables (TIA Portal's own export), alarms and the other HMI settings"
    $text = [IO.File]::ReadAllText($readme)
    if ($P.Hmi) {
        if (-not $text.Contains('- `HMI/`')) {
            $at = $text.IndexOf('- `Hardware.aml`')
            $eol = -1
            if ($at -ge 0) { $eol = $text.IndexOf("`n", $at) }
            if ($eol -ge 0) { $text = $text.Insert($eol + 1, $hmiLine + "`r`n") }
            else { $text = $text.TrimEnd() + "`r`n`r`n" + $hmiLine + "`r`n" }
            [IO.File]::WriteAllText($readme, $text, $Utf8NoBom)
        }
    } elseif ($text.Contains($hmiLine + "`r`n") -and -not (Test-Path -LiteralPath (Join-Path $ExportDir 'HMI'))) {
        [IO.File]::WriteAllText($readme, $text.Replace($hmiLine + "`r`n", ''), $Utf8NoBom)
    }
    # Since TiaPortalExport also draws FBD networks (Markdown/diagrams), the README says so.
    if (Test-Path -LiteralPath (Join-Path $ExportDir 'Markdown\diagrams')) {
        $text = [IO.File]::ReadAllText($readme)
        $old = "- ``Markdown/``: readable documents, with FBD and LAD networks as SCL-like text`r`n"
        if ($text.Contains($old)) {
            $new = "- ``Markdown/``: readable documents, with FBD and LAD networks as SCL-like text and FBD`r`n" +
                   "  networks also as diagrams (``Markdown/diagrams``)`r`n"
            [IO.File]::WriteAllText($readme, $text.Replace($old, $new), $Utf8NoBom)
        }
    }
    # In the repository root, these belong to the repository, not to the export.
    if (-not $sub) {
        foreach ($k in @('README.md', '.gitattributes', '.gitignore')) {
            $src = Join-Path $repo $k
            if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination (Join-Path $ExportDir $k) -Force }
        }
    }

    $changeLog = Join-Path $P.Source 'ChangeLog.txt'
    if (Test-Path -LiteralPath $changeLog) { Copy-Item -LiteralPath $changeLog -Destination (Join-Path $ExportDir 'ChangeLog.txt') -Force }
    $folder = $sourceName
    if ($File.DirectoryName -ne $P.Source) { $folder += '\' + (Split-Path -Leaf $File.DirectoryName) }
    $info = @(
        "File:     $($File.Name)"
        "Folder:   $folder"
        "Size:     $($File.Length) bytes"
        "Modified: $(Format-Time $File.LastWriteTime)"
        "SHA-256:  $Hash"
    ) -join "`r`n"
    [IO.File]::WriteAllText((Join-Path $ExportDir 'Archive.txt'), $info + "`r`n", $Utf8NoBom)

    # Make the repository folder exactly like the export (robocopy handles long paths).
    New-Item -ItemType Directory -Force -Path $target | Out-Null
    $rc = & robocopy $ExportDir $target /MIR /XD .git /R:2 /W:2 /NFL /NDL /NJH /NJS /NP
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed ($LASTEXITCODE): $($rc -join ' ')" }

    $scope = '.'
    $changeLogRel = 'ChangeLog.txt'
    if ($sub) { $scope = $sub; $changeLogRel = Join-Path $sub 'ChangeLog.txt' }
    $null = Invoke-Git $repo @('add', '-A', '--', $scope, '.gitattributes', 'README.md')

    if ($Reexport -and -not $firstCommit) {
        $null = Invoke-Git $repo @('diff', '--cached', '--quiet') -AllowFail
        if ($script:GitExit -eq 0) { Write-Log "Exported $($File.Name) again: no differences, nothing to commit"; return }
    }

    $msg = New-Object System.Collections.Generic.List[string]
    $msg.Add($File.BaseName)
    $msg.Add('')
    if ($Reexport) {
        $msg[0] = "$($File.BaseName) exported again"
        $msg.Add('The same archive as before, exported again with the current export settings (for')
        $msg.Add('example with the HMI, or with a new TiaPortalExport version). The project did not')
        $msg.Add('change; the differences come from the export.')
        $msg.Add('')
    }
    $changes = Get-ChangeSummary $repo $sub (-not $P.Hmi)
    $what = 'blocks, data types, tag tables or hardware'
    if ($P.Hmi) { $what = 'blocks, data types, tag tables, hardware or HMI' }
    if ($firstCommit) {
        $msg.Add("First version in this repository ($($changes.Count) objects).")
    } elseif ($changes.Count -eq 0) {
        $msg.Add("No changes in $what.")
    } else {
        $msg.Add('Changes:')
        $max = 60
        foreach ($c in ($changes | Select-Object -First $max)) { $msg.Add($c) }
        if ($changes.Count -gt $max) { $msg.Add("  ... and $($changes.Count - $max) more") }
    }
    $max = 60
    if ($Extra.Kept.Count -gt 0) {
        $msg.Add('')
        $msg.Add('Could not be exported from this archive (inconsistent, e.g. not compiled);')
        $msg.Add('the files show the previous version:')
        foreach ($c in ($Extra.Kept | Select-Object -First $max)) { $msg.Add('  ' + $c) }
        if ($Extra.Kept.Count -gt $max) { $msg.Add("  ... and $($Extra.Kept.Count - $max) more") }
    }
    if ($Extra.Missing.Count -gt 0) {
        $msg.Add('')
        $msg.Add('Could not be exported from this archive, no earlier version to show:')
        foreach ($c in ($Extra.Missing | Select-Object -First $max)) { $msg.Add('  ' + $c) }
        if ($Extra.Missing.Count -gt $max) { $msg.Add("  ... and $($Extra.Missing.Count - $max) more") }
    }
    if ($Extra.HmiFails.Count -gt 0) {
        $msg.Add('')
        $msg.Add('The HMI export of this archive is incomplete:')
        foreach ($c in ($Extra.HmiFails | Select-Object -First 10)) { $msg.Add('  ' + $c) }
        if ($Extra.HmiFails.Count -gt 10) { $msg.Add("  ... and $($Extra.HmiFails.Count - 10) more") }
        $kept = @()
        foreach ($k in $Extra.HmiKept) {
            $o = Get-ObjectName $k
            if (-not $o) { $o = $k }
            if ($kept -notcontains $o) { $kept += $o }
        }
        if ($kept.Count -gt 0) {
            $msg.Add('These HMI parts show the previous version:')
            foreach ($c in ($kept | Select-Object -First $max)) { $msg.Add('  ' + $c) }
            if ($kept.Count -gt $max) { $msg.Add("  ... and $($kept.Count - $max) more") }
        }
    }
    if ($Extra.HmiSkipped.Count -gt 0) {
        $msg.Add('')
        $msg.Add('Reading these HMI details made TIA Portal stop, so they are left out (marked')
        $msg.Add('"$skipped" in the files):')
        foreach ($c in ($Extra.HmiSkipped | Select-Object -First 10)) { $msg.Add('  ' + $c) }
        if ($Extra.HmiSkipped.Count -gt 10) { $msg.Add("  ... and $($Extra.HmiSkipped.Count - 10) more") }
    }
    if ($Extra.DocsError) {
        $msg.Add('')
        $msg.Add('The Markdown documents could not be made for this archive; Markdown/ shows the')
        $msg.Add('previous ones. ' + $Extra.DocsError)
    }
    if (-not $firstCommit) {
        $logLines = Get-ChangeLogLines $repo $changeLogRel
        if ($logLines.Count -gt 0) {
            $msg.Add('')
            $msg.Add('ChangeLog.txt:')
            foreach ($l in ($logLines | Select-Object -First 30)) { $msg.Add($l) }
        }
    }
    $msg.Add('')
    $msg.Add("Archive-File: $($File.Name)")
    $msg.Add("Archive-SHA256: $Hash")
    $msgFile = Join-Path $script:WorkDir 'commit-message.txt'
    [IO.File]::WriteAllText($msgFile, ($msg -join "`n") + "`n", $Utf8NoBom)

    if ($Reexport) {
        # Dated now (it is a new export), not tagged (the archive already has its tag).
        $null = Invoke-Git $repo @('commit', '-q', '--cleanup=verbatim', '-F', $msgFile)
        Write-Log ("Committed {0} exported again ({1} changed objects)" -f $File.Name, $changes.Count)
        return
    }
    # Author date = when the archive was made, so the history shows the archive dates.
    $env:GIT_AUTHOR_DATE = Format-Time $File.LastWriteTime "yyyy-MM-dd'T'HH':'mm':'sszzz"
    try {
        $null = Invoke-Git $repo @('commit', '-q', '--allow-empty', '--cleanup=verbatim', '-F', $msgFile)
    } finally { Remove-Item Env:\GIT_AUTHOR_DATE -ErrorAction SilentlyContinue }
    $tag = Get-TagName $repo $File.BaseName
    $null = Invoke-Git $repo @('tag', $tag)
    Write-Log ("Committed {0} as tag {1} ({2} changed objects)" -f $File.Name, $tag, $changes.Count)
}

# ---------------------------------------------------------------------------------------
# State: archive hashes, and failed attempts so a broken archive is not retried constantly.

function Read-State([string]$Path) {
    $state = @{ Hashes = @{}; Failures = @{} }
    if (Test-Path -LiteralPath $Path) {
        $j = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
        if ($j.PSObject.Properties['Hashes']) { foreach ($p in $j.Hashes.PSObject.Properties) { $state.Hashes[$p.Name] = $p.Value } }
        if ($j.PSObject.Properties['Failures']) {
            foreach ($p in $j.Failures.PSObject.Properties) {
                $state.Failures[$p.Name] = @{ Attempts = [int]$p.Value.Attempts; Last = [datetime]$p.Value.Last; Error = [string]$p.Value.Error; File = [string]$p.Value.File }
            }
        }
    }
    return $state
}

function Save-State($State, [string]$Path) {
    $o = @{ Hashes = $State.Hashes; Failures = @{} }
    foreach ($k in $State.Failures.Keys) {
        $f = $State.Failures[$k]
        $o.Failures[$k] = @{ Attempts = $f.Attempts; Last = Format-Time $f.Last 'o'; Error = $f.Error; File = $f.File }
    }
    [IO.File]::WriteAllText($Path, ($o | ConvertTo-Json -Depth 5), $Utf8NoBom)
}

# Retry after 15 min, 30 min, 1 h, ..., then once a day.
function Test-RetryDue($Failure) {
    $minutes = [Math]::Min(1440, 15 * [Math]::Pow(2, [Math]::Max(0, $Failure.Attempts - 1)))
    return ((Get-Date) - $Failure.Last).TotalMinutes -ge $minutes
}

function Add-Failure($State, [string]$Hash, $File, [string]$Message) {
    $f = $State.Failures[$Hash]
    if (-not $f) { $f = @{ Attempts = 0; Last = Get-Date; Error = ''; File = $File.Name } }
    $f.Attempts++
    $f.Last = Get-Date
    $f.Error = $Message
    $State.Failures[$Hash] = $f
    Write-Log ("{0}: {1} (attempt {2})" -f $File.Name, $Message, $f.Attempts) 'ERROR'
}

# ---------------------------------------------------------------------------------------
# Main

function Get-Value($Obj, [string]$Name, $Default) {
    if ($Obj.PSObject.Properties[$Name] -and $null -ne $Obj.$Name -and "$($Obj.$Name)" -ne '') { return $Obj.$Name }
    return $Default
}

function Read-Settings([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { throw "Settings not found: $Path (copy config.example.json to config.json)" }
    $j = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
    # The exporter copy made by update-exporter.cmd; a relative path is next to config.json.
    $exe = [Environment]::ExpandEnvironmentVariables((Get-Value $j 'Exporter' 'exporter\TiaArchiveExport.exe'))
    if (-not [IO.Path]::IsPathRooted($exe)) { $exe = Join-Path (Split-Path -Parent (Resolve-Path -LiteralPath $Path).Path) $exe }
    $s = @{
        Exporter             = $exe
        WorkFolder           = [Environment]::ExpandEnvironmentVariables((Get-Value $j 'WorkFolder' '%LOCALAPPDATA%\TiaArchiveSync'))
        Markdown             = [bool](Get-Value $j 'Markdown' $true)
        ExportTimeoutMinutes = [int](Get-Value $j 'ExportTimeoutMinutes' 60)
        BatchSize            = [int](Get-Value $j 'BackfillBatchSize' 4)
        Hmi                  = [bool](Get-Value $j 'Hmi' $false)
        Projects             = @()
    }
    foreach ($p in $j.Projects) {
        $s.Projects += @{
            Name            = Get-Value $p 'Name' (Split-Path -Leaf $p.Source)
            Source          = $p.Source.TrimEnd('\')
            Repo            = $p.Repo.TrimEnd('\')
            Subfolder       = Get-Value $p 'Subfolder' ''
            Remote          = Get-Value $p 'Remote' ''
            Branch          = Get-Value $p 'Branch' 'main'
            Push            = [bool](Get-Value $p 'Push' $true)
            BackfillFolders = @(Get-Value $p 'BackfillFolders' @('Archive'))
            Exclude         = @(Get-Value $p 'Exclude' @())
            Enabled         = [bool](Get-Value $p 'Enabled' $true)
            Hmi             = [bool](Get-Value $p 'Hmi' $s.Hmi)
            CommitName      = Get-Value $p 'CommitName' ''
            CommitEmail     = Get-Value $p 'CommitEmail' ''
        }
    }
    return $s
}

function Sync-Project($Settings, $P, $State) {
    Write-Log "--- $($P.Name): $($P.Source)"
    $hasRepo = Test-Path -LiteralPath (Join-Path $P.Repo '.git')
    if (-not $List) { Initialize-Repo $P; $hasRepo = $true }
    $committed = New-Object 'System.Collections.Generic.HashSet[string]'
    $lastDate = [datetime]::MinValue
    if ($hasRepo) {
        $committed = Get-CommittedHashes $P.Repo
        if (Test-GitRef $P.Repo 'HEAD') { $lastDate = [datetime]::Parse((Invoke-Git $P.Repo @('log', '-1', '--format=%aI'))[0], $Inv) }
    }
    if ($Reexport) { Export-Again $Settings $P $State; return }

    $todo = @()
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $candidates = Get-Candidates $P $Backfill
    if ($Backfill) { Write-Log "Reading $($candidates.Count) archives (OneDrive downloads online-only files first)" }
    foreach ($file in $candidates) {
        $hash = Get-ArchiveHash $file $State.Hashes
        if ($committed.Contains($hash) -or -not $seen.Add($hash)) { continue }
        # Backfill keeps the history in date order: nothing older than the last commit.
        if ($Backfill -and $file.LastWriteTime -le $lastDate) {
            Write-Log "$($file.Name): older than the last commit, skipped" 'WARN'
            continue
        }
        $f = $State.Failures[$hash]
        if ($f -and -not $List -and -not $Backfill -and -not (Test-RetryDue $f)) {
            Write-Log ("{0}: failed {1} time(s), next try later. Last error: {2}" -f $file.Name, $f.Attempts, $f.Error) 'WARN'
            # Newer archives wait for it (keeps the history in order), but not forever.
            if (-not $Backfill -and $f.Attempts -lt 3) { break }
            continue
        }
        $todo += , @($file, $hash)
    }
    if ($todo.Count -eq 0) {
        Write-Log 'No new archives.'
        if (-not $List) { Push-Repo $P }
        return
    }
    foreach ($t in $todo) { Write-Log ("New archive: {0} ({1:N0} MB, {2})" -f $t[0].Name, ($t[0].Length / 1MB), (Format-Time $t[0].LastWriteTime)) }
    if ($List) { return }

    # Archives exported in one TIA Portal session (each session starts TIA Portal, which
    # takes a minute and may ask whether the program may connect).
    $perSession = 1
    if ($Backfill) {
        $perSession = [Math]::Max(1, $Settings.BatchSize)
        if ($BatchSize -gt 0) { $perSession = $BatchSize }
    }
    $queue = New-Object System.Collections.Generic.List[object]
    foreach ($t in $todo) { $queue.Add($t) }
    $tries = @{}
    while ($queue.Count -gt 0) {
        $n = [Math]::Min($perSession, $queue.Count)
        $batch = @($queue.GetRange(0, $n).ToArray())
        $queue.RemoveRange(0, $n)
        $r = Export-Batch $Settings $P $State $batch $tries
        Save-State $State $script:StatePath
        if ($Backfill) { Push-Repo $P }
        if ($r.Ok) { continue }
        if ($r.Fatal -or -not $Backfill) { break }  # normal mode keeps the order: the next one waits
        # Backfill: the finished exports are committed; the rest gets a new TIA Portal session.
        for ($k = $r.Retry.Count - 1; $k -ge 0; $k--) { $queue.Insert(0, $r.Retry[$k]) }
    }
    Push-Repo $P
}

# -Reexport: exports the archive of the last commit again with the current settings and
# commits the differences, so that switching on "Hmi" or a new exporter version doesn't
# mix into the changes of the next archive.
function Export-Again($Settings, $P, $State) {
    if (-not (Test-GitRef $P.Repo 'HEAD')) { Write-Log 'No commits yet, nothing to export again.' 'WARN'; return }
    $hash = "$((Invoke-Git $P.Repo @('log', '-1', '--format=%(trailers:key=Archive-SHA256,valueonly)'))[0])".Trim()
    if (-not $hash) { throw 'The last commit has no Archive-SHA256 trailer.' }
    $file = $null
    $candidates = Get-Candidates $P $true
    foreach ($c in $candidates) { if ((Get-ArchiveHash $c $State.Hashes) -eq $hash) { $file = $c; break } }
    if (-not $file) { throw "The archive of the last commit (SHA-256 $hash) is not in $($P.Source) or its backfill folders." }
    Write-Log "Exporting the archive of the last commit again: $($file.Name)"
    if ($List) { return }
    try {
        $r = Export-Batch $Settings $P $State @(, @($file, $hash)) @{}
        $f = $State.Failures[$hash]
        if ($f) { throw "exporting $($file.Name) again failed: $($f.Error)" }
        if (-not $r.Ok) { throw "exporting $($file.Name) again failed, see the log" }
    } finally {
        $State.Failures.Remove($hash)   # the archive itself is committed already; nothing to retry later
    }
    Push-Repo $P
}

# Normalizes one finished export, writes its documents and commits it. $Hmi: what the
# export log says about the HMI part (Get-HmiResult), $null without --hmi.
function Complete-Export($Settings, $P, $State, $File, [string]$Hash, [string]$Out, [string]$ExportLog, $Hmi) {
    try {
        if (-not (Test-Path -LiteralPath (Join-Path $Out 'index.csv'))) { throw 'the export has no index.csv' }
        $count = Normalize-Export $Out
        Write-Log "Normalized $count XML files of $($File.Name)"
        $target = $P.Repo
        if ($P.Subfolder) { $target = Join-Path $P.Repo $P.Subfolder }
        $extra = Restore-FailedObjects $target $Out
        $extra.DocsError = ''
        $extra.HmiFails = @()
        $extra.HmiKept = @()
        $extra.HmiSkipped = @()
        if ($extra.Kept.Count + $extra.Missing.Count -gt 0) {
            Write-Log ("{0} object(s) could not be exported from {1}; {2} kept from the previous version" -f ($extra.Kept.Count + $extra.Missing.Count), $File.Name, $extra.Kept.Count) 'WARN'
        }
        if ($Hmi -and -not $Hmi.Complete) {
            $extra.HmiFails = @($Hmi.Fails)
            $kept = Restore-HmiFiles $target $Out
            $extra.HmiKept = $kept
            Write-Log ("The HMI export of {0} is incomplete ({1}); {2} HMI file(s) kept from the previous version" -f $File.Name, $Hmi.Fails[0], $extra.HmiKept.Count) 'WARN'
        }
        if ($Hmi -and $Hmi.Restarts -gt 0) {
            Write-Log ("TIA Portal stopped {0} time(s) while reading the HMI of {1} and was started again" -f $Hmi.Restarts, $File.Name) 'WARN'
        }
        if ($Hmi -and $Hmi.Skipped.Count -gt 0) {
            $extra.HmiSkipped = @($Hmi.Skipped)
            Write-Log ("HMI details skipped in {0} because reading them stops TIA Portal: {1}" -f $File.Name, ($Hmi.Skipped -join '; ')) 'WARN'
        }
        if ($Settings.Markdown) {
            # Written after normalizing, so the documents don't show the export time either.
            $docOut = @(& $Settings.Exporter docs --markdown $Out 2>&1 | ForEach-Object { "$_" })
            $docCode = $LASTEXITCODE
            try { [IO.File]::AppendAllText($ExportLog, "`r`n" + ($docOut -join "`r`n") + "`r`n") }
            catch { Write-Log "Could not add the documents' output to $ExportLog`: $($_.Exception.Message)" 'WARN' }
            if ($docCode -ne 0) {
                $extra.DocsError = (@($docOut | Where-Object { $_ -match 'ERROR' }) + @('exit code ' + $docCode))[0].Trim()
                Write-Log "Markdown documents failed for $($File.Name), keeping the previous ones: $($extra.DocsError)" 'WARN'
                $md = Join-Path $Out 'Markdown'
                if (Test-Path -LiteralPath $md) { Remove-Item -LiteralPath $md -Recurse -Force }
                $prevMd = Join-Path $target 'Markdown'
                if (Test-Path -LiteralPath $prevMd) {
                    $null = & robocopy $prevMd $md /MIR /R:2 /W:2 /NFL /NDL /NJH /NJS /NP
                    if ($LASTEXITCODE -ge 8) { throw "robocopy of the previous Markdown failed ($LASTEXITCODE)" }
                }
            }
        }
        Restore-Index $Out $extra
        Commit-Export $P $File $Hash $Out $extra
        $State.Failures.Remove($Hash)
    } catch {
        Add-Failure $State $Hash $File ("commit failed: " + $_.Exception.Message)
        throw
    }
}

# Exports a list of (file, hash) in one TIA Portal session and commits each.
# Returns Ok; if not Ok: Fatal (TIA Portal didn't start; stop) and Retry (archives to try
# again in a new session: the one that failed, once more, and the ones after it).
function Export-Batch($Settings, $P, $State, [object[]]$Batch, $Tries) {
    $stage = Join-Path $script:WorkDir 'stage'
    Stop-ExportHelpers $stage
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    $pairs = @()
    $items = @()
    $n = 0
    foreach ($b in $Batch) {
        $file = $b[0]; $hash = $b[1]; $n++
        $copy = Join-Path $stage ("{0}_{1}" -f $n, $file.Name)
        Write-Log "Copying $($file.Name) to the work folder"
        try {
            Copy-Item -LiteralPath $file.FullName -Destination $copy -Force
            $now = Get-Item -LiteralPath $file.FullName
            if ($now.Length -ne $file.Length -or $now.LastWriteTimeUtc -ne $file.LastWriteTimeUtc -or (Get-Item -LiteralPath $copy).Length -ne $file.Length) {
                Write-Log "$($file.Name) is still being written or synced; trying again next time" 'WARN'
                continue
            }
        } catch {
            Add-Failure $State $hash $file ("copy failed: " + $_.Exception.Message)
            continue
        }
        $out = Join-Path $stage ("{0}_export" -f $n)
        $pairs += , @($copy, $out)
        $items += , @($file, $hash, $out, $null)
    }
    if ($pairs.Count -eq 0) { return @{ Ok = $false; Fatal = $false; Retry = @() } }

    $exportLog = Join-Path $script:WorkDir ("logs\export-{0}-{1}.log" -f $P.Name, (Format-Time (Get-Date) 'yyyyMMdd-HHmmss-fff'))
    $code = Invoke-Exporter $Settings $pairs $exportLog $P.Hmi
    Write-Log "TiaPortalExport exit code $code (log: $exportLog)"
    Stop-ExportHelpers $stage
    $logLines = @(Get-Content -LiteralPath $exportLog -ErrorAction SilentlyContinue)
    if ($P.Hmi) { for ($k = 0; $k -lt $items.Count; $k++) { $items[$k][3] = Get-HmiResult $logLines $k } }
    if ($code -eq 0 -or $code -eq 3) {
        foreach ($it in $items) { Complete-Export $Settings $P $State $it[0] $it[1] $it[2] $exportLog $it[3] }
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
        return @{ Ok = $true }
    }

    $last = @($logLines | Where-Object { $_ -match 'ERROR' } | Select-Object -Last 1)
    $why = "exit code $code"
    if ($last.Count -gt 0) { $why = $last[0].Trim() }
    if (-not ($logLines | Where-Object { $_ -match '^(Retrieving archive|Opening) ' })) {
        # Not one archive was started: TIA Portal didn't start or didn't allow the connection.
        Write-Log "TIA Portal could not be started or refused the connection: $why" 'ERROR'
        foreach ($it in $items) { Add-Failure $State $it[1] $it[0] ("TIA Portal not available: " + $why) }
        return @{ Ok = $false; Fatal = $true; Retry = @() }
    }
    # The archives are exported in order and each finished export has its index.csv; the
    # first one without it failed, the ones after it were not started.
    $i = 0
    while ($i -lt $items.Count -and (Test-Path -LiteralPath (Join-Path $items[$i][2] 'index.csv'))) {
        Complete-Export $Settings $P $State $items[$i][0] $items[$i][1] $items[$i][2] $exportLog $items[$i][3]
        $i++
    }
    $retry = @()
    if ($i -lt $items.Count) {
        $bad = $items[$i]
        $Tries[$bad[1]] = 1 + [int]$Tries[$bad[1]]
        if ($Tries[$bad[1]] -lt 2 -and $items.Count -gt 1) {
            Write-Log "$($bad[0].Name) failed ($why); trying it once more in a new TIA Portal session" 'WARN'
            $retry += , @($bad[0], $bad[1])
        } else {
            Add-Failure $State $bad[1] $bad[0] ("export failed: " + $why)
        }
        for ($j = $i + 1; $j -lt $items.Count; $j++) { $retry += , @($items[$j][0], $items[$j][1]) }
    }
    return @{ Ok = $false; Fatal = $false; Retry = $retry }
}

if ($MyInvocation.InvocationName -eq '.') { return }  # dot-sourced: only load the functions (tests)

if ($Normalize) {
    $count = Normalize-Export (Resolve-Path -LiteralPath $Normalize).Path
    Write-Host "Normalized $count XML files in $Normalize"
    return
}

# (Not as a parameter default: Windows PowerShell leaves $PSScriptRoot empty there with -File.)
if (-not $Config) { $Config = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'config.json' }
$settings = Read-Settings $Config
$script:WorkDir = $settings.WorkFolder
New-Item -ItemType Directory -Force -Path (Join-Path $script:WorkDir 'logs') | Out-Null
$script:LogFile = Join-Path $script:WorkDir ("logs\sync-{0}.log" -f (Format-Time (Get-Date) 'yyyy-MM'))
$script:StatePath = Join-Path $script:WorkDir 'state.json'

# One run at a time (scheduled task and a manual run).
$mutex = New-Object System.Threading.Mutex($false, 'Local\TiaArchiveSync')
$haveLock = $false
try { $haveLock = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $haveLock = $true }
if (-not $haveLock) { Write-Host 'TiaArchiveSync is already running.'; exit 0 }

$exitCode = 0
try {
    if (-not (Test-Path -LiteralPath $settings.Exporter)) { throw "TiaPortalExport.exe not found: $($settings.Exporter)" }
    if ($Reexport -and $Backfill) { throw '-Reexport and -Backfill can''t be used together.' }
    $state = Read-State $script:StatePath
    # "Enabled": false keeps a machine out of the regular runs (e.g. until its history is
    # filled in with -Backfill -Project <name>); naming it with -Project runs it anyway.
    $projects = @($settings.Projects | Where-Object { ($Project -and $_.Name -eq $Project) -or (-not $Project -and $_.Enabled) })
    if ($Project -and $projects.Count -eq 0) { throw "No project named '$Project' in $Config" }
    foreach ($p in $projects) {
        try { Sync-Project $settings $p $state }
        catch {
            Write-Log ("{0}: {1} (line {2})" -f $p.Name, $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber) 'ERROR'
            $exitCode = 2
        }
        finally { Save-State $state $script:StatePath }
    }
    if ($exitCode -eq 0 -and $state.Failures.Count -gt 0) { $exitCode = 3 }
} catch {
    Write-Log $_.Exception.Message 'ERROR'
    $exitCode = 2
} finally {
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
exit $exitCode
