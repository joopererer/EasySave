// The settings of the 我的 page by name, for its groups and for the search
// (v1.20 build 219). The search knows names and descriptions of settings only:
// no posts, tags, accounts or album names.

import 'package:flutter/material.dart';

import 'storage_usage_page.dart';

enum MineSection {
  accounts('账号'),
  cloud('云备份与空间'),
  download('下载'),
  shortcuts('快捷入口'),
  library('标签与本地备份'),
  advanced('高级'),
  about('关于'),
  developer('开发者选项');

  const MineSection(this.title);
  final String title;
}

/// Every setting of the page in the order it is shown. [words] is what the
/// search finds it by, besides its title.
enum MineItem {
  accounts(
    MineSection.accounts,
    '账号登录',
    '登录 退出登录 重新检查 平台 小红书 rednote Instagram TikTok cookie',
  ),
  cloudBackup(MineSection.cloud, '云备份与释放', '自动备份到 Google Drive 谷歌 网盘 云盘 云端'),
  autoFree(MineSection.cloud, '自动释放提醒', '释放手机空间 清理 通知'),
  storageUsage(MineSection.cloud, '存储占用明细', '空间 容量 大小 清理 缓存'),
  imageFormat(
    MineSection.download,
    '图片格式',
    '小红书图片 JPG JPEG WebP HEIC 兼容 原图 画质',
  ),
  clipboard(MineSection.download, '自动检测剪贴板', '复制链接 粘贴 识别'),
  albumName(MineSection.download, '相册名称', '保存位置 文件夹 目录'),
  captionTxt(MineSection.download, '同时保存文案为 txt', '正文 文字 文本 标题'),
  bubble(MineSection.shortcuts, '悬浮球', '气泡 浮窗 悬浮窗 自启动 后台下载'),
  bubbleHide(MineSection.shortcuts, '闲置时贴边隐藏', '悬浮球 气泡 半隐藏 透明度'),
  bubblePreview(MineSection.shortcuts, '大图预览常驻', '悬浮球 气泡 长按 缩略图 视频预览'),
  backgroundToast(MineSection.shortcuts, '后台下载结果提示', '悬浮球 Toast 准备 开始 结果'),
  controlTile(MineSection.shortcuts, '添加到控制中心', '磁贴 快捷开关 快速设置 通知栏'),
  tags(MineSection.library, '标签管理', '重命名 合并 删除标签'),
  localBackup(MineSection.library, '本地备份与恢复', '导出备份文件 从文件恢复 换机 重装 迁移 导入'),
  provenance(MineSection.advanced, '保存来源信息（图片和视频）', '来源链接 作者 标题 元数据 溯源 EXIF'),
  fileName(MineSection.advanced, '文件名格式', '命名 帖子ID 序号 扩展名'),
  rebuildHistory(MineSection.advanced, '从相册重建历史', '扫描相册 读取来源信息 找回记录'),
  backfill(MineSection.advanced, '为旧文件补写来源信息', '写入元数据 历史'),
  clearCache(MineSection.advanced, '清除缓存', '清理 临时文件 空间'),
  clearPlayback(MineSection.advanced, '清除视频播放缓存', '清理 上限 128 MiB 空间'),
  failureLogs(MineSection.advanced, '下载失败日志', '脱敏 排查 导出 错误'),
  clearLog(MineSection.advanced, '清空日志', '运行日志 删除'),
  version(MineSection.about, '版本号', '关于 开发者选项'),
  parserVersion(MineSection.about, '解析器版本', '检查更新 升级'),
  exportLog(MineSection.about, '导出日志', '调试 脱敏 运行日志 反馈 排查'),
  parserCheck(MineSection.developer, '立即检查解析器更新', '开发包'),
  autoFreeRun(MineSection.developer, '立即运行后台检查', '自动释放提醒 开发包'),
  autoFreeLow(MineSection.developer, '模拟低空间触发', '自动释放提醒 开发包'),
  revisionScan(MineSection.developer, '检查云端文件历史版本', 'Drive 开发包'),
  frameTiming(MineSection.developer, '记录帧耗时', '性能 卡顿'),
  rasterProbe(MineSection.developer, '光栅化对照', '性能 帧耗时'),
  simulateFailure(MineSection.developer, '下一次下载模拟失败', '测试'),
  manualResume(MineSection.developer, '断网不自动续传（停在「点继续」）', '下载中断'),
  legacyPipeline(MineSection.developer, '使用旧下载链路（回退用）', 'TransferService'),
  badgeStyle(MineSection.developer, '备份角标样式', '云 图标'),
  selectionBar(MineSection.developer, '多选操作栏方案', '样式'),
  transferCheck(MineSection.developer, '传输服务自检', 'FakeWorker XFER'),
  transferTest(MineSection.developer, '新链路下载测试', 'OkHttp 续传'),
  restoreDryRun(MineSection.developer, '恢复预演（只读）', 'Drive 对比'),
  restoreShadow(MineSection.developer, '恢复到影子库', 'Drive 差异报告');

