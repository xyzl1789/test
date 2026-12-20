# Operit 参考记录

本项目的角色卡、多角色协作与 API Key 池功能只参考 Operit（`AAswordman/Operit`）的公开行为，不复用其任何源码（未复制 LGPL/GPL 代码）。

- 参考仓库：<https://github.com/AAswordman/Operit>
- 参考提交：`5311d673a40ab013bec183b727b4ce69e79427b3`（2026-12-20）
- 参考范围：
  - 角色卡与角色群组卡的公开行为（`CharacterCard`、`CharacterGroupCard` 及相关管理界面）；
  - 兼容账号的多密钥池与失败轮换的公开行为（按顺序使用、遇到失败切换下一把、记录使用情况）。

本项目的实现、数据模型、存储格式与界面均为独立编写。
