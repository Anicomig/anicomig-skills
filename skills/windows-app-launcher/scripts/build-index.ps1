#Requires -Version 5.1
<#
    build-index.ps1 — build the app indexes.

    TWO separate indexes, because they are different kinds of thing:

      apps.jsonl : GUI applications and shortcuts
                   sources: shell:AppsFolder, .lnk/.url folders, registry App Paths
      env.jsonl  : command-line tools discovered through %PATH%
                   sources: PATH directory scan

    Mixing them was measured to be a mistake: PATH contributed 66.9% of all entries,
    and 75% of those were system32 DLL hosts nobody launches by name.

    Output: <dataDir>/cache/apps.jsonl
            <dataDir>/cache/env.jsonl
            <dataDir>/cache/app-index.meta.json

    Exit codes: 0 ok, 1 error.
#>

param(
    [ValidateSet('app', 'env', 'all')]
    [string]$Scope = 'all',

    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$swTotal = [System.Diagnostics.Stopwatch]::StartNew()

. (Join-Path $PSScriptRoot '_common.ps1')

$cfg = Get-Config
$paths = Get-DataPaths -Config $cfg
$dirs = Get-ShortcutSearchDirs -Config $cfg

# ---------- decide whether a rebuild is needed ----------
$sig = Get-SourceSignature -Config $cfg -ShortcutDirs $dirs
$meta = Get-IndexMeta -DataPaths $paths

$wantApp = $Scope -in 'app', 'all'
$wantEnv = $Scope -in 'env', 'all'

$appFresh = $meta -and (Test-Path -LiteralPath $paths.AppIndexPath) -and
    $meta.signature -eq $sig -and
    (((Get-Date) - [datetime]$meta.builtAt).TotalMinutes -lt $cfg.cacheTtlMinutes) -and
    $meta.hasApp
$envFresh = $meta -and (Test-Path -LiteralPath $paths.EnvIndexPath) -and
    $meta.signature -eq $sig -and
    (((Get-Date) - [datetime]$meta.builtAt).TotalMinutes -lt $cfg.cacheTtlMinutes) -and
    $meta.hasEnv

if (-not $Force -and (-not $wantApp -or $appFresh) -and (-not $wantEnv -or $envFresh)) {
    Write-Output ("indexes are fresh: app={0} env={1} (built {2})" -f $meta.appCount, $meta.envCount, $meta.builtAt)
    exit 0
}

$keepApp = $appFresh -and -not $wantApp
$keepEnv = $envFresh -and -not $wantEnv

# ---------- helpers ----------
function New-Entry {
    # NOTE: the parameter must NOT be named $Args — that is a PowerShell
    # automatic variable holding unbound arguments, so a parameter of that name
    # silently always evaluates to $null and launch arguments would be dropped.
    param($Name, $Kind, $Target, $CmdArgs, $WorkDir, $Source, $Extra)

    if ([string]::IsNullOrWhiteSpace($Name)) { return $null }
    if ([string]::IsNullOrWhiteSpace($Target)) { return $null }
    if (Test-ExcludedName -Name $Name -Config $cfg) { return $null }

    $launch = Get-LaunchKind -Target $Target -HintKind $Kind
    if ($Extra -and $Extra.ContainsKey('launchOverride') -and $Extra['launchOverride']) {
        $launch = $Extra['launchOverride']
    }

    $o = [ordered]@{
        name    = $Name.Trim()
        kind    = $Kind
        launch  = $launch
        target  = $Target
        args    = $(if ($CmdArgs) { [string]$CmdArgs } else { '' })
        workDir = $(if ($WorkDir) { [string]$WorkDir } else { '' })
        source  = $Source
        variant = 'native'
    }
    if ($Extra) {
        foreach ($k in $Extra.Keys) {
            if ($k -eq 'launchOverride') { continue }
            $o[$k] = $Extra[$k]
        }
    }
    return [pscustomobject]$o
}

function Get-Deduped {
    param($Items)
    $priority = @{ appsFolder = 0; shortcut = 1; appPaths = 2; path = 3 }
    $byKey = @{}
    foreach ($e in $Items) {
        # Include variant in the key: a native app and its PWA share a name but
        # are genuinely different launch targets and must both survive.
        $key = ('{0}|{1}|{2}' -f $e.name.ToLowerInvariant(), $e.target.ToLowerInvariant(), $e.variant)
        if (-not $byKey.ContainsKey($key)) { $byKey[$key] = $e; continue }

        $old = $byKey[$key]
        $newHasArgs = ($e.args -and "$($e.args)".Trim() -ne '')
        $oldHasArgs = ($old.args -and "$($old.args)".Trim() -ne '')

        # An entry carrying launch arguments always wins: a shortcut with
        # --disable-gpu encodes a machine-specific fix that a bare AppID does not.
        if ($newHasArgs -and -not $oldHasArgs) { $byKey[$key] = $e; continue }
        if ($oldHasArgs -and -not $newHasArgs) { continue }

        # A .lnk launch beats a resolved exe/AppID launch: it preserves the
        # shortcut's WindowStyle, icon and environment as well as its arguments.
        $newIsLnk = ($e.launch -eq 'lnk')
        $oldIsLnk = ($old.launch -eq 'lnk')
        if ($newIsLnk -and -not $oldIsLnk) { $byKey[$key] = $e; continue }
        if ($oldIsLnk -and -not $newIsLnk) { continue }

        if ($priority[$e.source] -lt $priority[$old.source]) { $byKey[$key] = $e }
    }
    return @($byKey.Values | Sort-Object name)
}

function Write-JsonlIndex {
    param([string]$Path, $Items)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $lines = foreach ($e in $Items) { ($e | ConvertTo-Json -Compress -Depth 4) }
    [System.IO.File]::WriteAllLines($Path, [string[]]$lines, $utf8)
}

# =====================================================================
# PWA detection
# =====================================================================
# Edge-installed web apps appear in shell:AppsFolder with a hostname-derived
# AUMID such as "www.douyin.com-6B43A9D7_pt8tva5bcys20!App", which is
# indistinguishable from a native package name by string shape alone.
# The reliable discriminator is the package Publisher, which for a PWA carries
# a well-known OID and encodes the host (and port) in CN:
#     CN=www.douyin.com, OID.2.25.311729368913984317654407730594956997722=1
# Measured on this machine: exactly 3 of 167 packages matched, all real PWAs.
$script:PwaOid = 'OID.2.25.311729368913984317654407730594956997722'

$pwaPackages = $null
function Get-PwaPackages {
    if ($null -ne $script:pwaPackages) { return $script:pwaPackages }
    $script:pwaPackages = @()
    try {
        $all = @(Get-AppxPackage -ErrorAction SilentlyContinue)
        foreach ($p in $all) {
            if ($p.Publisher -and $p.Publisher -match $script:PwaOid) {
                $host_ = ''
                $m = [regex]::Match($p.Publisher, 'CN=([^,]+)')
                if ($m.Success) { $host_ = $m.Groups[1].Value.Trim() }

                $startUrl = ''
                $manifest = Join-Path $p.InstallLocation 'AppxManifest.xml'
                if (Test-Path -LiteralPath $manifest) {
                    try {
                        $raw = [System.IO.File]::ReadAllText($manifest)
                        $u = [regex]::Match($raw, 'start-url\?([^"<]+)')
                        if ($u.Success) { $startUrl = $u.Groups[1].Value.Trim() }
                    }
                    catch { }
                }
                if (-not $startUrl -and $host_) {
                    if ($host_ -match ':') { $startUrl = 'http://' + $host_ + '/' }
                    else { $startUrl = 'https://' + $host_ + '/' }
                }

                $script:pwaPackages += [pscustomobject]@{
                    Name      = $p.Name
                    Family    = $p.PackageFamilyName
                    Host      = $host_
                    StartUrl  = $startUrl
                    Publisher = $p.Publisher
                }
            }
        }
    }
    catch { }
    return $script:pwaPackages
}

function Get-PwaInfo {
    <#
        Match an AppsFolder AUMID to a known PWA package.
        AUMID form: "<PackageFamilyName>!<EntryPoint>"
    #>
    param([string]$Aumid)

    if (-not $Aumid) { return $null }
    $family = ($Aumid -split '!')[0]
    if (-not $family) { return $null }

    foreach ($p in (Get-PwaPackages)) {
        if ($p.Family -eq $family) { return $p }
    }
    return $null
}

# =====================================================================
# APP INDEX
# =====================================================================
$appEntries = @()

if ($wantApp) {

    # ---- 1) shell:AppsFolder (Store apps + Start-Menu-registered Win32 apps) ----
    if ($cfg.sources.appsFolder) {
        try {
            $shell = New-Object -ComObject Shell.Application
            $folder = $shell.NameSpace('shell:AppsFolder')
            if ($folder) {
                foreach ($item in $folder.Items()) {
                    $raw = $item.Path
                    if ([string]::IsNullOrWhiteSpace($raw)) { continue }

                    # Order matters: a drive path like "D:\..." must NOT be read as a URI.
                    $kind = 'file'
                    if ($raw -match '!') { $kind = 'uwp' }
                    elseif ($raw -match '^[A-Za-z]:\\') { $kind = 'file' }
                    elseif ($raw -match '^\x7B[A-Fa-f0-9\-]+\x7D\\') { $kind = 'file' }
                    elseif ($raw -match '^[a-zA-Z][a-zA-Z0-9+.\-]*:') { $kind = 'uri' }
                    elseif (-not (Test-Path -LiteralPath $raw)) { $kind = 'pkg' }

                    $target = $raw
                    if ($kind -eq 'file' -and (Test-Path -LiteralPath $raw -PathType Leaf)) {
                        $target = (Resolve-Path -LiteralPath $raw).Path
                    }

                    $launchOverride = $(if ($kind -in 'uwp', 'pkg') { 'aumid' } else { '' })

                    $extra = @{
                        aumid          = $(if ($kind -in 'uwp', 'pkg') { $raw } else { '' })
                        launchOverride = $launchOverride
                    }

                    # PWA / Edge web app detection: same name as a native app, but
                    # a web target. Mark it so the user can tell them apart.
                    if ($kind -in 'uwp', 'pkg') {
                        $pwa = Get-PwaInfo -Aumid $raw
                        if ($pwa) {
                            $extra['variant'] = 'web'
                            $extra['webUrl'] = $pwa.StartUrl
                            $extra['webHost'] = $pwa.Host
                        }
                    }

                    $e = New-Entry -Name $item.Name -Kind $kind -Target $target `
                        -CmdArgs '' -WorkDir '' -Source 'appsFolder' -Extra $extra
                    if ($e) { $appEntries += $e }
                }
            }
        }
        catch {
            Write-Warning "appsFolder source failed: $($_.Exception.Message)"
        }
    }

    # ---- 2) shortcuts (.lnk / .url) ----
    if ($cfg.sources.shortcuts) {
        $ws = New-Object -ComObject WScript.Shell

        foreach ($dirInfo in $dirs) {
            $dir = $(if ($dirInfo -is [string]) { $dirInfo } elseif ($dirInfo.PSObject.Properties['Path']) { [string]$dirInfo.Path } else { [string]$dirInfo })
            if (-not $dir) { continue }
            if (Test-ExcludedPath -Path $dir -Config $cfg) { continue }

            $dirLabel = $(if ($dirInfo.PSObject.Properties['Label']) { [string]$dirInfo.Label } else { '' })
            $dirNote = $(if ($dirInfo.PSObject.Properties['Note']) { [string]$dirInfo.Note } else { '' })
            $dirCustom = $(if ($dirInfo.PSObject.Properties['Custom']) { [bool]$dirInfo.Custom } else { $false })

            $files = @()
            foreach ($pattern in '*.lnk', '*.url') {
                try {
                    $files += [System.IO.Directory]::GetFiles($dir, $pattern, [System.IO.SearchOption]::AllDirectories)
                }
                catch { }
            }
            if (-not $files) { continue }

            foreach ($filePath in $files) {
                if (Test-ExcludedPath -Path $filePath -Config $cfg) { continue }

                $baseName = [System.IO.Path]::GetFileNameWithoutExtension($filePath)
                $ext = [System.IO.Path]::GetExtension($filePath)

                # Provenance: which configured folder did this come from, and any
                # annotation the user wrote for it in config.json.
                $prov = @{ dir = $dir }
                if ($dirLabel) { $prov['dirLabel'] = $dirLabel }
                if ($dirNote) { $prov['dirNote'] = $dirNote }
                if ($dirCustom) { $prov['customDir'] = $true }

                if ($ext -ieq '.lnk') {
                    $sc = $null
                    try { $sc = $ws.CreateShortcut($filePath) } catch { }
                    $target = ''
                    if ($sc) { $target = $sc.TargetPath }
                    if ([string]::IsNullOrWhiteSpace($target)) { $target = $filePath }

                    $extra = $prov.Clone()
                    $extra['link'] = $filePath
                    $extra['launchOverride'] = 'lnk'

                    $e = New-Entry -Name $baseName -Kind 'lnk' -Target $target `
                        -CmdArgs $(if ($sc) { $sc.Arguments } else { '' }) `
                        -WorkDir $(if ($sc) { $sc.WorkingDirectory } else { '' }) `
                        -Source 'shortcut' -Extra $extra
                    # Launch through the .lnk itself, not through its resolved target:
                    # starting the exe directly drops the shortcut's own semantics
                    # (WindowStyle, icon, environment) and any arguments it encodes.
                    # Measured: Start-Process <lnk> forwards every argument intact.
                }
                else {
                    # .url shortcut: an Internet Shortcut points at a web address.
                    $webUrl = ''
                    try {
                        $content = [System.IO.File]::ReadAllText($filePath)
                        $m = [regex]::Match($content, 'URL=([^\r\n]+)')
                        if ($m.Success) { $webUrl = $m.Groups[1].Value.Trim() }
                    }
                    catch { }
                    $extra = $prov.Clone()
                    $extra['link'] = $filePath
                    $extra['variant'] = 'web'
                    if ($webUrl) { $extra['webUrl'] = $webUrl }

                    $e = New-Entry -Name $baseName -Kind 'url' -Target $filePath `
                        -CmdArgs '' -WorkDir '' -Source 'shortcut' -Extra $extra
                }
                if ($e) { $appEntries += $e }
            }
        }
    }

    # ---- 3) registry App Paths ----
    if ($cfg.sources.appPaths) {
        $roots = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths'
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths'
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths'
        )
        foreach ($root in $roots) {
            if (-not (Test-Path $root)) { continue }
            try { $keys = @(Get-ChildItem $root -ErrorAction SilentlyContinue) } catch { continue }

            foreach ($k in $keys) {
                $exe = ''
                try { $exe = (Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue).'(default)' } catch { }
                if ([string]::IsNullOrWhiteSpace($exe)) { continue }
                $exe = Expand-EnvPath $exe

                $name = [System.IO.Path]::GetFileNameWithoutExtension($k.PSChildName)
                $e = New-Entry -Name $name -Kind 'exe' -Target $exe -CmdArgs '' -WorkDir '' `
                    -Source 'appPaths' -Extra @{}
                if ($e) { $appEntries += $e }
            }
        }
    }

    $appUnique = Get-Deduped $appEntries
    Write-JsonlIndex -Path $paths.AppIndexPath -Items $appUnique
}

# =====================================================================
# ENV INDEX  (command-line tools on %PATH%)
# =====================================================================
$envEntries = @()

if ($wantEnv) {
    $pathDirs = @(($env:PATH -split ';') | Where-Object { $_ } | ForEach-Object {
            try { if (Test-Path -LiteralPath $_) { $_ } } catch { }
        })

    foreach ($d in $pathDirs) {
        if (Test-ExcludedPath -Path $d -Config $cfg) { continue }
        if (Test-EnvExcludedDir -Dir $d -Config $cfg) { continue }

        try { $exes = @([System.IO.Directory]::GetFiles($d, '*.exe')) }
        catch { continue }
        if (-not $exes) { continue }

        foreach ($x in $exes) {
            $baseName = [System.IO.Path]::GetFileNameWithoutExtension($x)
            if (Test-ExcludedName -Name $baseName -Config $cfg) { continue }
            $e = New-Entry -Name $baseName -Kind 'exe' -Target $x -CmdArgs '' -WorkDir $d `
                -Source 'path' -Extra @{}
            if ($e) { $envEntries += $e }
        }
    }

    $envUnique = Get-Deduped $envEntries
    Write-JsonlIndex -Path $paths.EnvIndexPath -Items $envUnique
}

# ---------- carry over untouched scopes ----------
$appCount = if ($wantApp) { @($appUnique).Count } elseif ($keepApp) { [int]$meta.appCount } else { 0 }
$envCount = if ($wantEnv) { @($envUnique).Count } elseif ($keepEnv) { [int]$meta.envCount } else { 0 }

# ---------- meta ----------
$swTotal.Stop()
$totalMs = [math]::Round($swTotal.Elapsed.TotalMilliseconds, 0)

$metaOut = [ordered]@{
    builtAt      = (Get-Date).ToString('o')
    signature    = $sig
    hasApp       = (Test-Path -LiteralPath $paths.AppIndexPath)
    hasEnv       = (Test-Path -LiteralPath $paths.EnvIndexPath)
    appCount     = $appCount
    envCount     = $envCount
    buildMs      = $totalMs
    builtScope   = $Scope
    shortcutDirs = $dirs.Count
    pwaCount     = @(Get-PwaPackages).Count
    sources      = @{
        appsFolder = [bool]$cfg.sources.appsFolder
        shortcuts  = [bool]$cfg.sources.shortcuts
        appPaths   = [bool]$cfg.sources.appPaths
        env        = [bool]$cfg.sources.env
    }
}
$utf8 = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($paths.MetaPath, ($metaOut | ConvertTo-Json -Depth 4), $utf8)

if ($totalMs -ge $cfg.slowThresholdMs) {
    Write-RunLog -DataPaths $paths -Fields @{
        action = 'build'; scope = $Scope; ms = $totalMs
        app = $appCount; env = $envCount; slow = $true
    }
}

Write-Output ("built scope={0} in {1} ms  app={2} env={3}" -f $Scope, $totalMs, $appCount, $envCount)
if ($wantApp) {
    $appUnique | Group-Object source | ForEach-Object { Write-Output ("  app/{0,-11} {1,5}" -f $_.Name, $_.Count) }
    $pwa = @($appUnique | Where-Object { $_.variant -eq 'web' })
    Write-Output ("  app/web-pwa     {0,5}" -f $pwa.Count)
}
if ($wantEnv) {
    $envUnique | Group-Object source | ForEach-Object { Write-Output ("  env/{0,-11} {1,5}" -f $_.Name, $_.Count) }
}