  const MineItem(this.section, this.title, this.words);
  final MineSection section;
  final String title;
  final String words;
}

/// A line of the results: a setting of the page itself, or one on the page
/// that [page] opens.
class SettingsHit {
  const SettingsHit(this.title, this.words, {required this.page, this.item});

  final String title;
  final String words;

  /// The entry that opens the sub page, or the setting itself.
  final MineItem page;

  /// Null for something on a sub page.
  final MineItem? item;

  String get place => item?.section.title ?? page.title;
}

final List<SettingsHit> _subPages = [
  for (final (title, words) in const [
    ('Google Drive 账号与授权', '连接 登录 断开连接 重新授权 切换账号 谷歌 网盘'),
    ('Google Drive 空间', '容量 剩余 谷歌 网盘 云盘'),
    ('自动备份', '下载完成后自动上传 Google Drive 云端'),
    ('仅在 Wi-Fi 下备份', '移动网络 流量 wifi 无线'),
    ('从 Google Drive 恢复', '云端 换机 重装 找回 谷歌 网盘'),
    ('释放空间', '清理 删除本机文件 手机空间'),
    ('上传队列', '备份进度 等待 失败'),
    ('立即检查云端', '核对 云端缺失'),
  ])
    SettingsHit(title, words, page: MineItem.cloudBackup),
  for (final (title, words) in const [
    ('自动释放提醒开关', '开启 关闭'),
    ('何时检查', '每周一次 剩余空间 低空间 阈值 充电 Wi-Fi'),
    ('保存满 N 天', '哪些内容可以释放 条件'),
    ('云端备份满 N 天', '哪些内容可以释放 条件'),
    ('待释放内容', '选择要释放的帖子 立即检查'),
    ('最近一次自动释放', '查看结果 从 Drive 恢复'),
    ('释放提醒的通知权限', '开启通知'),
  ])
    SettingsHit(title, words, page: MineItem.autoFree),
  for (final (title, words) in const [
    ('自动备份到文件夹', '本地 换机 重装'),
    ('备份文件夹', '本地 目录 位置'),
    ('上次备份时间', '本地'),
    ('立即备份', '本地 导出 历史 设置'),
    ('从文件恢复', '本地 导入 换机 重装'),
  ])
    SettingsHit(title, words, page: MineItem.localBackup),
  for (final title in storageCategoryTitles)
    SettingsHit(title, '占用 清理', page: MineItem.storageUsage),
];

/// The settings that contain every word of [query], those with a match in the
/// title first. [shown] says whether the page shows an item of its own now.
List<SettingsHit> searchSettings(
  String query, {
  required bool Function(MineItem item) shown,
}) {
  final terms = query.toLowerCase().split(RegExp(r'\s+'))
    ..removeWhere((term) => term.isEmpty);
  if (terms.isEmpty) return const [];
  final byTitle = <SettingsHit>[];
  final byWords = <SettingsHit>[];
  for (final hit in [
    for (final item in MineItem.values)
      if (shown(item))
        SettingsHit(item.title, item.words, page: item, item: item),
    ..._subPages,
  ]) {
    final title = hit.title.toLowerCase();
    final all = '$title ${hit.words.toLowerCase()}';
    if (terms.every(title.contains)) {
      byTitle.add(hit);
    } else if (terms.every(all.contains)) {
      byWords.add(hit);
    }
  }
  return [...byTitle, ...byWords];
}

class SettingsResults extends StatelessWidget {
  const SettingsResults({
    super.key,
    required this.query,
    required this.shown,
    required this.onOpen,
  });

  final String query;
  final bool Function(MineItem item) shown;
  final void Function(SettingsHit hit) onOpen;

  @override
  Widget build(BuildContext context) {
    final hits = searchSettings(query, shown: shown);
    if (hits.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            query.trim().isEmpty ? '输入设置名称，例如“缓存”' : '没有找到相关设置',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }
    return ListView.builder(
      itemCount: hits.length,
      itemBuilder: (context, index) {
        final hit = hits[index];
        return ListTile(
          title: Text(hit.title),
          subtitle: Text(hit.place),
          trailing: hit.item == null ? const Icon(Icons.chevron_right) : null,
          onTap: () => onOpen(hit),
        );
      },
    );
  }
}
