# animoig-skills

个人 Agent 技能仓库。通过 [@michengai/dsh-skills-manager](https://github.com/MichengAI/dsh-skills-manager) 插件的「发现 → 添加仓库」订阅，即可浏览并安装这里的技能。

- **仓库地址**：`anicomig/anicomig-skills`
- **技能子目录**：`skills`
- **技能数量**：33

## 目录结构

```
anicomig-skills/
├── skills/                     # ← 33 个技能，每个子目录一个
│   ├── <skill-name>/
│   │   ├── SKILL.md            #   必需：技能说明 + YAML frontmatter
│   │   ├── references/         #   可选：参考资料
│   │   ├── scripts/            #   可选：可执行脚本
│   │   └── assets/             #   可选：静态资源
│   └── ...
├── AGENTS.md                   # 给 AI Agent 看的项目上下文
├── skills.sources.json         # 每个技能的来源位置（机器可读）
├── setup-links.ps1             # 维护者用：重建 junction 链接
├── source-manifest.csv         # 技能来源归属记录
├── bundles/                    # 上游技能包元数据（非技能，不参与扫描）
│   └── obsidian-skills/
├── .gitattributes              # 统一 LF 行尾
└── README.md
```

## 在 DSH 中订阅

1. 打开 **技能管理 → 发现** 页签
2. 点 **添加仓库**
3. **仓库地址** 填 `anicomig/anicomig-skills`
   （或 `https://github.com/anicomig/anicomig-skills`）
4. **技能子目录** 填 `skills` —— 只下载技能目录，不下载其它内容
5. 确认，等待扫描完成
6. 在列表里点 **安装**，选择安装位置：

| 安装位置 | 落地路径 |
|---|---|
| **DSH** | `~/.dsh/skills` |
| **公共 Agent** | `~/.agents/skills` |
| **项目** | `<项目根>/.dsh/skills` |

> 留空「技能子目录」会扫描整个仓库，效果相同但下载量更大。

安装后，插件里的 **刷新 → 查看更新** 可预览差异并自动备份更新。

## 技能清单

| 来源 | 数量 | 说明 |
|---|---|---|
| `~/.dsh/skills` | 22 | DSH 自用技能 |
| `~/.agents/skills` | 5 | 公共 Agent 技能（coding、find-skills、git-workflow-and-versioning、pua-loop、using-superpowers） |
| Obsidian `.agents/skills` | 6 | 笔记库技能（defuddle、json-canvas、obsidian-bases、obsidian-cli、obsidian-markdown、vault-sync） |

同名技能取 `~/.dsh/skills` 那份。

## 技能命名规则

插件识别技能有硬性要求，不满足会显示为「无效」且无法安装：

| 要求 | 说明 |
|---|---|
| 必须有 `SKILL.md` | 目录内任意层级的 `SKILL.md` 都会被识别为技能 |
| 必须有 YAML frontmatter | 文件首行 `---`，且有闭合的 `---` |
| 必须有 `name` | 与目录名保持一致最佳 |
| `name` 必须 kebab-case | 只允许小写字母、数字、连字符，如 `my-skill-a` |
| 必须有 `description` | 非空，说明何时使用该技能 |

其它可选键：`disable-model-invocation`、`user-invocable`（布尔）。

## SKILL.md 模板

```markdown
---
name: my-new-skill
description: 一句话说明这个技能做什么、在什么场景下应该使用它。
---

# My New Skill

正文内容。
```

## 维护者须知

技能实体文件**不在本仓库** —— `skills/` 下每个目录都是指向本机源位置的 junction。完整说明见 **[AGENTS.md](AGENTS.md)**。

日常流程：

```powershell
# 改技能源文件后，仓库侧自动同步
git status
git add -A; git commit -m "docs: update <skill>"; git push

# 重新 clone / 换机器后重建链接
powershell -ExecutionPolicy Bypass -File .\setup-links.ps1
```

## 致谢

- `bundles/obsidian-skills/` 来自 [kepano/obsidian-skills](https://github.com/kepano/obsidian-skills)（MIT，Steph Ango）
- 其余技能来自本机各 Agent 环境，内容保持原样
