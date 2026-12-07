<#
.SYNOPSIS
    重建本仓库 skills/ 下的 junction 链接。

.DESCRIPTION
    本仓库用 junction 把 skills/ 里的每个技能目录链接到它的「原位置」
    （~/.dsh/skills、~/.agents/skills 或 Obsidian 笔记库的 .agents/skills）。
    实体文件始终留在原位置，本仓库只持有链接视图。

    junction 不会随 git 推送 —— 远端仓库里存的是展开后的文件内容，
    订阅者克隆后拿到的是普通目录。因此换机器或重新 clone 后需要跑一次本脚本。

.PARAMETER Force
    已存在的 junction 也会先删除再重建。默认只补建缺失的链接。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\setup-links.ps1
    powershell -ExecutionPolicy Bypass -File .\setup-links.ps1 -Force
#>
[CmdletBinding()]
param(
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$ManifestPath = Join-Path $RepoRoot 'skills.sources.json'
$SkillsRoot = Join-Path $RepoRoot 'skills'

if (-not (Test-Path $ManifestPath)) {
    throw "找不到映射文件: $ManifestPath"
}

$manifest = Get-Content $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json

function Resolve-SourcePath {
    param(
        [Parameter(Mandatory)] [string] $Key,
        [Parameter(Mandatory)] [string] $Path
    )

    # 优先用映射文件里的绝对路径；缺失时回退到「根 + 技能名」拼装
    if ($Path -and (Test-Path -LiteralPath $Path)) { return $Path }

    $roots = $manifest.roots
    switch ($Key) {
        'dsh' { return (Join-Path $roots.dsh (Split-Path -Leaf $Path)) }
        'agents' { return (Join-Path $roots.agents (Split-Path -Leaf $Path)) }
        'obsidian' { return (Join-Path $roots.obsidian (Split-Path -Leaf $Path)) }
        default { throw "未知的来源键: $Key" }
    }
}

function Test-IsJunction {
    param([Parameter(Mandatory)] [string] $Path)

    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $item = Get-Item -LiteralPath $Path -Force
    return [bool]$item.LinkType
}

$created = 0
$skipped = 0
$rebuilt = 0
$missingSource = @()

foreach ($property in $manifest.skills.PSObject.Properties) {
    $name = $property.Name
    $entry = $property.Value
    $target = Resolve-SourcePath -Key $entry.source -Path $entry.path
    $linkPath = Join-Path $SkillsRoot $name

    if (-not (Test-Path -LiteralPath $target)) {
        $missingSource += "$name (来源不存在: $target)"
        continue
    }

    if (Test-Path -LiteralPath $linkPath) {
        if (Test-IsJunction -Path $linkPath) {
            if (-not $Force) {
                Write-Host "  SKIP  $name (已是 junction)" -ForegroundColor DarkGray
                $skipped++
                continue
            }
            Remove-Item -LiteralPath $linkPath -Force
        }
        else {
            # 实体目录：只有内容与来源完全一致时才可安全替换
            Write-Host "  WARN  $name 是实体目录，尝试用 junction 替换" -ForegroundColor Yellow
            $backup = "$linkPath.backup"
            if (Test-Path -LiteralPath $backup) {
                Remove-Item -LiteralPath $backup -Recurse -Force
            }
            Rename-Item -LiteralPath $linkPath -NewName "$name.backup"
            $rebuilt++
        }
    }

    New-Item -ItemType Junction -Path $linkPath -Target $target | Out-Null
    Write-Host "  LINK  $name -> $target" -ForegroundColor Green
    $created++
}

Write-Host ''
Write-Host "完成: 新建 $created, 重建 $rebuilt, 跳过 $skipped" -ForegroundColor Cyan

if ($missingSource.Count -gt 0) {
    Write-Host ''
    Write-Host '以下技能的来源不存在，未建立链接:' -ForegroundColor Yellow
    $missingSource | ForEach-Object { Write-Host "  $_" -ForegroundColor Yellow }
}

$backups = @(Get-ChildItem -LiteralPath $SkillsRoot -Directory -Force -Filter '*.backup' -ErrorAction SilentlyContinue)
if ($backups.Count -gt 0) {
    Write-Host ''
    Write-Host '发现备份目录，确认内容无误后可删除:' -ForegroundColor Yellow
    $backups | ForEach-Object { Write-Host "  $($_.FullName)" -ForegroundColor Yellow }
}
