# build 202 验证记录

## 界面

- “待释放内容”和“最近一次自动释放”：移除 201 的方块图标，直接复用“已保存”页卡片的 `PlatformTag`，放在第二行开头。标题单行，超出省略。胶囊不增加行高。
- 标题和作者都没有时显示“无标题”，不重复平台名。
- 存储明细的“清理”按钮改为胶囊：主题色 14% 透明度作底，主题色文字，点击区域高 40px。

新增测试：`build202_test.dart`，2 条。

## 经批准修改的既有测试

| 测试 | 修改前 | 修改后 |
|---|---|---|
| `build198_test.dart`：`nothing is ticked at first; the button follows` | 没有 `PlatformTag` | 3 个 `PlatformTag` |
| `build200_test.dart`：`icon before the title, author alone, blocked rows open`，改名为 `capsule under the title, author alone, blocked rows open` | 没有 `PlatformTag`，图标在标题左边 | 3 个 `PlatformTag`，胶囊在标题下一行，与标题左对齐 |
| `build200_test.dart`：`a post without title and author still has a name` | “小红书” | “无标题” |
| `build201_test.dart`：`platform badges share one size and use brand colours` | 检查 201 的方块图标 | 整条删除，组件已移除，标题单行的检查移到 `build202_test.dart` |

其余断言不变。

## 门禁超时上限

James 2026-12-24 决定：Flutter 全量测试的单项上限从 600 秒调到 900 秒，其他项不变。规则写在 `AGENTS.md`，门禁脚本为 `tools/gate.ps1`。

## 修复偶发失败

预跑时 `test_temp_cleanup_test.dart` 的 `a synchronous reset followed by an open waits for real connections only` 失败一次（`database_closed`），耗时 2527 毫秒，平时为 207 到 351 毫秒。

原因在测试专用的 `HistoryDb.resetInstanceForTesting`：

- 它最多等一个未完成的打开 2 秒，超时后留一个收尾，等打开完成再关闭连接。
- sqflite 对同一个文件只有一个连接，期间重新打开的历史库拿到的是同一个连接。
- 收尾原本会检查连接是否仍在使用，但每个 `HistoryDb` 都有自己的 `BusyRetryDatabase` 包装，比较的是包装对象，永远不相同，检查等于没有。

修复：比较底层连接，并且先等同一文件的新打开完成，再决定是否关闭。不改 2 秒的等待时间，App 正常运行不走这段代码。

- 新增 `history_db_reset_test.dart`（2 条），用可控的打开顺序稳定重现：旧代码必然失败，修复后通过。
- 既有断言没有改动。`test_temp_cleanup_test.dart` 修复后单独连跑 20 次，全部通过。

## 门禁第二轮卡死

2026-12-24 第一次正式门禁的第二轮，Flutter 全量在 900 秒时超时。全部用例在 5 分 30 秒时已通过，停在 `v1161_selection_dev_option_test.dart` 的 `tearDownAll`。

- `flutter_test_config.dart`：删除临时数据库加 8 秒上限。超时打印 `[TEST_CLEANUP] WARNING delete_database_timeout`，带测试文件名、阶段和等待时长，然后继续。
- `tools/gate.ps1`：每轮汇总该警告的次数；超时后一并结束本次门禁启动、已脱离进程树的残留进程。
- 不改用例、断言和等待逻辑。

## 打开数据库的重试（198 引入，James 批准在 202 修复）

排查结果：打开过程中有日常写入，写锁被占用超过 0.1 秒时整个打开失败，sqflite 随即关闭与其他引擎共用的连接，对方之后一直报“数据库已关闭”。另外没有严格的总时限，打开成功后的写入失败时独立连接会泄漏。卡死的根源没有找到，没有证据指向重试。

| 项 | 修改 | 测试（`build202_database_test.dart`） |
|---|---|---|
| 1 | 日常写入移到打开成功之后，锁被占用时只重试那一条 | `1: …while a writer is active for a moment`、`…for too long` |
| 2 | 后续步骤失败时关闭独立连接，共用连接保留 | `2: …closes an own connection`、`…keeps the shared one` |
| 3 | 整个打开共用 10 秒，迟到的独立连接自动关闭；建库和升级不计时 | `3: an open that hangs ends in time…`（独立、共用各一条）、`3: creating the schema may take longer than the limit` |
| 4 | 打开期间 SQLite 等锁 5 秒，打开后恢复 100 毫秒加 Dart 层重试 | `4: SQLite waits five seconds during the open, briefly after it` |
| 5 | 连接被别的引擎关闭时重新打开一次并重试，记录 `event=reopen reason=closed` | `5: …` 共 7 条：并发读取只重开一次、未开始的事务、单条写入、已开始的事务不重复、重开失败才报错且之后仍可恢复、打开途中被关闭、自己关闭的不重开 |

- 共 15 条。对 201 的代码运行时 12 条失败；其余 3 条是防止改过头的检查。
- 重新打开的连接不与其他引擎共用。再次打开共用连接时，sqflite 会回滚对方正在进行的事务。
- 底层调用永不返回时，sqflite 的锁无法从 Dart 强行释放，只保证调用方不再等待。
- sqflite 在 Android 上所有连接共用一个工作线程。建库或升级等锁的 5 秒内，持锁一方也无法提交，这时由外层重试接手。日常打开不再写入，不受影响。
- `v1161_selection_dev_option_test.dart` 修改后单独连跑 20 次，全部通过，没有删除超时警告；`build202_database_test.dart` 也连跑 20 次通过。
- 门禁第一轮曾因此失败一次：`v111_upgrade_from_v1103_test.dart` 先用旧版本打开同一文件且没有关闭，sqflite 直接返回该连接，不执行升级，而移出来的日常写入总是执行。改为只在真正打开过、或上次没有做完时执行，既有测试未改。第 2 项的测试同时检查上次没做完的部分会在下次打开时补上。
