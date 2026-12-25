# Bot 项目注册表（模型 C）

五个常驻流水线 Bot（spec / dev / review / qa / merge）共用这一份注册表；三个旁路 Bot（`architect-butler` / `chief-butler` / `design-butler`）也读它，`chief-butler` 的全局 automation 通过它了解所有登记项目。
任务、automation prompt 或交接记录必须带 `project: <slug>`，Bot 按 slug 在这里查绝对路径。

## 登记规则

- `slug`：短、稳定、只含小写字母/数字/连字符，例如 `pstack`、`acme-api`。
- `path`：项目在本机的**绝对路径**，且是 git 仓库根目录。
- `remote`：`git remote get-url origin` 的输出，用来校验没走错仓库。
- `default_branch`：合并目标分支，通常是 `main`。
- 只登记长期项目；临时实验不要登记。
- 改完这张表，五个常驻流水线 Bot 下一轮就能看到（旁路 Bot 被叫到时也读，`chief-butler` 的全局 automation 也读）；不需要改 SOUL。

## 项目

| slug | path | remote | default_branch |
|---|---|---|---|
| _(待登记)_ | | | |

## 登记示例

```markdown
| acme-api | /abs/path/acme-api | git@gitlab.example.com/team/acme-api.git | main |
```

登记后自检：

```bash
./scripts/register-project.sh check
```

单项目检查：

```bash
./scripts/register-project.sh check acme-api
```
