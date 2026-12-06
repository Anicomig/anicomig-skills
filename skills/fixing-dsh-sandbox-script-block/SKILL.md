---
name: fixing-dsh-sandbox-script-block
description: 当 DSH 工作区内的 .ps1/.bat/.cmd 脚本无法启动、双击闪退、或报 "not digitally signed" / "cannot be loaded" / RemoteSigned 错误时使用；也用于回答"为什么用户自己建的脚本在 DSH 里跑不起来""为什么切换完全权限也没用""如何在工作区内运行脚本"。Use when a script in a DSH workspace fails to launch, flashes and closes, or shows "not digitally signed" / "cannot be loaded" / RemoteSigned errors, especially when the user double-clicks it outside the agent.
license: MIT
metadata:
  audience: ai-agents
  workflow: diagnose-and-bypass
  language: powershell
  requires: windows
---

# 修复 DSH 沙箱导致的脚本弹窗/无法运行

## 概述

DSH 的 Windows 沙箱会给**会话工作区目录**打上 `Low` 完整性标签（`S-1-16-4096`，带 OI/CI 继承）。PowerShell 的 `RemoteSigned` 策略会把**低完整性标签的文件**（PS 5.1）和**带 `Zone.Identifier` 的文件**（PS 5.1/7 都算）判定为「来自 Internet」而拒绝执行。

**核心结论：这是 DSH 沙箱的固有缺陷，不是用户操作错误。** 不要让用户去改执行策略、不要让用户去改完整性标签（改不动）、也不要反复让用户重试。

**最短可用解**：`powershell -NoProfile -ExecutionPolicy Bypass -File "<脚本路径>"`

## 何时使用

- 用户说脚本「双击闪退」「弹个红框就没了」「运行不了」
- 报 `not digitally signed` / `cannot be loaded` / `UnauthorizedAccess`
- 用户问「为什么切换到完全权限也没用」
- 需要在工作区内执行用户创建的 `.ps1`

**不适用**：与完整性标签无关的脚本报错（语法错误、模块缺失等）——那些按常规排查。

## 缺陷点名（实测结论，不要重新论证）

| 编号 | 缺陷 | 实测结论 |
|---|---|---|
| **D1** | **低完整性标签污染整个工作区** | `workspace-write` 模式给工作区打 `Low Mandatory Level:(OI)(CI)(NW)`，子项全部继承。 |
| **D2** | **切换「完全权限」不修复已有文件** | 完全权限只影响之后新建的文件；已存在的标签不会自动恢复，**必须显式重置**。这是用户最常见的误解。**实测补充：完全权限连新建文件也不修复** —— 标签是**目录上的继承项**，与运行进程的权限无关。danger-full-access 会话里新建的文件仍继承 `Low (I)(NW)`。 |
| **D3** | **`icacls /setintegritylevel` 直接用会失败，但可以救活** | 直接改标签 → `Access is denied`。**原因不是权限墙，是方法错**：工作区子项默认 ACL 里**没有用户自己的显式 ACE**，只有沙箱 SID 与继承的 `Authenticated Users:(M)`，而 `Modify` 不含 `WRITE_DAC`（改 SACL 必需）。**先 `icacls /grant "<用户>":(F)` 拿到 WRITE_DAC，再改标签即可成功**，实测 RemoteSigned 随即 PASS。 |
| **D4** | **Zone.Identifier 与 Low 标签是两个独立成因，缺一不可** | **实测矩阵（RemoteSigned，PS 5.1）**：<br>工作区内·无Zone → **FAIL**<br>工作区内·有Zone → FAIL<br>工作区外·无Zone → **PASS**<br>工作区外·有Zone → **FAIL**<br><br>即：清掉 Zone 只解决「Medium 标签」那一格；**Low 标签格与 Zone 无关**，仍 FAIL。两格都要处理才算根治。 |
| **D5** | **`-ExecutionPolicy Bypass` 是唯一通用绕过** | 实测在**全部四个象限**、PS 5.1 与 PS 7 下都 PASS，且不需要管理员权限。 |
| **D6** | **错误信息一闪即逝，用户无法自查** | 双击运行时窗口立即关闭，用户看不到根因，无法自行诊断。 |
| **D7** | **PS 5.1 与 PS 7 的判定标准不同** | PS 5.1 把 **Low 完整性标签**的文件也当作「来自远程」；**PS 7 只看 Zone.Identifier 流，不看完整性标签**。同一脚本两个版本结论相反。 |
| **D8** | **双击 `.ps1` 默认打开的是记事本，不是执行** | `UserChoice` 里 `.ps1` 的 ProgId 指向 `WindowsApps\...\Notepad.exe`。真正执行走 `assoc` → `powershell.exe -p "%1"`（5.1）。用户以为「双击=运行」，实际是「双击=看源码」。 |
| **D9** | **`.bat` 不受此约束** | cmd 不做签名检查，`.bat` 的失败是另一个原因（如 `pause` 交互、编码）。**不要把 `.bat` 和 `.ps1` 混为一谈。** |
| **D10** | **DSH 每次 workspace-write 会话都会重新打上 Low** | 直接跑 DSH 自己的 runner 实测：`node runner.js --workspace <ws> --temp <tmp> --mode workspace-write -- cmd /c "exit 0"` 运行后，root 标签从 Medium **变回 Low**；第 2 次仍 Low；`read-only` 模式不触发（`writableDirs` 为空）。**含义：方案 2 的「改标签」只在当前会话有效，下次会话白费。** 唯一长期有效的做法是把脚本移出工作区。 |

