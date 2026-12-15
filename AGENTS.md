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

## Git Commit Rules

- Use the existing Git user.name and user.email.
- Never modify Git author or committer identity.
- Do not automatically add AI agents as commit co-authors.
- Do not add AI attribution trailers such as Co-authored-by
  or Made-with unless required by repository policy.
- Never execute git commit or git push without explicit
  user approval.
- Follow all repository AI disclosure requirements.
