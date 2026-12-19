import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/drive_restore_catalog_service.dart';
import '../services/drive_upload_service.dart';

/// Gateway abstraction for [CloudRestorePage] (enables fast widget tests).
abstract class CloudRestoreGateway {
  Future<RestorePlan> preparePlan({
    void Function(CatalogSyncProgress progress)? onProgress,
  });

  Future<RestoreApplyResult> applyRestore(RestorePlan plan);
}

class DefaultCloudRestoreGateway implements CloudRestoreGateway {
  const DefaultCloudRestoreGateway();

  @override
  Future<RestorePlan> preparePlan({
    void Function(CatalogSyncProgress progress)? onProgress,
  }) =>
      DriveRestoreCatalogService.prepareRestorePlan(onProgress: onProgress);

  @override
  Future<RestoreApplyResult> applyRestore(RestorePlan plan) =>
      DriveRestoreCatalogService.applyRestore(plan);
}

class CloudRestorePage extends StatefulWidget {
  const CloudRestorePage({
    super.key,
    this.gateway = const DefaultCloudRestoreGateway(),
  });

  final CloudRestoreGateway gateway;

  @override
  State<CloudRestorePage> createState() => _CloudRestorePageState();
}

enum _RestorePhase { syncing, ready, applying, done, error }

class _CloudRestorePageState extends State<CloudRestorePage> {
  _RestorePhase _phase = _RestorePhase.syncing;
  CatalogSyncProgress _progress = const CatalogSyncProgress(stage: 'listing');
  RestorePlan? _plan;
  RestoreApplyResult? _applyResult;
  String? _errorMessage;
  bool _showDeletedInSummary = false;

  @override
  void initState() {
    super.initState();
    _startSync();
  }

  Future<void> _startSync() async {
    setState(() {
      _phase = _RestorePhase.syncing;
      _progress = const CatalogSyncProgress(stage: 'listing');
      _errorMessage = null;
    });
    try {
      final plan = await widget.gateway.preparePlan(
        onProgress: (p) {
          if (!mounted) return;
          setState(() => _progress = p);
        },
      );
      if (!mounted) return;
      setState(() {
        _plan = plan;
        _phase = _RestorePhase.ready;
      });
    } on PlatformException catch (e) {
      if (!mounted) return;
      final msg = switch (e.code) {
        'not_signed_in' => '请先连接 Google Drive 账号',
        'missing_scope' || 'needs_auth' => 'Google Drive 授权已失效，请重新授权',
        _ => e.message?.isNotEmpty == true ? e.message! : e.code,
      };
      setState(() {
        _errorMessage = msg;
        _phase = _RestorePhase.error;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = '同步云端目录失败：$e';
        _phase = _RestorePhase.error;
      });
    }
  }