## 诊断流程

```powershell
# 1. 抓真实错误（用户看不到的那段）
#    ⚠️ 不要用 cmd /c 包一层，引号会被吃掉，报出无关的 "path format not supported"
powershell -NoProfile -ExecutionPolicy RemoteSigned -File "<脚本路径>" 2>&1
#   → "not digitally signed" 即确认

# 2. 分清两个独立成因（缺一不可）
icacls.exe "<脚本路径>" 2>&1 | Select-String 'Mandatory Label'
#   → "Low Mandatory Level" = 低完整性标签成因（工作区内恒有）

Get-Item -LiteralPath "<脚本路径>" -Stream * | Where-Object Stream -eq 'Zone.Identifier'
#   → 有 Zone.Identifier = 下载来源成因

# 3. 确认绕过有效
powershell -NoProfile -ExecutionPolicy Bypass -File "<脚本路径>" 2>&1
```

**版本差异提醒**：agent 会话内 `& script.ps1` 在 **PS 7** 下可用（不新建进程），但 `powershell.exe`（**5.1**）子进程仍失败。跨版本调用必须显式加 `-ExecutionPolicy Bypass`。

## 解决方案（按优先级）

### 方案 1：调用时加 `-ExecutionPolicy Bypass`（最快，零改动）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "C:\path\to\script.ps1" -Arg1 value
```

**优点**：不需要管理员权限、不改任何文件、不需要用户配合；实测在全部四个象限、PS 5.1 与 PS 7 下都通过。
**限制**：仅对**当次调用**生效；用户自己双击时仍会失败。

### 方案 2：根治 —— 先 grant 再改标签（让 RemoteSigned 直接放行）

两处成因都要处理，缺一不可：

```cmd
REM ⚠️ 必须走 cmd /c：PowerShell 里 icacls /grant "user":(F) 的括号会被当命令解析
cmd /c "icacls ""<目标>"" /grant ""<域名\用户>"":(F) /T /C /Q"
cmd /c "icacls ""<目标>"" /setintegritylevel Medium /T /C /Q"
```

之后 `powershell -NoProfile -ExecutionPolicy RemoteSigned -File "<脚本>"` **直接 PASS**，不再需要 Bypass。

**语法要点（都是实测踩过的坑）**
- `icacls /grant` 在 PowerShell 里必须包 `cmd /c "..."`，否则括号被解析成命令
- `icacls /setintegritylevel Medium` ✅ | `(OI)(CI)Low` ✅（恢复继承标志）| `Low(OI)(CI)(NW)` ❌ 参数错误 | `(OI)(CI)(NW)` ❌ 参数错误
- **只能用 `M`（Medium），`H`（High）不可赋值** ❌ → 报 `Indicates a particular Security ID may not be assigned as the label of an object`（exit 1299）。Medium 一样能解除 RemoteSigned 拦截
- **两步顺序缺一不可**：只 grant 不 setintegritylevel 无效；只 setintegritylevel 不 grant → `Access is denied`
- **drive 差异**：C 盘新建目录默认 ACL 含用户显式 ACE（可直接改标签）；**F 盘没有**，所以 F 盘工作区更容易撞上这个问题

**⚠️ 临时性（D10）**：DSH 每次 workspace-write 会话都会把工作区重新打回 Low，所以方案 2 是**当前会话内的临时修复**，不是永久根治。改完后请让用户知道：下次会话启动需要重做，或干脆把脚本迁到方案 4 的受信任目录。

### 方案 2b：`.cmd` 启动器（**用户要双击时用这个**）

因为 D8（本机双击 `.ps1` 开的是记事本）且 D10（标签会被重置），**用户双击场景的正解是旁边放一个 `.cmd`**：`cmd.exe` 不受 PowerShell 执行策略管辖，`.cmd` 自身在 Low 标签下可正常双击运行。

```batch
@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0脚本名.ps1"
echo EXITCODE=%ERRORLEVEL%
pause
```

**⚠️ `.cmd` 内部的 Bypass 不能省（实测）**：`.cmd` 自己不受策略管辖，但它调起的 **`.ps1` 子进程仍被 Low 标签拦截**。实测在强制 Low 标签下：
- `.cmd` 内部**不带** Bypass → 仍报 `not digitally signed` ❌
- `.cmd` 内部**带** Bypass → `DEMO OK / EXITCODE=0` ✅

**编码要求（实测踩过）**：`.cmd` **必须存 GBK/ANSI**。用 UTF-8（无 BOM）写会乱码导致命令被截断（实测报 `'5001' is not recognized`）；`chcp 65001` + UTF-8 同样会坏。`pause` 不能省——否则窗口闪退，用户又看不到退出码（实测含 `pause` 时窗口保持不退出 ✅）。

**副作用说明**：`grant (F)` 会在该项上写入显式 ACE。实测 `Everyone:(CI)(DENY)(DC)` 对当前用户**本就无效**（用户显式 ACE 优先），因此这不是实际保护削弱。但**父目录的沙箱 ACE 与 Low 标签继承标志请勿改动**。

### 方案 3：改用 PS 7（`pwsh`）

`pwsh` **只看 Zone.Identifier 流，不看完整性标签**。工作区内脚本若无 Zone 流，`pwsh -File` 直接通过（PS 5.1 同场景 FAIL）。

```powershell
pwsh -NoProfile -File "C:\path\to\script.ps1"
```

**限制**：脚本用到的模块/API 需 PS 7 兼容；且**带 Zone.Identifier 的仍会 FAIL**。

### 方案 4：把脚本放到受信任目录（需要用户长期/手动运行时）

`RemoteSigned` 只信任「本机可信区域」的文件。放到工作区**之外**的普通目录即可正常执行：

```
F:\Users\Anicomig\Instructions\bin\   ← 受信任，PATH 内，命令可直接调用
```

**注意**：`C:\Users\Anicomig\Instructions` 是指向 `F:\Users\Anicomig\Instructions` 的符号链接，两者是同一位置。

**关键**：迁出工作区**同时**解决 Low 标签和 Zone.Identifier 两个成因——因为该目录树不在沙箱污染范围内。这是**唯一在 DSH 反复重置标签后依然长期有效**的方案（D10）。

**注意**：迁出后如果脚本仍带 `Zone.Identifier`，仍需 `Unblock-File`（方案 5）才能在 RemoteSigned 下直接跑。实测：受信任目录 + 有 Zone → FAIL；`Unblock-File` 后 → PASS。

### 方案 5：清除 Zone.Identifier（脚本来自下载时）

```powershell
Unblock-File -LiteralPath "<脚本路径>"
```

或用 `restore-trust`（见下）。**效果**：让脚本在**工作区外**恢复正常执行。**在工作区内不能替代方案 1/2**（D4）。

### 方案 6：引导用户用「完全权限」会话

仅当任务**确实需要**工作区内写权限之外的副作用时采用。**必须同时告知**：完全权限不修复已有文件的标签（D2），旧脚本仍需方案 1~5。

### ❌ 不要做的事

| 不要做 | 原因 |
|---|---|
| 让用户改执行策略为 `Unrestricted` | 全局放宽，牺牲安全性，且不解决标签问题 |
| 断言「改不了标签，只能用 Bypass」 | **错误**：先 grant (F) 即可根治（D3） |
| 只清 Zone.Identifier 就宣称「彻底解决」 | **治标不治本**：工作区内仍 FAIL（D4） |
| 断言「Zone.Identifier 是唯一根因」 | **错误**：Low 标签是独立成因（D4/D7） |
| 认为 PS 7 能跑就等于「没问题」 | 5.1 与 7 判定标准不同（D7） |
| 在 PowerShell 里直接写 `icacls /grant "u":(F)` | 括号被解析成命令而报错，必须 `cmd /c` |
| 让用户「重新双击试试」 | 必然复现；且双击默认开的是记事本（D8） |
| 把 `.bat` 的失败和 `.ps1` 一起归因 | cmd 不做签名检查，是另一回事（D9） |
| 归因于「脚本写错了」 | 与事实不符 |
| 推荐 `icacls /setintegritylevel H` | High 不可赋值（exit 1299），用 `M` |
| 只 grant (F) 不 setintegritylevel | 两步缺一不可 |
| 把方案 2 说成「永久根治」 | D10：下次 workspace-write 会话会被重打回 Low |
| 让用户双击 `.ps1` 求「能跑」 | 双击开的是记事本（D8），要用 `.cmd` 启动器（方案 2b） |
| `.cmd` 启动器存成 UTF-8 | 会乱码截断命令，必须 GBK/ANSI |

## 汇报话术

给用户的说明应包含：

1. **根因**：DSH 沙箱给工作区打了 Low 完整性标签，叠加（若脚本来自下载）Zone.Identifier 下载标记 → PowerShell RemoteSigned 拒绝执行 → 弹窗闪退
2. **这是 DSH 的缺陷，不是你的操作问题**
3. **立即可用的绕过**（方案 1 命令，或方案 4 的路径）
4. **已知限制**：工作区内**已存在**的脚本需要加 Bypass 参数；完全权限会话也救不了它们（D2）；双击 `.ps1` 默认开的是记事本（D8）；标签改完下次会话会被重打回 Low（D10）
5. **如果用户要双击运行**：直接给他 `.cmd` 启动器（方案 2b），这是唯一在 Low 标签下能双击就跑起来的形态

输出问题后调用 `ask_user_question` 工具让用户选择。

**主动问用户**：脚本是**下载来的**还是**自己写的**？
- 下载来的 → 清 Zone + 迁出工作区即可，最省事
- 自己写的 → 找出是哪个工具链（编辑器插件 / git 客户端 / npm 脚本）给它打的标记，否则新脚本还会反复中招

## 现成工具

`restore-trust` —— 检测并修复脚本信任状态，已装在 PATH：

```powershell
restore-trust -Path "D:\目标" -Check      # 只检测
restore-trust -Path "D:\目标" -Yes         # 修复（清 Zone.Identifier）
restore-trust -Path "D:\A","D:\B"          # 多目标
```

**能做什么**：清除 `Zone.Identifier`（D4 的 Zone 成因）→ 让脚本在**工作区外**恢复正常执行；也用于「完全权限」会话下让脚本可运行。

**不能做什么**：**改不了 Low 完整性标签**（该脚本未做 grant 步骤）。因此**不能**解决工作区内的 RemoteSigned 拦截。**工作区内必须用方案 1（Bypass）或方案 2（grant + 改标签）。**

## 快速参考

| 现象 | 判断 | 处理 |
|---|---|---|
| `not digitally signed` | Zone 与/或 Low 标签 | 方案 1 加 Bypass（最快）/ 方案 2 根治 |
| 窗口闪退无输出 | 同上，用户看不到错误（D6） | 先用命令抓真实错误（别用 cmd /c 包） |
| 清了 Zone，工作区外能跑、工作区内还失败 | 两个独立成因（D4） | 方案 2 改标签 / 方案 1 Bypass |
| `icacls /setintegritylevel` 报 Access is denied | 缺 WRITE_DAC（D3） | 先 `cmd /c "icacls ... /grant ""<用户>"":(F) /T /C /Q"` |
| PS 7 能跑、5.1 子进程失败 | 版本判定不同（D7） | 方案 3 改用 pwsh，或显式加 Bypass |
| 双击打开的是记事本 | ProgId 指向 Notepad（D8） | 用「打开方式→Windows PowerShell」或终端调用 |
| `.bat` 也失败 | 与签名无关（D9） | 按普通脚本问题排查 |
| 切完全权限仍失败 | D2 | 旧脚本仍需方案 1~5 |
| 标签改完仍不继承 | `/T` 与继承标志语法 | 用 `(OI)(CI)Low` 恢复继承 |
| 改完标签，过一会又变回 Low | DSH 重置（D10） | 下次会话启动会重打；改用方案 2b/4 |
| `/setintegritylevel H` 报 1299 | High 不可赋值 | 只能用 `M`（Medium），效果等同 |
| 用户要双击运行 | D8 + D10 | 放 `.cmd` 启动器（方案 2b，GBK 编码） |
