# build 201 验证记录

## 界面

- 平台图标改为统一 18px 的圆角底块，底色为平台原色，标志为白色。“待释放内容”和“最近一次自动释放”共用。
- 这两页的标题为 15px，只显示一行，超出省略。
- 存储明细所有类别的标题行高度相同，有无“清理”按钮不影响间距。

新增测试：`build201_test.dart`，2 条。

## 拆分 `v111_batch3_scroll_position_test.dart`

拆分前是 1 个文件，16 条用例。拆分后是 5 个测试文件，仍为 16 条：

| 文件 | 用例数 | 内容 |
|---|---|---|
| `v111_batch3_scroll_position_test.dart` | 7 | 位置规则 |
| `v111_batch3_scroll_position_modes_test.dart` | 2 | 切换模式 |
| `v111_batch3_scroll_position_filter_test.dart` | 2 | 筛选和排序 |
| `v111_batch3_scroll_position_data_test.dart` | 3 | 刷新、新增和减少记录 |
| `v111_batch3_scroll_position_layout_test.dart` | 2 | 切换布局和延迟布局 |

公共的数据准备、`settle`、`setUpAll` 和 `tearDown` 移到 `test/support/scroll_position_support.dart`。

用脚本比对了拆分前后的用例：名称和正文逐字一致，断言和等待逻辑没有改动。每个文件保留原来的 90 秒超时。

拆分前的参考耗时（200 的两轮门禁）：该文件累计 93 秒和 107 秒，Flutter 全量 513 秒和 543 秒。
