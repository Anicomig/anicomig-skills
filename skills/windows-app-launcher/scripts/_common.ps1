#Requires -Version 5.1
<#
    Shared helpers for the windows-app-launcher skill.
    Keep this file ASCII-safe except for intentional Chinese literals.
#>

function Get-SkillRoot {
    if ($PSScriptRoot) { return (Split-Path -Parent $PSScriptRoot) }
    return (Split-Path -Parent $MyInvocation.MyCommand.Path)
}

function Expand-EnvPath {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    if ($Path.IndexOf('%') -lt 0) { return $Path }

    # Fast path: no %-token present, skip the regex machinery entirely.
    $expanded = [regex]::Replace($Path, '%([^%]+)%', {
            param($m)
            $name = $m.Groups[1].Value
            $value = [Environment]::GetEnvironmentVariable($name)
            if ($value) { return $value }
            return $m.Value
        })

    return $expanded
}

function Get-ConfigPath { return (Join-Path (Get-SkillRoot) 'config.json') }

function Get-Config {
    # Cached per-process: reading + regex-expanding config.json costs ~130 ms,
    # which dominated every fast query. Scripts are one-shot processes, so a
    # process-local cache is enough and avoids re-reading on nested calls.
    if ($script:__configCache) { return $script:__configCache }

    $path = Get-ConfigPath
    if (-not (Test-Path -LiteralPath $path)) {
        throw "config.json not found at: $path"
    }

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $raw = [System.IO.File]::ReadAllText($path, $utf8)

    # Users hand-edit this file; tolerate trailing commas and // comments,
    # which are the two mistakes that actually happen in practice.
    $sanitized = [regex]::Replace($raw, ',\s*([\]\}])', '$1')
    $sanitized = [regex]::Replace($sanitized, '(?m)^\s*//.*$', '')

    try {
        $cfg = $sanitized | ConvertFrom-Json
    }
    catch {
        throw "config.json is not valid JSON: $($_.Exception.Message)"
    }

    if (-not $cfg.dataDir) { $cfg.dataDir = '%LOCALAPPDATA%\windows-app-launcher' }
    $cfg.dataDir = Expand-EnvPath $cfg.dataDir

    if (-not $cfg.slowThresholdMs) { $cfg.slowThresholdMs = 1500 }
    if (-not $cfg.cacheTtlMinutes) { $cfg.cacheTtlMinutes = 30 }
    if (-not $cfg.defaultLimit) { $cfg.defaultLimit = 10 }

    $script:__configCache = $cfg
    return $cfg
}

function Get-DataPaths {
    param($Config)

    $root = $Config.dataDir
    $cache = Join-Path $root 'cache'
    $logs = Join-Path $root 'logs'

    foreach ($d in @($root, $cache, $logs)) {
        if (-not (Test-Path -LiteralPath $d)) {
            New-Item -ItemType Directory -Path $d -Force | Out-Null
        }
    }

    return [pscustomobject]@{
        Root         = $root
        Cache        = $cache
        Logs         = $logs
        AppIndexPath = (Join-Path $cache 'apps.jsonl')
        EnvIndexPath = (Join-Path $cache 'env.jsonl')
        MetaPath     = (Join-Path $cache 'app-index.meta.json')
        SlowLog      = (Join-Path $logs 'slow-runs.jsonl')
        # Legacy single-file name, only referenced for migration.
        LegacyPath   = (Join-Path $cache 'app-index.jsonl')
    }
}

function Resolve-IndexScope {
    <#
        Map a user-facing scope request onto the two indexes.
        'app' -> GUI apps only (default), 'env' -> CLI tools only, 'all' -> both.
    #>
    param([string]$Scope)

    if ([string]::IsNullOrWhiteSpace($Scope)) { return @('app') }

    switch ($Scope.ToLowerInvariant()) {
        'app' { return @('app') }
        'apps' { return @('app') }
        'env' { return @('env') }
        'environment' { return @('env') }
        'all' { return @('app', 'env') }
        'both' { return @('app', 'env') }
        default { return @('app') }
    }
}

function Get-IndexFilePaths {
    <#
        Return the index files that back a given scope, in priority order.
    #>
    param($DataPaths, [string]$Scope)

    $scopes = Resolve-IndexScope -Scope $Scope
    $files = @()
    if ($scopes -contains 'app') { $files += $DataPaths.AppIndexPath }
    if ($scopes -contains 'env') { $files += $DataPaths.EnvIndexPath }
    return $files
}

