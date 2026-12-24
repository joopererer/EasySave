import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../services/auto_free_service.dart';
import '../pages/auto_free_preview_page.dart';
import '../pages/auto_free_run_page.dart';
import '../services/auto_free_scheduler.dart';

class AutoFreeSettings extends StatefulWidget {
  const AutoFreeSettings({
    super.key,
    required this.accountKey,
    required this.connected,
    required this.autoBackup,
    this.service,
    this.showDebugClock = true,
  });

  final AutoFreeService? service;
  final bool showDebugClock;
  final String? accountKey;
  final bool connected;
  final bool autoBackup;

  @override
  State<AutoFreeSettings> createState() => _AutoFreeSettingsState();
}

class _AutoFreeSettingsState extends State<AutoFreeSettings>
    with AutomaticKeepAliveClientMixin<AutoFreeSettings>, WidgetsBindingObserver {
  AutoFreeService get _service => widget.service ?? AutoFreeService.instance;
  int _done = 0, _total = 0;
  AutoFreeRule _rule = const AutoFreeRule();
  AutoFreeScanResult? _result;
  bool _loading = true, _saving = false, _scanning = false;
  bool _rescan = false;
  String? _error;
  int _loadGeneration = 0;
  int _clockDays = 0;
  int? _lastScanAt;
  bool _notifications = true;

  bool get _ready =>
      widget.connected && widget.accountKey != null && widget.autoBackup;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
    _checkNotifications();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back from the system's notification settings.
    if (state == AppLifecycleState.resumed) _checkNotifications();
  }

  Future<void> _checkNotifications() async {
    final enabled = await AutoFreeScheduler.notificationsEnabled();
    if (mounted) setState(() => _notifications = enabled);
  }

  @override
  void didUpdateWidget(covariant AutoFreeSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.accountKey != widget.accountKey ||
        oldWidget.connected != widget.connected ||
        oldWidget.autoBackup != widget.autoBackup) {
      _load();
    }
  }

  Future<void> _load() async {
    final generation = ++_loadGeneration;
    setState(() {
      _loading = true;
      _rescan = false;
      _clockDays = 0;
      _result = null;
      _lastScanAt = null;
      _error = null;
      _rule = const AutoFreeRule();
    });
    try {
      final account = widget.accountKey;
      final rule = account == null || !widget.connected
          ? const AutoFreeRule()
          : await _service.loadRule(account);
      final lastScan = account == null || !widget.connected
          ? null
          : await _service.lastScanAt(account);
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _rule = rule;
        _lastScanAt = lastScan;
      });
    } catch (_) {
      if (mounted && generation == _loadGeneration) {
        setState(() => _error = '加载提醒设置失败，请稍后重试');
      }
    } finally {
      if (mounted && generation == _loadGeneration) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _save(AutoFreeRule rule) async {
    final account = widget.accountKey;
    if (!_ready || account == null || _saving) return;
    final generation = _loadGeneration;
    setState(() {
      _saving = true;
      _error = null;
      _result = null;
    });
    try {
      await _service.saveRule(account, rule);
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _rule = rule;
        _result = null;
        _rescan = _scanning && rule.enabled;
      });
    } catch (_) {
      if (mounted && generation == _loadGeneration) {
        setState(() => _error = '保存失败，请重试');
      }
      return;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (mounted &&
        generation == _loadGeneration &&
        rule.enabled &&
        !_scanning) {
      await _scan();
    }
  }

  Future<void> _scan() async {
    if (!_ready || !_rule.enabled || _scanning) return;
    final generation = _loadGeneration;
    setState(() {
      _done = _total = 0;
      _scanning = true;
      _error = null;
      _result = null;
    });
    try {
      final result = await _service.scan(
        onProgress: (done, total) {
          if (!mounted ||
              generation != _loadGeneration ||
              !_rule.enabled ||
              _rescan) {
            return;
          }
          setState(() {
            _done = done;
            _total = total;
          });
        },
        nowMs: kDebugMode && _clockDays != 0
            ? DateTime.now()
                  .add(Duration(days: _clockDays))
                  .millisecondsSinceEpoch
            : null,
      );
      final account = widget.accountKey;
      final lastScan = account == null
          ? null
          : await _service.lastScanAt(account);
      if (mounted &&
          generation == _loadGeneration &&
          _rule.enabled &&
          !_rescan) {
        setState(() {
          _result = result;
          _lastScanAt = lastScan;
        });
      }
    } catch (_) {
      if (mounted && generation == _loadGeneration) {
        setState(() => _error = '检查失败，请检查网络和备份状态后重试');
      }
    } finally {
      if (mounted) {
        setState(() => _scanning = false);
        if (_rescan) {
          _rescan = false;
          await _scan();
        }
      }
    }
  }

  Future<void> _threshold() async {
    final generation = _loadGeneration;
    var input = _number(_rule.thresholdValue);
    var unit = _rule.thresholdUnit;
    final next = await showDialog<AutoFreeRule>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) {
          final rule = _rule.copyWith(
            thresholdUnit: unit,
            thresholdValue: double.tryParse(input) ?? 0,
          );
          return AlertDialog(
            title: const Text('剩余空间阈值'),
            content: Row(
              children: [
                Expanded(
                  child: TextFormField(
                    initialValue: input,
                    autofocus: true,
                    decoration: InputDecoration(
                      helperText: unit == 'percent' ? '1–50' : '1–100',
                    ),
                    onChanged: (v) => update(() => input = v),
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                  ),
                ),
                const SizedBox(width: 16),
                DropdownButton<String>(
                  value: unit,
                  items: const [
                    DropdownMenuItem(value: 'percent', child: Text('%')),
                    DropdownMenuItem(value: 'gb', child: Text('GB')),
                  ],
                  onChanged: (v) => update(() => unit = v ?? unit),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: rule.valid
                    ? () => Navigator.pop(context, rule)
                    : null,
                child: const Text('确定'),
              ),
            ],
          );
        },
      ),
    );
    if (mounted && generation == _loadGeneration && next != null) {
      await _save(next);
    }
  }

  String _number(double value) =>
      value.toString().replaceFirst(RegExp(r'\.0$'), '');
  String get _low =>
      '剩余空间低于 ${_number(_rule.thresholdValue)}${_rule.thresholdUnit == 'percent' ? '%' : ' GB'}';

  String get _summary {
    final triggers = [
      if (_rule.weekly) '每周',
      if (_rule.lowSpace) '$_low 时',
      if (_rule.chargingWifi) '充电且连接非计费 Wi-Fi 时',
    ];
    if (triggers.isEmpty) return '未选择检查条件，目前只能手动检查。';
    final last = triggers.removeLast();
    final when = triggers.isEmpty ? last : '${triggers.join('、')}或$last';
    final wait = _rule.backupDays == 0
        ? '云端备份已确认'
        : '云端备份满 ${_rule.backupDays} 天';
    return 'EasySave 会在$when检查，提醒你释放保存满 ${_rule.savedDays} 天且$wait的内容。';
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final available = _ready && !_loading && !_saving;
    final editable = available && _rule.enabled;
    final theme = Theme.of(context);
    Widget heading(String title, String hint) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            title,
            style: theme.textTheme.titleMedium?.copyWith(
              color: theme.colorScheme.primary,
            ),
          ),
          Text(hint, style: theme.textTheme.bodySmall),
        ],
      ),
    );
    Widget days(
      String label,
      int value,
      List<int> choices,
      AutoFreeRule Function(int) change,
    ) => ListTile(
      title: Text(label),
      trailing: DropdownButton<int>(
        value: value,
        // Keep custom values from 188 visible until the user chooses a preset.
        items: [
          for (final day in {...choices, value})
            DropdownMenuItem(value: day, child: Text('$day 天')),
        ],
        onChanged: editable
            ? (v) {
                if (v != null) _save(change(v));
              }
            : null,
      ),
    );
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchListTile(
            title: const Text('自动释放提醒'),
            subtitle: Text(
              autoFreePausedReason(
                    widget.connected && widget.accountKey != null,
                    widget.autoBackup,
                  ) ??
                  '只提醒，不会自动删除。释放后云端备份会保留，可联网查看或恢复。',
            ),
            value: _ready && _rule.enabled,
            onChanged: available && (!_scanning || _rule.enabled)
                ? (v) => _save(_rule.copyWith(enabled: v))
                : null,
          ),
          if (_rule.enabled && _ready) ...[
            if (!_notifications)
              ListTile(
                key: const Key('auto_free_notification_hint'),
                leading: Icon(
                  Icons.notifications_off_outlined,
                  color: theme.colorScheme.error,
                ),
                title: const Text('开启通知后才能收到释放提醒'),
                trailing: const Text('去开启'),
                onTap: AutoFreeScheduler.openNotificationSettings,
              ),
            Container(
              margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(_summary),
            ),
            heading('何时检查', '满足任一即可'),
            SwitchListTile(
              title: const Text('每周一次'),
              value: _rule.weekly,
              onChanged: editable
                  ? (v) => _save(_rule.copyWith(weekly: v))
                  : null,
            ),
            ListTile(
              title: Row(
                children: [
                  Flexible(child: Text(_low)),
                  const SizedBox(width: 6),
                  const Icon(Icons.edit_outlined, size: 16),
                ],
              ),
              onTap: editable ? _threshold : null,
              trailing: Switch(
                value: _rule.lowSpace,
                onChanged: editable
                    ? (v) => _save(_rule.copyWith(lowSpace: v))
                    : null,
              ),
            ),
            SwitchListTile(
              title: const Text('充电且连接非计费 Wi-Fi'),
              value: _rule.chargingWifi,
              onChanged: editable
                  ? (v) => _save(_rule.copyWith(chargingWifi: v))
                  : null,
            ),
            const Divider(height: 1, indent: 16, endIndent: 16),
            heading('哪些内容可以释放', '需同时满足'),
            days('保存满', _rule.savedDays, AutoFreeRule.savedDayChoices, (v) => _rule.copyWith(savedDays: v)),
            days('云端备份满', _rule.backupDays, [
              0,
              3,
              7,
              14,
              30,
            ], (v) => _rule.copyWith(backupDays: v)),
            if (kDebugMode && widget.showDebugClock)
              ListTile(
                title: const Text('测试时钟（仅调试）'),
                trailing: DropdownButton<int>(
                  value: _clockDays,
                  items: [
                    for (final day in [0, 3, 7, 14, 30, 90, 180])
                      DropdownMenuItem(value: day, child: Text('+$day 天')),
                  ],
                  onChanged: editable
                      ? (v) {
                          if (v != null) setState(() => _clockDays = v);
                        }
                      : null,
                ),
              ),
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_scanning) ...[
                    Text(
                      '正在确认云端备份…${_total == 0 ? '' : ' $_done / $_total 项'}',
                    ),
                    const SizedBox(height: 8),
                    LinearProgressIndicator(
                      value: _total == 0 ? null : _done / _total,
                    ),
                  ] else ...[
                    if (_lastScanAt case final at?)
                      Text(
                        '上次检查 ${DateTime.fromMillisecondsSinceEpoch(at).toLocal().toString().substring(0, 16)}',
                        style: theme.textTheme.bodySmall,
                      ),
                    if (_result case final result?) ...[
                      const SizedBox(height: 8),
                      Text(
                        result.posts == 0
                            ? '暂无可释放内容'
                            : '可释放 ${autoFreeCount(result.posts, result.files)}，${autoFreeSize(result.bytes)}',
                        style: theme.textTheme.titleMedium,
                      ),
                    ],
                    const SizedBox(height: 8),
                    OutlinedButton(
                      onPressed: editable ? _scan : null,
                      child: const Text('立即检查'),
                    ),
                  ],
                ],
              ),
            ),
            ListTile(
              key: const Key('auto_free_preview_entry'),
              title: const Text('待释放内容'),
              subtitle: const Text('选择要释放的帖子'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) => AutoFreePreviewPage(initial: _result),
                ),
              ),
            ),
          ],
          // Also while the reminder is off: what it released can still be restored.
          ListTile(
            key: const Key('auto_free_run_entry'),
            title: const Text('最近一次自动释放'),
            subtitle: const Text('查看结果，或从 Drive 恢复'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push<void>(
              MaterialPageRoute(builder: (_) => const AutoFreeRunPage()),
            ),
          ),
          if (_error case final error?)
            Padding(padding: const EdgeInsets.all(12), child: Text(error)),
        ],
      ),
    );
  }
}
