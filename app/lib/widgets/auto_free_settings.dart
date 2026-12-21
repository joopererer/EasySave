import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../services/auto_free_service.dart';

const _testClockEnabled =
    kDebugMode || bool.fromEnvironment('EASYSAVE_AUTO_FREE_TEST_CLOCK');

class AutoFreeSettings extends StatefulWidget {
  const AutoFreeSettings({
    super.key,
    required this.accountKey,
    required this.connected,
    required this.autoBackup,
  });

  final String? accountKey;
  final bool connected;
  final bool autoBackup;

  @override
  State<AutoFreeSettings> createState() => _AutoFreeSettingsState();
}

class _AutoFreeSettingsState extends State<AutoFreeSettings>
    with AutomaticKeepAliveClientMixin<AutoFreeSettings> {
  AutoFreeRule _rule = const AutoFreeRule();
  AutoFreeScanResult? _result;
  bool _loading = true, _saving = false, _scanning = false;
  String? _error;
  int _loadGeneration = 0;
  int _clockDays = 0;
  int? _lastScanAt;

  bool get _ready =>
      widget.connected && widget.accountKey != null && widget.autoBackup;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _load();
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
      _result = null;
      _lastScanAt = null;
      _error = null;
      _rule = const AutoFreeRule();
    });
    try {
      final account = widget.accountKey;
      final rule = account == null || !widget.connected
          ? const AutoFreeRule()
          : await AutoFreeService.instance.loadRule(account);
      final lastScan = account == null || !widget.connected
          ? null
          : await AutoFreeService.instance.lastScanAt(account);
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
      await AutoFreeService.instance.saveRule(account, rule);
      if (!mounted || generation != _loadGeneration) return;
      setState(() => _rule = rule);
    } catch (_) {
      if (mounted && generation == _loadGeneration) {
        setState(() => _error = '保存失败，请重试');
      }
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
      _scanning = true;
      _error = null;
      _result = null;
    });
    try {
      final result = await AutoFreeService.instance.scan(
        nowMs: _testClockEnabled && _clockDays != 0
            ? DateTime.now()
                  .add(Duration(days: _clockDays))
                  .millisecondsSinceEpoch
            : null,
      );
      final account = widget.accountKey;
      final lastScan = account == null
          ? null
          : await AutoFreeService.instance.lastScanAt(account);
      if (mounted && generation == _loadGeneration && _rule.enabled) {
        setState(() {
          _result = result;
          _lastScanAt = lastScan;
        });
      }
    } catch (_) {
      if (mounted && generation == _loadGeneration) {
        setState(() => _error = '扫描失败，请检查网络和备份状态后重试');
      }
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  Future<void> _number({required bool backupDays}) async {
    var input = backupDays
        ? _rule.backupDays.toString()
        : _rule.thresholdValue.toString();
    final value = await showDialog<double>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(backupDays ? '完整备份天数（0–365）' : '剩余空间阈值'),
        content: TextFormField(
          initialValue: input,
          onChanged: (value) => input = value,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, double.tryParse(input)),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (value == null || !mounted) return;
    final next = backupDays
        ? _rule.copyWith(
            backupDays:
                value.isFinite &&
                    value >= 0 &&
                    value <= 365 &&
                    value == value.roundToDouble()
                ? value.toInt()
                : -1,
          )
        : _rule.copyWith(thresholdValue: value);
    if (!next.valid) {
      setState(() => _error = '请输入有效范围内的数值');
      return;
    }
    await _save(next);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final editable = _ready && !_loading && !_saving && _rule.enabled;
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchListTile(
            title: const Text('自动释放提醒'),
            subtitle: Text(
              !widget.connected || widget.accountKey == null
                  ? '已暂停：请连接 Google Drive'
                  : !widget.autoBackup
                  ? '已暂停：请开启自动备份'
                  : '已备份的内容可以从手机上移除，需要时可联网查看或恢复。云端备份会保留。',
            ),
            value: _ready && _rule.enabled,
            onChanged: _ready && !_loading && !_saving
                ? (value) => _save(_rule.copyWith(enabled: value))
                : null,
          ),
          if (_rule.enabled && _ready) ...[
            if (_lastScanAt case final at?)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  '上次扫描 ${DateTime.fromMillisecondsSinceEpoch(at).toLocal().toString().substring(0, 16)}',
                ),
              ),
            SwitchListTile(
              title: const Text('每周一次'),
              value: _rule.weekly,
              onChanged: editable
                  ? (v) => _save(_rule.copyWith(weekly: v))
                  : null,
            ),
            SwitchListTile(
              title: const Text('剩余空间低于阈值'),
              value: _rule.lowSpace,
              onChanged: editable
                  ? (v) => _save(_rule.copyWith(lowSpace: v))
                  : null,
            ),
            ListTile(
              title: Text(
                '阈值 ${_rule.thresholdValue.toStringAsFixed(1)} ${_rule.thresholdUnit == 'percent' ? '%' : 'GB'}',
              ),
              onTap: editable ? () => _number(backupDays: false) : null,
              trailing: DropdownButton<String>(
                value: _rule.thresholdUnit,
                items: const [
                  DropdownMenuItem(value: 'percent', child: Text('%')),
                  DropdownMenuItem(value: 'gb', child: Text('GB')),
                ],
                onChanged: editable
                    ? (v) {
                        if (v != null) {
                          _save(
                            _rule.copyWith(
                              thresholdUnit: v,
                              thresholdValue: 10,
                            ),
                          );
                        }
                      }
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
            ListTile(
              title: const Text('保存时间'),
              trailing: DropdownButton<int>(
                value: _rule.savedDays,
                items: [
                  for (final day in [30, 90, 180])
                    DropdownMenuItem(value: day, child: Text('$day 天')),
                ],
                onChanged: editable
                    ? (v) {
                        if (v != null) _save(_rule.copyWith(savedDays: v));
                      }
                    : null,
              ),
            ),
            ListTile(
              title: const Text('完整备份满'),
              trailing: Text('${_rule.backupDays} 天'),
              onTap: editable ? () => _number(backupDays: true) : null,
            ),
            if (_testClockEnabled)
              ListTile(
                title: const Text('测试时钟（仅调试）'),
                trailing: DropdownButton<int>(
                  value: _clockDays,
                  items: [
                    for (final day in [0, 7, 30, 90, 180])
                      DropdownMenuItem(value: day, child: Text('+$day 天')),
                  ],
                  onChanged: editable && !_scanning
                      ? (v) {
                          if (v != null) setState(() => _clockDays = v);
                        }
                      : null,
                ),
              ),
            Padding(
              padding: const EdgeInsets.all(12),
              child: OutlinedButton(
                onPressed: editable && !_scanning ? _scan : null,
                child: Text(_scanning ? '正在核验…' : '扫描候选'),
              ),
            ),
            if (_result case final result?)
              Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '符合条件 ${result.groups} 组、${result.files} 个文件，约 ${(result.bytes / 1e9).toStringAsFixed(2)} GB\n'
                      '本次首次核验 ${result.newlyVerified} 组',
                    ),
                    for (final entry in result.items.take(3))
                      Text(
                        '${entry.item.coverFile.filename} · ${entry.item.files.length} 个文件',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                  ],
                ),
              ),
          ],
          if (_error case final error?)
            Padding(padding: const EdgeInsets.all(12), child: Text(error)),
        ],
      ),
    );
  }
}
