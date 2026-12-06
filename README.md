# animoig-skills

个人技能仓库。通过 [@michengai/dsh-skills-manager](https://github.com/MichengAI/dsh-skills-manager) 的「发现 → 添加仓库」订阅本仓库，即可浏览并安装这里的技能。

## 仓库结构

```
anicomig-skills/
├── skills/                     # ← 技能本体，每个子目录是一个技能
│   ├── <skill-name>/
│   │   ├── SKILL.md            #   必需：技能说明 + YAML frontmatter
│   │   ├── references/         #   可选：参考资料
│   │   ├── scripts/            #   可选：可执行脚本
│   │   └── assets/             #   可选：静态资源
│   └── ...
├── bundles/                    # 上游技能包元数据（非技能，不参与扫描）
│   └── obsidian-skills/
├── source-manifest.csv         # 每个技能的来源归属
└── README.md
```

## 在 DSH 中订阅本仓库

1. 打开 **技能管理 → 发现** 页签
2. 点 **添加仓库**
3. **仓库地址**填 `anicomig/anicomig-skills`
   （或完整地址 `https://github.com/anicomig/anicomig-skills`）
4. **技能子目录**填 `skills` —— 缩小扫描范围，只下载技能目录
5. 点确认，等待扫描完成
6. 在列表里点 **安装**，选择安装位置：
   - **DSH** → `~/.dsh/skills`
   - **公共 Agent** → `~/.agents/skills`
   - **项目** → `<项目根>/.dsh/skills`

> 也可以在添加时留空「技能子目录」扫描整个仓库，效果相同，但下载量更大。

## 技能命名规则

插件识别技能有硬性要求，不满足会显示为「无效」：

| 要求 | 说明 |
|---|---|
| 必须有 `SKILL.md` | 目录内任意层级的 `SKILL.md` 都会被识别为技能 |
| 必须有 YAML frontmatter | 文件首行 `---`，且有闭合的 `---` |
| 必须有 `name` | 与目录名保持一致最佳 |
| `name` 必须 kebab-case | 只允许小写字母、数字、连字符，如 `my-skill-a` |
| 必须有 `description` | 非空，说明何时使用该技能 |

不符合规则的技能仍会出现在列表中，但状态为「无效」，无法安装。

## 添加新技能

```bash
mkdir skills/my-new-skill
$EDITOR skills/my-new-skill/SKILL.md
```

`SKILL.md` 模板：

```markdown
---
name: my-new-skill
description: 一句话说明这个技能做什么、在什么场景下应该使用它。
---

# My New Skill

正文内容。
```

提交并推送后，在插件里点 **刷新** → **查看更新**，确认后插件会自动备份本地副本再更新。

## 技能来源

`source-manifest.csv` 记录了每个技能来自哪个本机目录。合并规则为
`~/.dsh/skills` 优先于 `~/.agents/skills`，后者优先于 Obsidian 笔记库目录。

## 致谢

- `bundles/obsidian-skills/` 来自 [kepano/obsidian-skills](https://github.com/kepano/obsidian-skills)（MIT，Steph Ango）
- 其余技能来自本机各 Agent 环境，内容保持原样