  Future<void> _confirmRestore() async {
    final plan = _plan;
    if (plan == null) return;
    setState(() {
      _phase = _RestorePhase.applying;
      _errorMessage = null;
    });
    try {
      final result = await widget.gateway.applyRestore(plan);
      if (!mounted) return;
      setState(() {
        _applyResult = result;
        _phase = _RestorePhase.done;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = '$e';
        _phase = _RestorePhase.error;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('从 Google Drive 恢复')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: switch (_phase) {
          _RestorePhase.syncing => _buildSyncing(theme),
          _RestorePhase.ready => _buildReady(theme),
          _RestorePhase.applying => _buildApplying(theme),
          _RestorePhase.done => _buildDone(theme),
          _RestorePhase.error => _buildError(theme),
        },
      ),
    );
  }

  Widget _buildSyncing(ThemeData theme) {
    final frac = _progress.total > 0
        ? (_progress.completed / _progress.total).clamp(0.0, 1.0)
        : null;
    final label = switch (_progress.stage) {
      'comparing_local' || 'building_summary' => _progress.displayLabel,
      _ when _progress.total > 0 =>
        '同步目录（${_progress.completed}/${_progress.total}）',
      _ => '同步目录…',
    };
    return Center(
      key: const Key('restore_syncing_view'),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(width: 220, child: LinearProgressIndicator(value: frac)),
          const SizedBox(height: 16),
          Text(label, style: theme.textTheme.bodyMedium),
        ],
      ),
    );
  }

  Widget _buildReady(ThemeData theme) {
    final plan = _plan!;
    final tags = _showDeletedInSummary
        ? plan.tagSummary.all
        : plan.tagSummary.visible;
    final tagNoteStyle = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final displayedPostsAdded = _showDeletedInSummary
        ? plan.postsAdded
        : plan.postsAddedVisible;
    final displayedCloudOnly = _showDeletedInSummary
        ? plan.filesCloudOnlyAll
        : plan.filesCloudOnlyVisible;

    return ListView(
      key: const Key('restore_ready_view'),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '恢复摘要（已在影子库预演校验）',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (plan.syncMode.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    '目录同步：${plan.syncMode} · ${plan.elapsedMs}ms（拉取 ${plan.fetchedCount} / 缓存 ${plan.cachedCount}）',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                _summaryRow('新增帖子', '$displayedPostsAdded'),
                if (tags.tagged == 0 && tags.cleared > 0)
                  _summaryRow('云端已清空标签的帖子', '${tags.cleared} 个')
                else ...[
                  _summaryRow('带标签的帖子', '${tags.tagged} 个'),
                  if (tags.different > 0)
                    Text(
                      '其中 ${tags.different} 个与本机标签不同',
                      style: tagNoteStyle,
                    ),
                  if (tags.cleared > 0)
                    Text(
                      '另有 ${tags.cleared} 个帖子在云端已清空标签',
                      style: tagNoteStyle,
                    ),
                ],
                _summaryRow('补全文件信息', '${plan.filesMeta}'),
                _summaryRow(
                  '已删除的帖子',
                  '${plan.deletedPostsCount} 个（含 ${plan.deletedPostsFilesCount} 个文件）',
                ),
                _summaryRow(
                  '帖子内已删除的文件',
                  '${plan.deletedFilesInActivePostsCount} 个',
                ),
                _summaryRow('仅在云端的文件', '$displayedCloudOnly'),
                _summaryRow('本机已有文件（免下载）', '${plan.filesFound}'),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        Card(
          child: SwitchListTile(
            key: const Key('restore_show_deleted_switch'),
            title: Text('显示已删除的帖子（${plan.deletedPostsCount} 条）'),
            subtitle: const Text('仅影响摘要与「已保存」页展示，恢复时仍按已删除状态安全写入'),
            value: _showDeletedInSummary,
            onChanged: (v) => setState(() => _showDeletedInSummary = v),
          ),
        ),
        const SizedBox(height: 20),
        FilledButton.icon(
          key: const Key('restore_confirm_button'),
          onPressed: _confirmRestore,
          icon: const Icon(Icons.restore),
          label: const Text('确认恢复'),
        ),
        const SizedBox(height: 8),
        Text(
          '恢复前将自动导出本地安全备份（保留最近 3 份），并在单一事务内写入后零差异校验。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
          textAlign: TextAlign.center,
        ),
      ],
    );
  }

  Widget _buildApplying(ThemeData theme) {
    return Center(
      key: const Key('restore_applying_view'),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          Text('正在备份并写入恢复目录…', style: theme.textTheme.bodyMedium),
        ],
      ),
    );
  }

  Widget _buildDone(ThemeData theme) {
    final res = _applyResult!;
    return ListView(
      key: const Key('restore_done_view'),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.check_circle_outline,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '目录恢复完成',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                _summaryRow('新增帖子', '${res.postsAdded}'),
                _summaryRow('补全文件信息', '${res.filesMeta}'),
                _summaryRow('隐藏的已删除项', '${res.filesDeletedHidden}'),
                _summaryRow('仅在云端的文件', '${res.filesCloudOnly}'),
                _summaryRow('已登记防重复上传', '${res.registeredDriveFiles}'),
                _summaryRow('耗时', '${res.elapsedMs}ms'),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        FilledButton(
          key: const Key('restore_done_back_button'),
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('返回'),
        ),
      ],
    );
  }

  Widget _buildError(ThemeData theme) {
    return Center(
      key: const Key('restore_error_view'),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.error_outline, size: 42, color: theme.colorScheme.error),
          const SizedBox(height: 12),
          Text(
            _errorMessage ?? '恢复失败',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: 16),
          FilledButton.tonal(
            key: const Key('restore_retry_button'),
            onPressed: _startSync,
            child: const Text('重试'),
          ),
        ],
      ),
    );
  }

  Widget _summaryRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label),
          Text(value, style: const TextStyle(fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}