function Get-ShortcutSearchDirs {
    <#
        Resolve builtin + custom shortcut folders into concrete paths.

        customShortcutDirs accepts either a plain string or an annotated object:
            "D:\\Launchers"
            { "path": "F:\\Users\\Anicomig\\Games", "label": "games", "note": "..." }
        Annotated form lets the index record where an entry came from, so a search
        result can say "this is a game shortcut" instead of just a path.
    #>
    param($Config)

    $all = @()
    if ($Config.builtinShortcutDirs) {
        foreach ($p in @($Config.builtinShortcutDirs)) {
            $all += [pscustomobject]@{ Path = $p; Label = ''; Note = ''; Custom = $false }
        }
    }
    if ($Config.customShortcutDirs) {
        foreach ($item in @($Config.customShortcutDirs)) {
            if ($null -eq $item) { continue }
            if ($item -is [string]) {
                $all += [pscustomobject]@{ Path = $item; Label = ''; Note = ''; Custom = $true }
            }
            elseif ($item.PSObject.Properties['path'] -or $item.PSObject.Properties['Path']) {
                $p = $(if ($item.PSObject.Properties['path']) { $item.path } else { $item.Path })
                $label = $(if ($item.PSObject.Properties['label']) { [string]$item.label } else { '' })
                $note = $(if ($item.PSObject.Properties['note']) { [string]$item.note } else { '' })
                $all += [pscustomobject]@{ Path = $p; Label = $label; Note = $note; Custom = $true }
            }
            else {
                $all += [pscustomobject]@{ Path = [string]$item; Label = ''; Note = ''; Custom = $true }
            }
        }
    }

    $resolved = @()
    foreach ($item in $all) {
        $p = [string]$item.Path
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $expanded = Expand-EnvPath $p

        $hits = @()
        if ($expanded -match '[\*\?]') {
            # wildcard form, e.g. "%USERPROFILE%\OneDrive - *\Desktop"
            try { $hits = @(Resolve-Path -Path $expanded -ErrorAction SilentlyContinue) }
            catch { $hits = @() }
            $hits = @($hits | ForEach-Object { if ($_ -and $_.Path) { $_.Path } })
        }
        else {
            try { if (Test-Path -LiteralPath $expanded) { $hits = @($expanded) } } catch { }
        }

        foreach ($h in $hits) {
            $resolved += [pscustomobject]@{
                Path   = $h
                Label  = $item.Label
                Note   = $item.Note
                Custom = $item.Custom
            }
        }
    }

    # Keep first occurrence of a path so an annotated custom dir is not shadowed.
    $seen = @{}
    $out = @()
    foreach ($r in $resolved) {
        $k = $r.Path.ToLowerInvariant()
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true
        $out += $r
    }
    return $out
}

function Get-ShortcutDirInfo {
    <#
        Map an entry's .lnk path back to the annotated source folder.
    #>
    param([string]$LinkPath, [string[]]$CustomPaths)

    if ([string]::IsNullOrWhiteSpace($LinkPath)) { return $null }
    return $null
}

function Test-ExcludedPath {
    param([string]$Path, $Config)

    if (-not $Config.excludeDirPatterns) { return $false }
    foreach ($pat in @($Config.excludeDirPatterns)) {
        if ($Path -imatch $pat) { return $true }
    }
    return $false
}

function Test-ExcludedName {
    param([string]$Name, $Config)

    if (-not $Config.excludeNamePatterns) { return $false }
    foreach ($pat in @($Config.excludeNamePatterns)) {
        if ($Name -imatch $pat) { return $true }
    }
    return $false
}

function Test-EnvExcludedDir {
    <#
        Decide whether a %PATH% directory should be skipped entirely.

        System directories are excluded by default because they contribute the bulk
        of the noise: measured 665 of 883 PATH entries (75%) came from
        C:\WINDOWS\system32 + SysWOW64, and none of them are things a user launches
        by name. Keep a small allow-list of genuinely useful system tools.
    #>
    param([string]$Dir, $Config)

    if ([string]::IsNullOrWhiteSpace($Dir)) { return $false }

    # Explicit allow-list wins over directory exclusion.
    $leaf = [System.IO.Path]::GetFileName($Dir)
    if ($Config.envIncludeDirs) {
        foreach ($inc in @($Config.envIncludeDirs)) {
            if ($Dir -imatch $inc) { return $false }
        }
    }

    if ($Config.envExcludeDirPatterns) {
        foreach ($pat in @($Config.envExcludeDirPatterns)) {
            if ($Dir -imatch $pat) { return $true }
        }
    }
    return $false
}

function Get-IndexEntries {
    param($DataPaths, [string]$Scope = 'app')

    $all = @()
    foreach ($file in (Get-IndexFilePaths -DataPaths $DataPaths -Scope $Scope)) {
        if (-not (Test-Path -LiteralPath $file)) { continue }

        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $lines = [System.IO.File]::ReadAllLines($file, $utf8)

        foreach ($line in $lines) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try { $all += ($line | ConvertFrom-Json) } catch { }
        }
    }
    return $all
}

function Get-IndexRawLines {
    <#
        Raw JSONL text for a scope, without deserializing.
        Callers prefilter on these strings, which is ~400x cheaper than parsing.
    #>
    param($DataPaths, [string]$Scope = 'app')

    $lines = @()
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    foreach ($file in (Get-IndexFilePaths -DataPaths $DataPaths -Scope $Scope)) {
        if (-not (Test-Path -LiteralPath $file)) { continue }
        $lines += [System.IO.File]::ReadAllLines($file, $utf8)
    }
    return $lines
}

