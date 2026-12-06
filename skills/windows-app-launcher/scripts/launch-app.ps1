#Requires -Version 5.1
<#
    launch-app.ps1 — find and start an app / script.

    Usage:
      launch-app.ps1 微信                 # fuzzy search then launch best match
      launch-app.ps1 -Query 微信 -DryRun  # show what would run
      launch-app.ps1 -Target "C:\x\y.bat" # launch an explicit path/lnk/aumid

    Dispatch by launch kind:
      aumid -> explorer.exe shell:AppsFolder\<AUMID>   (version/path independent)
      uri   -> Start-Process <uri>
      lnk   -> Start-Process <lnk path>
      exe   -> Start-Process <exe> -WorkingDirectory <dir>
      cmd   -> cmd.exe /c <path>
      vbs   -> wscript.exe <path>
      ps1   -> powershell -NoProfile -ExecutionPolicy Bypass -File <path>

    Exit codes: 0 started, 2 not found / ambiguous, 3 target missing, 1 error.
#>

param(
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
    [string[]]$Query,

    [string]$Target = '',
    [int]$Index = -1,

    # Pick the native program or its web/PWA counterpart when a name has both.
    #   native -> douyin.exe / Komga desktop
    #   web    -> https://www.douyin.com/ PWA / Komga localhost PWA
    [ValidateSet('', 'native', 'web')]
    [string]$Variant = '',

    [ValidateSet('app', 'env', 'all', 'apps', 'environment', 'both')]
    [string]$Scope = 'app',

    [switch]$DryRun,
    [switch]$Wait,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$sw = [System.Diagnostics.Stopwatch]::StartNew()

. (Join-Path $PSScriptRoot '_common.ps1')

$cfg = Get-Config
$paths = Get-DataPaths -Config $cfg

# ---------- resolve the target ----------
$chosen = $null
$candidates = @()

if ($Target) {
    $t = Expand-EnvPath $Target
    $chosen = [pscustomobject]@{
        name = [System.IO.Path]::GetFileNameWithoutExtension($t)
        kind = 'explicit'
        launch = (Get-LaunchKind -Target $t)
        target = $t
        args = ''
        workDir = ''
        source = 'explicit'
    }
}
else {
    $q = ($Query -join ' ').Trim()
    if (-not $q) {
        Write-Output 'usage: launch-app.ps1 <app name>  |  -Target <path>'
        exit 2
    }

    $findArgs = @{ Query = $q; All = $true; Json = $true; Scope = $Scope }
    if ($Variant) { $findArgs['Variant'] = $Variant }
    $findOut = & (Join-Path $PSScriptRoot 'find-app.ps1') @findArgs
    if ($LASTEXITCODE -eq 2 -or -not $findOut) {
        Write-Output "not found: $q"
        exit 2
    }

    # find-app writes a JSON array across many lines; join before parsing, because
    # piping a string[] into ConvertFrom-Json would parse each line separately.
    $jsonText = (@($findOut) -join "`n")
    $parsed = $jsonText | ConvertFrom-Json
    $matches_ = @($parsed)
    $candidates = $matches_

    if ($Index -ge 0) {
        if ($Index -ge $matches_.Count) {
            Write-Output ("index {0} out of range (0..{1})" -f $Index, ($matches_.Count - 1))
            exit 2
        }
        $chosen = $matches_[$Index]
    }
    else {
        # Several index rows can describe the SAME app (e.g. a .lnk and a Store
        # package both named "QQ"). Collapse by name first: those are not ambiguous.
        $byName = [ordered]@{}
        foreach ($m in $matches_) {
            $key = $m.name.ToLowerInvariant()
            if (-not $byName.Contains($key)) { $byName[$key] = @() }
            $byName[$key] += $m
        }

        # Rank sources: a real shortcut/Store entry beats a bare PATH exe.
        # Within the same name, prefer, in order:
        #   1. an entry that carries explicit launch arguments (a shortcut with
        #      --disable-gpu etc. must win, otherwise the app crashes on this
        #      machine's virtual display)
        #   2. the native program over its web/PWA counterpart
        #   3. a shortcut over a raw Store AppID (the shortcut may encode extras)
        #   4. a richer source over a bare PATH exe
        $srcRank = @{ appsFolder = 0; shortcut = 1; appPaths = 2; path = 3; explicit = 0 }
        $bestOf = {
            param($rows)
            $rows | Sort-Object `
            @{ Expression = { if ($_.args -and "$($_.args)".Trim() -ne '') { 0 } else { 1 } } },
            @{ Expression = { if ($_.variant -eq 'web') { 1 } else { 0 } } },
            @{ Expression = { if ($_.launch -eq 'lnk') { 0 } else { 1 } } },
            @{ Expression = { if ($srcRank.ContainsKey($_.source)) { $srcRank[$_.source] } else { 4 } } },
            @{ Expression = { $_.target.Length } } | Select-Object -First 1
        }

        $names = @($byName.Keys)
        $chosen = & $bestOf $byName[$names[0]]

        if ($names.Count -gt 1) {
            # Compare the best row of the second distinct name against the first.
            $second = & $bestOf $byName[$names[1]]
            if ($second.score -eq $chosen.score) {
                $list = @($matches_ | Select-Object -First ([Math]::Min(10, $matches_.Count)))
                if ($Json) {
                    $list | ConvertTo-Json -Depth 4
                }
                else {
                    Write-Output "ambiguous: '$q' matches several apps equally. Re-run with -Index N or -Variant:"
                    $n = 0
                    foreach ($m in $list) {
                        $tag = if ($m.variant -eq 'web') { 'web' } else { 'app' }
                        Write-Output ("  [{0}] {1}`t[{2}]`t{3}" -f $n, $m.name, $tag, $m.target)
                        $n++
                    }
                }
                exit 2
            }
        }
    }
}

# ---------- validate ----------
$kind = $chosen.launch
$tgt = [string]$chosen.target

# A shortcut entry records the .lnk path in `link` and its resolved target in
# `target`. Always start the .lnk itself: that preserves the shortcut's
# WindowStyle, icon, environment and arguments. Starting the resolved exe would
# silently drop all of that.
$linkPath = [string]$chosen.link
if ($kind -eq 'lnk' -and -not $linkPath) { $linkPath = $tgt }
if ($kind -eq 'lnk' -and $linkPath -and (Test-Path -LiteralPath $linkPath)) {
    $tgt = $linkPath
}

if ($kind -in 'exe', 'lnk', 'cmd', 'vbs', 'ps1') {
    if (-not (Test-Path -LiteralPath $tgt)) {
        Write-Output "target missing on disk: $tgt"
        exit 3
    }
}
if ($kind -eq 'aumid' -and -not $tgt) {
    if ($chosen.aumid) { $tgt = $chosen.aumid } else { Write-Output 'aumid entry has no id'; exit 3 }
}

$workDir = [string]$chosen.workDir
if ($workDir -and -not (Test-Path -LiteralPath $workDir)) { $workDir = '' }

$argText = [string]$chosen.args

# ---------- dry run ----------
if ($DryRun) {
    if ($Json) {
        [ordered]@{
            name = $chosen.name; kind = $chosen.kind; launch = $kind
            target = $tgt; args = $argText; workDir = $workDir
            link = $linkPath
        } | ConvertTo-Json -Depth 3
    }
    else {
        Write-Output ("would launch: {0}  [{1}]" -f $chosen.name, $kind)
        Write-Output ("  target : {0}" -f $tgt)
        if ($argText) { Write-Output ("  args   : {0}" -f $argText) }
        if ($workDir) { Write-Output ("  workDir: {0}" -f $workDir) }
        if ($kind -eq 'lnk' -and $linkPath -and $linkPath -ne $tgt) {
            Write-Output ("  link   : {0}" -f $linkPath)
        }
    }
    exit 0
}

# ---------- launch ----------
$err = $null
try {
    switch ($kind) {
        'aumid' {
            # Version- and path-independent: works for UWP/MSIX and Store apps.
            Start-Process -FilePath 'explorer.exe' -ArgumentList ('shell:AppsFolder\{0}' -f $tgt)
        }
        'uri' {
            Start-Process $tgt
        }
        'lnk' {
            Start-Process -FilePath $tgt
        }
        'cmd' {
            $cmdParams = @{ FilePath = 'cmd.exe'; ArgumentList = ('/c "{0}"' -f $tgt) }
            if ($workDir) { $cmdParams.WorkingDirectory = $workDir }
            if ($Wait) { $cmdParams.Wait = $true }
            Start-Process @cmdParams
        }
        'vbs' {
            if ($Wait) { Start-Process -FilePath 'wscript.exe' -ArgumentList ('"{0}"' -f $tgt) -Wait }
            else { Start-Process -FilePath 'wscript.exe' -ArgumentList ('"{0}"' -f $tgt) }
        }
        'ps1' {
            if ($Wait) {
                Start-Process -FilePath 'powershell.exe' `
                    -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $tgt, $chosen.args) -Wait
            }
            else {
                Start-Process -FilePath 'powershell.exe' `
                    -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $tgt, $chosen.args)
            }
        }
        'exe' {
            $argList = $chosen.args
            $params = @{ FilePath = $tgt }
            if ($argList) { $params.ArgumentList = $argList }
            if ($workDir) { $params.WorkingDirectory = $workDir }
            if ($Wait) { $params.Wait = $true }
            Start-Process @params
        }
        default {
            Start-Process -FilePath $tgt
        }
    }
}
catch {
    $err = $_.Exception.Message
}

$sw.Stop()
$elapsed = [math]::Round($sw.Elapsed.TotalMilliseconds, 0)

if ($elapsed -ge $cfg.slowThresholdMs) {
    Write-RunLog -DataPaths $paths -Fields @{
        action = 'launch'; query = ($Query -join ' '); target = $tgt
        kind = $kind; ms = $elapsed; ok = ($null -eq $err); slow = $true
    }
}

if ($err) {
    Write-Output ("launch failed: {0}" -f $err)
    exit 1
}

if ($Json) {
    [ordered]@{ name = $chosen.name; kind = $chosen.kind; launch = $kind; target = $tgt; started = $true; ms = $elapsed } |
    ConvertTo-Json -Depth 3
}
else {
    Write-Output ("started: {0}  [{1}]" -f $chosen.name, $kind)
}
exit 0
