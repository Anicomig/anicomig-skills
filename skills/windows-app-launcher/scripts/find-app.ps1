#Requires -Version 5.1
<#
    find-app.ps1 — search the app index by name.

    Scope decides which index is searched:
      -Scope app  (default) GUI apps, shortcuts, Store apps   -> cache/apps.jsonl
      -Scope env            command-line tools on %PATH%      -> cache/env.jsonl
      -Scope all            both, apps first

    Design notes (see SKILL.md "Why an index file, not a log"):
      * Reads the on-disk JSONL index and prefilters raw text, parsing only candidates.
        The agent receives the matching rows (~500 bytes), never the whole index.
      * Rebuilds only the requested scope when stale.
      * If the whole run exceeds slowThresholdMs (default 1500), appends one
        JSONL line to logs/slow-runs.jsonl. Fast runs leave no trace.

    Exit codes: 0 found, 2 nothing matched, 1 error.
#>

param(
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
    [string[]]$Query,

    [ValidateSet('app', 'env', 'all', 'apps', 'environment', 'both')]
    [string]$Scope = 'app',

    [ValidateSet('', 'native', 'web')]
    [string]$Variant = '',

    [string]$Kind = '',
    [int]$Limit = 0,
    [switch]$All,
    [switch]$Json,
    [switch]$NoRebuild
)

$ErrorActionPreference = 'Stop'
$sw = [System.Diagnostics.Stopwatch]::StartNew()

. (Join-Path $PSScriptRoot '_common.ps1')

$cfg = Get-Config
$paths = Get-DataPaths -Config $cfg
$q = ($Query -join ' ').Trim()
if ($Limit -le 0) { $Limit = [int]$cfg.defaultLimit }

$rebuilt = $false

# ---------- ensure index exists / is fresh (only for the requested scope) ----------
if (-not $NoRebuild -and (Test-IndexNeedsBuild -DataPaths $paths -Scope $Scope -Config $cfg)) {
    $null = Invoke-IndexBuild -Scope $Scope
    $rebuilt = $true
}

# ---------- resolve query terms (including configured aliases) ----------
$aliasTerms = @()
if ($q -and $cfg.aliases) {
    foreach ($prop in $cfg.aliases.PSObject.Properties) {
        if ($prop.Name -like "*$q*" -or $q -like "*$($prop.Name)*") {
            $aliasTerms += @($prop.Value)
        }
    }
}

$terms = @($q)
if ($aliasTerms.Count -gt 0) { $terms += $aliasTerms }
$terms = @($terms | Where-Object { $_ } | Sort-Object -Unique)

# ---------- fast prefilter, then parse only candidates ----------
$needles = @($terms | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() })
$rawLines = @(Get-IndexRawLines -DataPaths $paths -Scope $Scope)

$candidateLines = @()
foreach ($line in $rawLines) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }

    if ($Kind -and $line -notmatch ('"kind":"' + [regex]::Escape($Kind) + '"')) { continue }
    if ($Variant -and $line -notmatch ('"variant":"' + [regex]::Escape($Variant) + '"')) { continue }

    if (-not $q) { $candidateLines += $line; continue }

    $lline = $line.ToLowerInvariant()
    foreach ($n in $needles) {
        if ($n -and $lline.Contains($n)) { $candidateLines += $line; break }
    }
}

# If the literal scan found nothing, parse everything once so subsequence
# matches still get a chance.
if (-not $q -or $candidateLines.Count -eq 0) { $candidateLines = $rawLines }

$entries = @()
foreach ($line in $candidateLines) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    try { $entries += ($line | ConvertFrom-Json) } catch { }
}

if (@($entries).Count -eq 0) {
    Write-Output ("index is empty for scope '$Scope'; run build-index.ps1 -Scope $Scope")
    exit 1
}

