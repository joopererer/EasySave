## Operation Rules

- 除下述验证用临时目录外，只能读写仓库目录内的文件。
- 验证用临时目录（TEMP、TMP、java.io.tmpdir 等）一律使用
  `D:\dev-cache\tmp\<任务名>\`，不得在仓库内创建验证用临时目录。
  仅允许读写当前任务对应的临时目录，不得扫描其他任务目录。
- 构建产物及构建工具自动生成的构建中间文件仍放在 `app\build\`。
- 禁止读取剪贴板，禁止读取其他 Agent / IDE 的会话记录目录
  （brains、transcripts 等），禁止扫描仓库外的磁盘目录。
  找不到需要的文档时停下来问我，不要全盘搜索。
- 磁盘剩余低于 5 GB 时停下报告，不得启动门禁或构建，由 James 清理；不得压缩、移动、删除或修改仓库内外任何文件的属性（本任务临时目录 `D:\dev-cache\tmp\<task>\` 内自己生成的文件除外）
- 禁止对 James 的手机使用 `run-as`，包括只是尝试。正式版读不到的数据，停下问 James
  （James 2027-01-01 决定）。
- 需要把 James 手机上的照片、视频、备份文件或相册清单复制到电脑上时，先说明用途并得到同意。
  只放在本任务的临时目录里。用完后先列出文件，再删除，并在汇报里说明复制和删除了什么
  （James 2027-01-01 决定）。

## Validation Gates

- 提交前跑两轮完整门禁，全部串行，每一项都要自然退出并且退出码为 0：
  扩展测试、QR 测试、扩展候选构建、扩展构建、Flutter 静态分析、
  Flutter 全量测试、Android 全量单测、debug APK 构建。
- 单项超时上限 600 秒，其中 Flutter 全量测试为 1800 秒
  （James 2026-12-29 决定，从 900 秒上调）。上限用来发现卡死，不是性能指标：
  Flutter 全量正常耗时 350 到 550 秒，波动主要来自机器负载。
- 在仓库根目录用脚本执行，不要手工拼命令：
  `pwsh -NoProfile -File tools/gate.ps1 -Task <任务名>`。
  默认跑两轮，日志和每轮的 `summary.txt` 在 `D:\dev-cache\tmp\<任务名>\gate<轮次>\`。
  任何一项失败、超时，或期间有文件变化，脚本都会停止并以退出码 1 结束。
  两轮的 `summary.txt` 都以 `ALL_OK` 结尾才算通过。运行期间不要改任何文件。
- `summary.txt` 中的 `delete_database_timeouts` 是测试收尾时删除临时数据库超时的次数。
  不为 0 说明有数据库打开停在半路，要写进报告并继续追查，即使该轮通过。
- 原生测试和 APK 构建之后，脚本各执行一次 `gradlew --stop`，让 Flutter 测试开始时没有
  空闲的 Gradle 守护进程占内存（James 2026-12-28 决定）。它会停掉
  `D:\dev-cache\gradle` 下同版本的所有守护进程，门禁期间不要用这个目录跑其他构建。
  门禁之外自己启动的构建，结束后也要执行 `gradlew --stop`，不要强制结束进程。
- `summary.txt` 在每轮开始和结束时记录可用内存 `free_memory_gb`。
- 同一个项目里不要同时运行两个 `flutter test` 进程。两个进程都要复制 `sqlite3.dll`，
  后一个会报 `PathExistsException` 并崩溃，没有测试结果。
- 不要擅自修改门禁规则或超时上限，先报告。
- 为了重现问题而临时修改产品代码时，实验结束后必须用 `git diff` 确认产品文件已恢复，
  才能启动门禁或提交，不能只相信脚本的提示（James 2026-12-30 决定）。

## Git Commit Rules

- Use the existing Git user.name and user.email.
- Never modify Git author or committer identity.
- Do not automatically add AI agents as commit co-authors.
- Do not add AI attribution trailers such as Co-authored-by
  or Made-with unless required by repository policy.
- Never execute git commit or git push without explicit
  user approval.
- Follow all repository AI disclosure requirements.