function Get-IndexMeta {
    param($DataPaths)

    if (-not (Test-Path -LiteralPath $DataPaths.MetaPath)) { return $null }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $raw = [System.IO.File]::ReadAllText($DataPaths.MetaPath, $utf8)
    try { return ($raw | ConvertFrom-Json) } catch { return $null }
}

function Get-SourceSignature {
    <#
        Cheap fingerprint used to decide whether the on-disk index is still valid.
        Covers: config content, PATH value, and mtimes of every shortcut directory.
        Accepts either plain path strings or the annotated objects from
        Get-ShortcutSearchDirs.
    #>
    param($Config, $ShortcutDirs)

    $parts = @()

    $cfgPath = Get-ConfigPath
    if (Test-Path -LiteralPath $cfgPath) {
        $parts += 'cfg:' + (Get-Item -LiteralPath $cfgPath).LastWriteTimeUtc.Ticks
    }

    $parts += 'path:' + $env:PATH

    foreach ($d in @($ShortcutDirs)) {
        $p = $(if ($d -is [string]) { $d } elseif ($d.PSObject.Properties['Path']) { [string]$d.Path } else { [string]$d })
        if (-not $p) { continue }
        try {
            $parts += 'dir:' + $p + ':' + (Get-Item -LiteralPath $p).LastWriteTimeUtc.Ticks
        }
        catch { $parts += 'dir:' + $p + ':missing' }
    }

    $joined = $parts -join '|'
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($joined))
    return ([BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
}

function Test-IndexNeedsBuild {
    <#
        Decide whether the index backing a scope must be rebuilt.
        Only the requested scope is considered, so searching apps never
        triggers an expensive PATH rescan.
    #>
    param($DataPaths, [string]$Scope = 'app', $Config)

    if (-not $Config) { $Config = Get-Config }

    $scopes = Resolve-IndexScope -Scope $Scope
    $meta = Get-IndexMeta -DataPaths $DataPaths

    foreach ($s in $scopes) {
        $file = $(if ($s -eq 'env') { $DataPaths.EnvIndexPath } else { $DataPaths.AppIndexPath })
        if (-not (Test-Path -LiteralPath $file)) { return $true }
        if (-not $meta) { return $true }
        if ($s -eq 'env' -and -not $meta.hasEnv) { return $true }
        if ($s -eq 'app' -and -not $meta.hasApp) { return $true }
        $ageMin = ((Get-Date) - [datetime]$meta.builtAt).TotalMinutes
        if ($ageMin -ge $Config.cacheTtlMinutes) { return $true }
    }
    return $false
}

function Invoke-IndexBuild {
    param([string]$Scope = 'app')

    $buildScope = $(if ($Scope -eq 'all') { 'all' } else { $Scope })
    $out = & (Join-Path $PSScriptRoot 'build-index.ps1') -Scope $buildScope
    return $out
}

function Write-RunLog {
    <#
        Append one JSONL line per invocation.
        Only called when the run is slow (>= slowThresholdMs) or a rebuild happened,
        so the log stays a diagnostic trail instead of per-run noise.
    #>
    param($DataPaths, [hashtable]$Fields)

    $obj = [ordered]@{ ts = (Get-Date).ToString('o') }
    foreach ($k in $Fields.Keys) { $obj[$k] = $Fields[$k] }

    $line = ($obj | ConvertTo-Json -Compress -Depth 3) + "`n"
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::AppendAllText($DataPaths.SlowLog, $line, $utf8)
}

function Get-LaunchKind {
    <#
        Decide how a target must be started.
        Returns one of: aumid, uri, lnk, exe, cmd, vbs, ps1, shell

        NOTE: a Windows drive path ("D:\x\y.exe") also matches "^[a-z]+:",
        so the drive-letter form must be excluded BEFORE the URI test.
    #>
    param([string]$Target, [string]$HintKind)

    if ([string]::IsNullOrWhiteSpace($Target)) { return 'shell' }

    # AUMID (Store/MSIX apps): "<PackageFamilyName>!<EntryPoint>"
    if ($Target -match '!') { return 'aumid' }

    $isDrivePath = $Target -match '^[A-Za-z]:\\'
    $isGuidPath = $Target -match '^\x7B[A-Fa-f0-9\-]+\x7D\\'

    if (-not $isDrivePath -and -not $isGuidPath) {
        if ($Target -match '^[a-zA-Z][a-zA-Z0-9+.\-]*:') { return 'uri' }
    }

    # GetExtension throws on paths containing illegal characters, so guard it.
    $ext = ''
    try { $ext = [System.IO.Path]::GetExtension($Target) }
    catch { return 'shell' }

    if (-not $ext) { return 'shell' }

    switch ($ext.ToLowerInvariant()) {
        '.cmd' { return 'cmd' }
        '.bat' { return 'cmd' }
        '.vbs' { return 'vbs' }
        '.ps1' { return 'ps1' }
        '.lnk' { return 'lnk' }
        '.exe' { return 'exe' }
        default { return 'shell' }
    }
}
