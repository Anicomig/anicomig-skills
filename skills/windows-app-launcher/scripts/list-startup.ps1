#Requires -Version 5.1
    <#
    list-startup.ps1 — report what starts automatically at logon / boot.

    READ-ONLY. This script never writes to the registry, never moves or edits a
    shortcut, and never enables/disables anything. It only reads.

    Sources:
      folder    %APPDATA% and %ALLUSERSPROFILE% Start Menu\Programs\Startup
      run       HKCU/HKLM Run  (+ WOW6432Node)
      runonce   HKCU/HKLM RunOnce
      approved  Explorer\StartupApproved  -> ENABLED / DISABLED state
      task      scheduled tasks with a logon/boot trigger   (slow: opt-in)

    Exit codes: 0 ok, 1 error.
#>

param(
    [ValidateSet('all', 'folder', 'run', 'runonce', 'approved')]
    [string]$Source = 'all',

    [string]$Filter = '',
    [switch]$IncludeTasks,
    [switch]$EnabledOnly,
    [switch]$DisabledOnly,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$sw = [System.Diagnostics.Stopwatch]::StartNew()

. (Join-Path $PSScriptRoot '_common.ps1')

$cfg = Get-Config
$paths = Get-DataPaths -Config $cfg

function Test-StartupApproved {
    <#
        Explorer stores the enable/disable state of every startup entry as a
        REG_BINARY. Byte 0 bit 0 clear means enabled; set means disabled.
        Entries that no longer exist on disk often leave a stale record behind,
        so this is only used to annotate, never to invent an entry.
    #>
    param([string]$Category, [string]$Name, $ApprovedMap)

    $key = '{0}|{1}' -f $Category.ToLowerInvariant(), $Name.ToLowerInvariant()
    if ($ApprovedMap.ContainsKey($key)) { return $ApprovedMap[$key] }
    return ''
}

# ---------- build the enable/disable map once ----------
$approvedMap = @{}
if ($Source -in 'all', 'approved', 'folder', 'run', 'runonce') {
    $approvedRoots = @(
        @{ Cat = 'folder'; Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder' }
        @{ Cat = 'run'; Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' }
        @{ Cat = 'run'; Path = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' }
        @{ Cat = 'run'; Path = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' }
        @{ Cat = 'runonce'; Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run32' }
    )
    foreach ($ar in $approvedRoots) {
        if (-not (Test-Path $ar.Path)) { continue }
        try { $props = (Get-ItemProperty $ar.Path -ErrorAction SilentlyContinue).PSObject.Properties } catch { continue }
        foreach ($p in $props) {
            if ($p.Name -match '^PS') { continue }
            $state = 'UNKNOWN'
            try {
                $b = $p.Value
                if ($b -is [byte[]] -and $b.Length -ge 1) {
                    if (($b[0] -band 1) -eq 0) { $state = 'ENABLED' } else { $state = 'DISABLED' }
                }
            }
            catch { }
            $approvedMap[('{0}|{1}' -f $ar.Cat, $p.Name.ToLowerInvariant())] = $state
        }
    }
}

# ---------- collect ----------
$items = @()

function Add-StartupItem {
    param($Name, $Command, $Source_, $Location, $State, $Extra)

    $o = [ordered]@{
        name     = $Name
        command  = $Command
        source   = $Source_
        location = $Location
        state    = $(if ($State) { $State } else { 'UNKNOWN' })
    }
    if ($Extra) { foreach ($k in $Extra.Keys) { $o[$k] = $Extra[$k] } }
    return [pscustomobject]$o
}

# ---- 1) Startup folders ----
if ($Source -in 'all', 'folder') {
    $ws = $null
    $startupDirs = @(
        @{ Dir = (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'); Scope = 'user' }
        @{ Dir = (Join-Path $env:ALLUSERSPROFILE 'Microsoft\Windows\Start Menu\Programs\Startup'); Scope = 'all-users' }
    )
    foreach ($sd in $startupDirs) {
        if (-not (Test-Path -LiteralPath $sd.Dir)) { continue }
        try { $files = @([System.IO.Directory]::GetFiles($sd.Dir, '*')) } catch { continue }

        foreach ($f in $files) {
            $leaf = [System.IO.Path]::GetFileName($f)
            if ($leaf -ieq 'desktop.ini') { continue }

            $ext = [System.IO.Path]::GetExtension($f)
            $command = ''
            $args_ = ''

            if ($ext -ieq '.lnk') {
                if ($null -eq $ws) { $ws = New-Object -ComObject WScript.Shell }
                try {
                    $sc = $ws.CreateShortcut($f)
                    $command = $sc.TargetPath
                    $args_ = $sc.Arguments
                }
                catch { $command = $f }
            }
            else {
                $command = $f
            }

            $state = Test-StartupApproved -Category 'folder' -Name $leaf -ApprovedMap $approvedMap
            $items += Add-StartupItem -Name ([System.IO.Path]::GetFileNameWithoutExtension($f)) `
                -Command $command -Source_ 'folder' `
                -Location ('{0} ({1})' -f $sd.Dir, $sd.Scope) `
                -State $state -Extra @{ file = $f; args = $args_ }
        }
    }
}

# ---- 2) Registry Run / RunOnce ----
$runRoots = @(
    @{ Cat = 'run'; Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'; Scope = 'user' }
    @{ Cat = 'run'; Path = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run'; Scope = 'all-users' }
    @{ Cat = 'run'; Path = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Scope = 'all-users-32' }
)
$onceRoots = @(
    @{ Cat = 'runonce'; Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce'; Scope = 'user' }
    @{ Cat = 'runonce'; Path = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\RunOnce'; Scope = 'all-users' }
)

foreach ($group in @(
        @{ Cat = 'run'; Roots = $runRoots; Want = ($Source -in 'all', 'run') }
        @{ Cat = 'runonce'; Roots = $onceRoots; Want = ($Source -in 'all', 'runonce') }
    )) {
    if (-not $group.Want) { continue }

    foreach ($r in $group.Roots) {
        if (-not (Test-Path $r.Path)) { continue }
        try { $props = (Get-ItemProperty $r.Path -ErrorAction SilentlyContinue).PSObject.Properties } catch { continue }

        foreach ($p in $props) {
            if ($p.Name -match '^PS') { continue }
            $state = Test-StartupApproved -Category $group.Cat -Name $p.Name -ApprovedMap $approvedMap
            $items += Add-StartupItem -Name $p.Name -Command ([string]$p.Value) `
                -Source_ $group.Cat -Location ('{0} ({1})' -f $r.Path, $r.Scope) `
                -State $state -Extra @{}
        }
    }
}

# ---- 3) Scheduled tasks (opt-in: Get-ScheduledTask costs ~2.4 s) ----
if ($IncludeTasks) {
    try {
        $tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
                $_.Triggers | Where-Object { $_.CimClass.CimClassName -match 'LogonTrigger|BootTrigger' }
            })
        foreach ($t in $tasks) {
            $action = ''
            try { $action = ($t.Actions | Select-Object -First 1).Execute } catch { }
            $items += Add-StartupItem -Name $t.TaskName -Command $action `
                -Source_ 'task' -Location ('{0}{1}' -f $t.TaskPath, $t.TaskName) `
                -State $(if ($t.State -eq 'Disabled') { 'DISABLED' } else { 'ENABLED' }) -Extra @{}
        }
    }
    catch {
        Write-Warning "scheduled task scan failed: $($_.Exception.Message)"
    }
}

# ---------- filter ----------
if ($Filter) {
    $items = @($items | Where-Object { $_.name -match $Filter -or "$($_.command)" -match $Filter })
}
if ($EnabledOnly) { $items = @($items | Where-Object { $_.state -eq 'ENABLED' }) }
if ($DisabledOnly) { $items = @($items | Where-Object { $_.state -eq 'DISABLED' }) }

$items = @($items | Sort-Object source, name)

$sw.Stop()
$elapsed = [math]::Round($sw.Elapsed.TotalMilliseconds, 0)

if ($elapsed -ge $cfg.slowThresholdMs) {
    Write-RunLog -DataPaths $paths -Fields @{
        action = 'list-startup'; ms = $elapsed; count = @($items).Count; slow = $true
    }
}

# ---------- output ----------
if ($Json) {
    $items | ConvertTo-Json -Depth 4
    exit 0
}

if (@($items).Count -eq 0) {
    Write-Output 'no startup items matched'
    exit 0
}

foreach ($i in $items) {
    $stateTag = $i.state
    Write-Output ("{0,-18} [{1}] {2}" -f $i.name, $stateTag, $i.source)
    if ($i.command) { Write-Output ("    {0}" -f $i.command) }
    if ($i.args) { Write-Output ("    args: {0}" -f $i.args) }
    if ($i.location) { Write-Output ("    at:   {0}" -f $i.location) }
}
Write-Output ("`n{0} startup item(s), {1} ms" -f @($items).Count, $elapsed)
exit 0
