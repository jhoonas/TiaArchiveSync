<#
Copies a TiaPortalExport build to the exporter that TiaArchiveSync runs ("Exporter" in
config.json, by default exporter\TiaArchiveExport.exe next to this script). The scheduled
task uses this copy, so:
  - rebuilding TiaPortalExport doesn't change what the task runs, and the history in the
    repositories isn't affected by work in progress;
  - TIA Portal's Openness whitelist entry for the copy stays valid. TIA Portal asks whether
    the program may connect: "Yes to all" (needs administrator rights) adds it to the
    whitelist, and it doesn't ask again until the copy is updated with this script.
The build that is copied: "ExporterBuild" in config.json, or -From <path>.
#>
param(
    [string]$From = '',
    [string]$To = '',
    [string]$Config = ''
)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $Config) { $Config = Join-Path $here 'config.json' }
$settings = $null
if (Test-Path -LiteralPath $Config) { $settings = [IO.File]::ReadAllText($Config) | ConvertFrom-Json }

# A setting from config.json with %VARIABLES% expanded; a relative path is next to config.json.
function Get-PathSetting([string]$Name, [string]$Default) {
    $v = $Default
    if ($settings -and ($settings.PSObject.Properties.Name -contains $Name) -and $settings.$Name) { $v = [string]$settings.$Name }
    if (-not $v) { return '' }
    $v = [Environment]::ExpandEnvironmentVariables($v)
    if (-not [IO.Path]::IsPathRooted($v)) { $v = Join-Path (Split-Path -Parent $Config) $v }
    return $v
}

if (-not $From) { $From = Get-PathSetting 'ExporterBuild' '' }
if (-not $From) { throw "Which TiaPortalExport.exe should be copied? Set ""ExporterBuild"" in $Config or use -From <path>." }
if (-not (Test-Path -LiteralPath $From)) { throw "Not found: $From" }
if (-not $To) { $To = Get-PathSetting 'Exporter' 'exporter\TiaArchiveExport.exe' }

$dir = Split-Path -Parent $To
New-Item -ItemType Directory -Force -Path $dir | Out-Null
Copy-Item -LiteralPath $From -Destination $To -Force
$exeConfig = $From + '.config'
if (Test-Path -LiteralPath $exeConfig) { Copy-Item -LiteralPath $exeConfig -Destination ($To + '.config') -Force }

# The TiaPortalExport commit it was built from: the git repository the build is in, or a
# TiaPortalExport repository next to one of its parent folders (build output elsewhere).
$commit = ''
for ($d = Split-Path -Parent $From; $d; $d = Split-Path -Parent $d) {
    $repo = $null
    if (Test-Path -LiteralPath (Join-Path $d '.git')) { $repo = $d }
    elseif (Test-Path -LiteralPath (Join-Path $d 'TiaPortalExport\.git')) { $repo = Join-Path $d 'TiaPortalExport' }
    if ($repo) {
        $commit = (& git -C $repo log -1 --format='%h %s' 2>$null)
        if (& git -C $repo status --porcelain 2>$null) { $commit += ' (with uncommitted changes)' }
        break
    }
}
$src = Get-Item -LiteralPath $From
$inv = [Globalization.CultureInfo]::InvariantCulture
$info = @(
    "Copied:  $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss', $inv))"
    "From:    $From"
    "Built:   $($src.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss', $inv))"
    "SHA-256: $((Get-FileHash -LiteralPath $To -Algorithm SHA256).Hash)"
    "Repo:    $commit"
)
[IO.File]::WriteAllLines((Join-Path $dir 'version.txt'), $info)
Write-Host "Copied to $To"
$info | ForEach-Object { Write-Host $_ }
Write-Host ''
Write-Host "The next export asks in TIA Portal whether $(Split-Path -Leaf $To) may connect:"
Write-Host "'Yes to all' (needs administrator rights) stops the question; 'Yes' allows it once."
