## Operation Rules

- 除下述验证用临时目录外，只能读写仓库目录内的文件。
- 验证用临时目录（TEMP、TMP、java.io.tmpdir 等）一律使用
  `D:\dev-cache\tmp\<任务名>\`，不得在仓库内创建验证用临时目录。
  仅允许读写当前任务对应的临时目录，不得扫描其他任务目录。
- 构建产物及构建工具自动生成的构建中间文件仍放在 `app\build\`。
- 禁止读取剪贴板，禁止读取其他 Agent / IDE 的会话记录目录
  （brains、transcripts 等），禁止扫描仓库外的磁盘目录。
  找不到需要的文档时停下来问我，不要全盘搜索。
- 磁盘空间不足时停下报告，由 James 清理；不得压缩、移动、删除或修改仓库内外任何文件的属性（本任务临时目录 `D:\dev-cache\tmp\<task>\` 内自己生成的文件除外）

## Validation Gates

- 提交前跑两轮完整门禁，全部串行，每一项都要自然退出并且退出码为 0：
  扩展测试、QR 测试、扩展候选构建、扩展构建、Flutter 静态分析、
  Flutter 全量测试、Android 全量单测、debug APK 构建。
- 单项超时上限 600 秒，其中 Flutter 全量测试为 900 秒
  （James 2026-12-24 决定，从 600 秒上调）。上限用来发现卡死，不是性能指标：
  Flutter 全量正常耗时 350 到 550 秒，波动主要来自机器负载。
- 在仓库根目录用脚本执行，不要手工拼命令：
  `pwsh -NoProfile -File tools/gate.ps1 -Task <任务名>`。
  默认跑两轮，日志和每轮的 `summary.txt` 在 `D:\dev-cache\tmp\<任务名>\gate<轮次>\`。
  任何一项失败、超时，或期间有文件变化，脚本都会停止并以退出码 1 结束。
  两轮的 `summary.txt` 都以 `ALL_OK` 结尾才算通过。运行期间不要改任何文件。
- `summary.txt` 中的 `delete_database_timeouts` 是测试收尾时删除临时数据库超时的次数。
  不为 0 说明有数据库打开停在半路，要写进报告并继续追查，即使该轮通过。
- 不要擅自修改门禁规则或超时上限，先报告。

## Git Commit Rules

- Use the existing Git user.name and user.email.
- Never modify Git author or committer identity.
- Do not automatically add AI agents as commit co-authors.
- Do not add AI attribution trailers such as Co-authored-by
  or Made-with unless required by repository policy.
- Never execute git commit or git push without explicit
  user approval.
- Follow all repository AI disclosure requirements.