function Get-Score {
    param($Entry, [string[]]$Terms)

    $name = $Entry.name
    $lname = $name.ToLowerInvariant()
    $target = "$($Entry.target)".ToLowerInvariant()

    $best = 0
    foreach ($t in $Terms) {
        $lt = $t.ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($lt)) { continue }

        if ($lname -eq $lt) { $best = [Math]::Max($best, 100); continue }
        if ($lname.StartsWith($lt)) { $best = [Math]::Max($best, 85); continue }
        if ($lname -like "*$lt*") { $best = [Math]::Max($best, 65); continue }
        if ($target -like "*$lt*") { $best = [Math]::Max($best, 40); continue }

        # A pure-subsequence match on a short unrelated name is almost always noise
        # (query "微信" matching "wlanext" because w-...-e-x-t appears in order).
        if ($lt.Length -ge 3 -and $lname.Length -le ($lt.Length * 3)) {
            $i = 0
            foreach ($ch in $lt.ToCharArray()) {
                $idx = $lname.IndexOf($ch, $i)
                if ($idx -lt 0) { $i = -1; break }
                $i = $idx + 1
            }
            if ($i -gt 0) { $best = [Math]::Max($best, 30) }
        }
    }

    # Prefer real, directly launchable entries over raw PATH exe dumps when scores tie.
    if ($best -gt 0 -and $best -lt 65) {
        if ($Entry.source -eq 'path') { $best -= 10 }
        elseif ($Entry.source -in 'appsFolder', 'shortcut') { $best += 5 }
    }
    return $best
}

$hits = @()
foreach ($e in $entries) {
    if ($Kind -and $e.kind -ne $Kind) { continue }
    if (-not $q) {
        $hits += [pscustomobject]@{ Entry = $e; Score = 50 }
        continue
    }
    $s = Get-Score -Entry $e -Terms $terms
    if ($s -gt 0) { $hits += [pscustomobject]@{ Entry = $e; Score = $s } }
}

# Prefer higher score, then a native program over its web/PWA counterpart
# (when the caller did not explicitly ask for one), then shorter name.
$hits = @($hits | Sort-Object @{ Expression = 'Score'; Descending = $true },
    @{ Expression = { if ($_.Entry.variant -eq 'web') { 1 } else { 0 } }; Ascending = $true },
    @{ Expression = { $_.Entry.name.Length }; Ascending = $true },
    @{ Expression = { $_.Entry.name } })

if (-not $All) { $hits = @($hits | Select-Object -First $Limit) }

$sw.Stop()
$elapsed = [math]::Round($sw.Elapsed.TotalMilliseconds, 0)

# ---------- log only when slow (the 1.5s rule) ----------
if ($elapsed -ge $cfg.slowThresholdMs) {
    Write-RunLog -DataPaths $paths -Fields @{
        action = 'find'; scope = $Scope; query = $q; ms = $elapsed
        hits = @($hits).Count; rebuilt = $rebuilt; entries = @($entries).Count; slow = $true
    }
}

# ---------- output ----------
if (@($hits).Count -eq 0) {
    if ($Json) { '[]' } else { Write-Output "no match for: $q (scope=$Scope)" }
    exit 2
}

if ($Json) {
    $out = foreach ($h in $hits) {
        [ordered]@{
            name    = $h.Entry.name
            kind    = $h.Entry.kind
            launch  = $h.Entry.launch
            target  = $h.Entry.target
            args    = $h.Entry.args
            workDir = $h.Entry.workDir
            source  = $h.Entry.source
            # variant distinguishes a native program from its web/PWA counterpart
            # (e.g. 抖音 douyin.exe vs https://www.douyin.com/). Consumers such as
            # launch-app.ps1 rank on this, so it must survive serialization.
            variant = $(if ($h.Entry.variant) { $h.Entry.variant } else { 'native' })
            webUrl  = $(if ($h.Entry.webUrl) { $h.Entry.webUrl } else { '' })
            # link is the .lnk/.url path. Launch must use it rather than the
            # resolved target so shortcut semantics (and its arguments) survive.
            link    = $(if ($h.Entry.link) { $h.Entry.link } else { '' })
            score   = $h.Score
        }
    }
    $out | ConvertTo-Json -Depth 4
    exit 0
}

foreach ($h in $hits) {
    $e = $h.Entry
    Write-Output ("{0}`t[{1}/{2}]`t{3}" -f $e.name, $e.kind, $e.launch, $e.target)
}
exit 0
