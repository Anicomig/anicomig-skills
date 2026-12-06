#Requires -Version 5.1
<#
    search-app.ps1 — query the app indexes with conditions.

    Two scopes, kept separate because they are different kinds of thing:
      -Scope app  (default) GUI apps, shortcuts, Store apps
      -Scope env            command-line tools found on %PATH%
      -Scope all            both

    Conditions (all optional, combined with AND):
      -Query <text>      fuzzy name/target match (Chinese supported; aliases expand)
      -Kind <k>          uwp | pkg | lnk | url | uri | exe | file
      -Launch <l>        aumid | lnk | exe | cmd | vbs | ps1 | uri | shell
      -Variant <v>       native | web      <- tells an app from its web/PWA version
      -Source <s>        appsFolder | shortcut | appPaths | path
      -Name <regex>      match the name field only
      -Target <regex>    match the target field only
      -Where <scriptblock>  arbitrary filter over index rows

    Exit codes: 0 found, 2 nothing matched, 1 error.
#>

param(
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
    [string[]]$Query,

    [ValidateSet('app', 'env', 'all', 'apps', 'environment', 'both')]
    [string]$Scope = 'app',

    # -Kind and -Launch both filter the row, but on different fields:
    #   Kind   : the object type      uwp | pkg | lnk | url | uri | exe | file
    #   Launch : how it is started    aumid | lnk | exe | cmd | vbs | ps1 | uri | shell
    # For convenience a launch value passed to -Kind is routed to the launch filter,
    # because that is what callers mean by "kind=cmd" in practice.
    [string]$Kind = '',

    [ValidateSet('', 'aumid', 'lnk', 'exe', 'cmd', 'vbs', 'ps1', 'uri', 'shell')]
    [string]$Launch = '',

    [ValidateSet('', 'native', 'web')]
    [string]$Variant = '',

    [string]$Source = '',
    [string]$Name = '',
    [string]$Target = '',

    [int]$Limit = 20,
    [switch]$Json,
    [switch]$NamesOnly,
    [switch]$NoRebuild,
    [switch]$ShowUrl
)

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '_common.ps1')

$cfg = Get-Config
$paths = Get-DataPaths -Config $cfg
$q = ($Query -join ' ').Trim()

if (-not $NoRebuild -and (Test-IndexNeedsBuild -DataPaths $paths -Scope $Scope -Config $cfg)) {
    $null = Invoke-IndexBuild -Scope $Scope
}

$lines = @(Get-IndexRawLines -DataPaths $paths -Scope $Scope)
if (@($lines).Count -eq 0) {
    Write-Output ("no index for scope '$Scope'; run build-index.ps1 -Scope $Scope")
    exit 1
}

# ---------- text terms (query + configured aliases) ----------
$needles = @()
if ($q) {
    $needles += $q.ToLowerInvariant()
    if ($cfg.aliases) {
        foreach ($prop in $cfg.aliases.PSObject.Properties) {
            if ($prop.Name -like "*$q*" -or $q -like "*$($prop.Name)*") {
                foreach ($v in @($prop.Value)) { if ($v) { $needles += $v.ToLowerInvariant() } }
            }
        }
    }
    $needles = @($needles | Sort-Object -Unique)
}

# ---------- cheap raw-text prefilter ----------
# Route a launch-style value given to -Kind into the launch filter (see param note).
$launchValues = @('aumid', 'lnk', 'exe', 'cmd', 'vbs', 'ps1', 'uri', 'shell')
if ($Kind -and -not $Launch -and ($launchValues -contains $Kind.ToLowerInvariant())) {
    $Launch = $Kind
    $Kind = ''
}

$kindFilter = $(if ($Kind) { '"kind":"' + [regex]::Escape($Kind) + '"' } else { '' })
$launchFilter = $(if ($Launch) { '"launch":"' + [regex]::Escape($Launch) + '"' } else { '' })
$variantFilter = $(if ($Variant) { '"variant":"' + [regex]::Escape($Variant) + '"' } else { '' })
$sourceFilter = $(if ($Source) { '"source":"' + [regex]::Escape($Source) + '"' } else { '' })

$rows = @()
foreach ($line in $lines) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }

    if ($kindFilter -and $line -notmatch $kindFilter) { continue }
    if ($launchFilter -and $line -notmatch $launchFilter) { continue }
    if ($variantFilter -and $line -notmatch $variantFilter) { continue }
    if ($sourceFilter -and $line -notmatch $sourceFilter) { continue }

    if ($needles.Count -gt 0) {
        $lline = $line.ToLowerInvariant()
        $ok = $false
        foreach ($n in $needles) { if ($lline.Contains($n)) { $ok = $true; break } }
        if (-not $ok) { continue }
    }

    try { $rows += ($line | ConvertFrom-Json) } catch { }
}

# ---------- precise conditions on parsed rows ----------
if ($Name -or $Target) {
    $rows = @($rows | Where-Object {
            $ok = $true
            if ($Name) { $ok = $ok -and ($_.name -match $Name) }
            if ($Target) { $ok = $ok -and ("$($_.target)" -match $Target) }
            $ok
        })
}

if (@($rows).Count -eq 0) {
    if ($Json) { '[]' } else { Write-Output "no match (scope=$Scope)" }
    exit 2
}

# ---------- group by name + variant so a native app and its PWA stay distinct ----------
$byKey = [ordered]@{}
foreach ($r in $rows) {
    $k = '{0}|{1}' -f $r.name.ToLowerInvariant(), $r.variant
    if (-not $byKey.Contains($k)) { $byKey[$k] = @() }
    $byKey[$k] += $r
}

$summary = foreach ($k in $byKey.Keys) {
    $group = $byKey[$k]
    $best = $group | Sort-Object @{ Expression = { $_.source -eq 'path' } }, @{ Expression = { $_.target.Length } } |
        Select-Object -First 1
    [pscustomobject]@{
        name     = $best.name
        kind     = $best.kind
        launch   = $best.launch
        target   = $best.target
        source   = $best.source
        variant  = $best.variant
        webUrl   = $best.webUrl
        webHost  = $best.webHost
        variants = $group.Count
    }
}

$summary = @($summary | Sort-Object name, variant | Select-Object -First $Limit)

if ($Json) {
    $summary | ConvertTo-Json -Depth 4
    exit 0
}

if ($NamesOnly) {
    foreach ($s in $summary) { Write-Output $s.name }
    exit 0
}

foreach ($s in $summary) {
    $tag = if ($s.variant -eq 'web') { 'web' } else { 'app' }
    $extra = ''
    if ($ShowUrl -and $s.webUrl) { $extra = "`t$($s.webUrl)" }
    $suffix = if ($s.variants -gt 1) { " (+$($s.variants - 1))" } else { '' }
    Write-Output ("{0}`t[{1}/{2}/{3}]{4}{5}`t{6}" -f $s.name, $s.kind, $s.launch, $tag, $suffix, $extra, $s.target)
}
exit 0
