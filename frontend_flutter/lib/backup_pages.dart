import 'dart:async';
import 'dart:convert';

import 'package:prism_ui/prism_ui.dart' as prism;

import 'app_bridge.dart';
import 'prism_widgets.dart';

String _backupErrorMessage(Object error) =>
    error is StateError ? '${error.message}' : error.toString();

String _backupConnectionResult(BuildContext context, String service, bool ok) {
  if (Localizations.localeOf(context).languageCode == 'zh') {
    return '$service 连接测试${ok ? '成功' : '失败'}';
  }
  return '$service connection test ${ok ? 'passed' : 'failed'}';
}

String _backupSettingsSaved(BuildContext context) =>
    Localizations.localeOf(context).languageCode == 'zh'
    ? '设置已保存'
    : 'Settings saved';

String _formatTransferRate(dynamic rawBps) {
  final bps = (rawBps is num)
      ? rawBps.toDouble()
      : double.tryParse('$rawBps') ?? 0;
  if (bps <= 0) return '';
  return '${formatByteSize(bps, fallback: '0 B')}/s';
}

String _formatBackupResultSummary(Map<String, dynamic> result) {
  final parts = <String>[];
  final baseMessage = (result['message'] ?? '').toString().trim();
  if (baseMessage.isNotEmpty) {
    parts.add(baseMessage);
  }

  final remoteWarning = (result['remoteWarning'] ?? '').toString().trim();
  if (remoteWarning.isNotEmpty) parts.add('提示：$remoteWarning');

  final created = (result['createdCount'] as num?)?.toInt() ?? 0;
  final overwritten = (result['overwrittenCount'] as num?)?.toInt() ?? 0;
  final renamed = (result['renamedCount'] as num?)?.toInt() ?? 0;
  if (created > 0 || overwritten > 0 || renamed > 0) {
    parts.add('实例导入统计：新建 $created · 覆盖 $overwritten · 重命名 $renamed');
  }

  final failedComponents = (result['failedComponents'] as List? ?? [])
      .whereType<Map>()
      .map((row) => Map<String, dynamic>.from(row))
      .toList();
  if (failedComponents.isNotEmpty) {
    final items = failedComponents
        .take(3)
        .map((item) {
          final name = (item['componentName'] ?? item['componentId'] ?? '未知组件')
              .toString();
          final err = (item['error'] ?? '').toString();
          return err.isEmpty ? name : '$name（$err）';
        })
        .join('；');
    final suffix = failedComponents.length > 3
        ? ' 等 ${failedComponents.length} 项'
        : '';
    parts.add('部分组件失败：$items$suffix');
  }

  final warnings = (result['warnings'] as List? ?? [])
      .map((item) => item.toString().trim())
      .where((item) => item.isNotEmpty)
      .toList();
  if (warnings.isNotEmpty) {
    final preview = warnings.take(2).join('；');
    final suffix = warnings.length > 2 ? ' 等 ${warnings.length} 条警告' : '';
    parts.add('提示：$preview$suffix');
  }

  return parts.isEmpty ? '操作完成' : parts.join('\n');
}

(String, PrismTone) _scheduleStatusInfo(String status) => switch (status) {
  'running' => ('运行中', PrismTone.info),
  'success' => ('成功', PrismTone.success),
  'skipped' => ('已跳过', PrismTone.warning),
  'failed' => ('失败', PrismTone.danger),
  _ => ('从未执行', PrismTone.neutral),
};

(String, PrismTone) _backupPackageBadge(
  Map<String, dynamic> backup, {
  required bool isLocal,
}) {
  if (backup['metadataOrphan'] == true) {
    return ('备份文件缺失', PrismTone.danger);
  }
  if (isLocal &&
      backup.containsKey('metadataAvailable') &&
      backup['metadataAvailable'] == false) {
    return ('信息不可用', PrismTone.warning);
  }
  final packageType = (backup['packageType'] ?? '').toString().trim();
  final profileCount = (backup['profileCount'] as num?)?.toInt() ?? 0;
  return switch (packageType) {
    'full' => ('全量', PrismTone.primary),
    'profile' => (profileCount > 1 ? '多实例' : '单实例', PrismTone.info),
    _ => ('信息不可用', PrismTone.neutral),
  };
}

class _TestResultState {
  const _TestResultState({required this.ok, required this.message});

  final bool ok;
  final String message;
}

typedef BackupExportDraft = ({
  Set<String> destinations,
  List<String>? profileIds,
});

class BackupPage extends StatefulWidget {
  const BackupPage({
    super.key,
    required this.onOpenS3,
    required this.onOpenOpenList,
    required this.onConfigureExport,
    required this.takeExportDraft,
  });

  final VoidCallback onOpenS3;
  final VoidCallback onOpenOpenList;
  final void Function(String channel, BackupExportDraft draft) onConfigureExport;
  final BackupExportDraft? Function() takeExportDraft;

  @override
  State<BackupPage> createState() => _BackupPageState();
}

mixin _BackupProfileImportFlow<T extends StatefulWidget> on State<T> {
  Future<List<Map<String, dynamic>>?> _confirmProfileImport(
    Map<String, dynamic> preview,
  ) async {
    final profiles = (preview['profiles'] as List? ?? [])
        .whereType<Map>()
        .map((row) => Map<String, dynamic>.from(row))
        .toList();
    final conflictCount = (preview['conflictCount'] as num?)?.toInt() ?? 0;
    final actions = profiles.map((profile) {
      return <String, dynamic>{
        'sourceProfileId': profile['sourceProfileId'],
        'sourceIndex': profile['sourceIndex'] ?? 0,
        'mode': profile['suggestedAction'] ?? 'new',
        'profileName':
            profile['suggestedProfileName'] ??
            profile['sourceProfileName'] ??
            '',
      };
    }).toList();

    return showPrismDialog<List<Map<String, dynamic>>>(
      context: context,
      useRootNavigator: false,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) {
          final colors = prism.Theme.of(context).colorScheme;
          final hasOverwrite = actions.any((a) => a['mode'] == 'overwrite');
          return PrismDialog(
            title: Text('导入 ${preview['profileCount'] ?? profiles.length} 个实例'),
            content: SizedBox(
              width: 620,
              height: 480,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: 12,
                    runSpacing: 10,
                    children: [
                      PrismBadge(
                        label:
                            '共 ${preview['profileCount'] ?? profiles.length} 个实例',
                        tone: PrismTone.info,
                        glyph: AntGlyphs.browser,
                      ),
                      if (conflictCount > 0)
                        PrismBadge(
                          label: '$conflictCount 个冲突需确认',
                          tone: PrismTone.warning,
                          glyph: AntGlyphs.warning,
                        )
                      else
                        const PrismBadge(
                          label: '无冲突',
                          tone: PrismTone.success,
                          glyph: AntGlyphs.checkCircle,
                        ),
                    ],
                  ),
                  if (hasOverwrite) ...[
                    const SizedBox(height: 14),
                    const PrismBanner(
                      tone: PrismTone.warning,
                      title: '覆盖提示',
                      message: '选择「覆盖匹配实例」时，原实例数据会先移入回收站，再由备份包数据替换。',
                    ),
                  ],
                  const SizedBox(height: 14),
                  Expanded(
                    child: ListView.separated(
                      itemCount: profiles.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 14),
                      itemBuilder: (context, index) {
                        final profile = profiles[index];
                        final action = actions[index];
                        final canOverwrite = profile['canOverwrite'] == true;
                        final matchType = (profile['matchType'] ?? '')
                            .toString()
                            .trim();
                        final sourceNameCollision =
                            profile['sourceNameCollision'] == true;
                        final sourceTargetCollision =
                            profile['sourceTargetCollision'] == true;
                        final ambiguous = profile['ambiguous'] == true;
                        final targetRunning = profile['targetRunning'] == true;
                        final targetName = (profile['targetProfileName'] ?? '')
                            .toString();
                        final sourceName =
                            (profile['sourceProfileName'] ?? '未命名实例')
                                .toString();
                        final choices = <String>[
                          'new',
                          if (canOverwrite) 'overwrite',
                          'rename',
                        ];
                        final currentMode = choices.contains(action['mode'])
                            ? action['mode'] as String
                            : 'new';
                        final conflictReasons = <String>[
                          if (sourceNameCollision) '备份包内存在重名实例',
                          if (sourceTargetCollision) '多个导入实例匹配到同一本机实例',
                          if (ambiguous) '本机存在多个同名实例（匹配不唯一）',
                          if (targetRunning) '本机目标实例正在运行，无法覆盖',
                        ];

                        return PrismHoverGlow(
                          radius: prism.AppCorner.lg,
                          child: prism.Surface(
                            color: colors.surfaceContainerLow,
                            shape: prism.AppShape.lg,
                            child: Padding(
                              padding: const EdgeInsets.all(14),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Wrap(
                                    spacing: 10,
                                    runSpacing: 8,
                                    crossAxisAlignment: WrapCrossAlignment.center,
                                    children: [
                                      Text(
                                        sourceName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: prism.AppTextStyle.subheadline.of(
                                          context,
                                          emphasized: true,
                                        ),
                                      ),
                                      if (matchType == 'id')
                                        const PrismBadge(
                                          label: 'ID 匹配',
                                          tone: PrismTone.info,
                                        )
                                      else if (matchType == 'name')
                                        const PrismBadge(
                                          label: '名称匹配',
                                          tone: PrismTone.warning,
                                        ),
                                      if (targetRunning)
                                        const PrismBadge(
                                          label: '运行中',
                                          tone: PrismTone.danger,
                                        ),
                                    ],
                                  ),
                                  if (targetName.isNotEmpty) ...[
                                    const SizedBox(height: 6),
                                    Text(
                                      '匹配到本机实例：$targetName',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: prism.AppTextStyle.caption1
                                          .of(context)
                                          .copyWith(
                                            color: colors.onSurfaceVariant,
                                          ),
                                    ),
                                  ],
                                  if (conflictReasons.isNotEmpty) ...[
                                    const SizedBox(height: 8),
                                    Wrap(
                                      spacing: 10,
                                      runSpacing: 6,
                                      children: [
                                        for (final reason in conflictReasons)
                                          PrismBadge(
                                            label: reason,
                                            tone: PrismTone.warning,
                                            glyph: AntGlyphs.warning,
                                          ),
                                      ],
                                    ),
                                  ],
                                  const SizedBox(height: 12),
                                  PrismDropdownField<String>(
                                    value: currentMode,
                                    items: [
                                      const PrismDropdownItem(
                                        value: 'new',
                                        child: Text('新建实例'),
                                      ),
                                      if (canOverwrite)
                                        const PrismDropdownItem(
                                          value: 'overwrite',
                                          child: Text('覆盖匹配实例'),
                                        ),
                                      const PrismDropdownItem(
                                        value: 'rename',
                                        child: Text('重命名导入'),
                                      ),
                                    ],
                                    decoration: const PrismInputDecoration(
                                      labelText: '导入方式',
                                    ),
                                    onChanged: (value) {
                                      if (value == null) return;
                                      setDialog(() {
                                        action['mode'] = value;
                                        if (value == 'rename') {
                                          action['profileName'] =
                                              profile['suggestedProfileName'] ??
                                              '$sourceName-副本';
                                        }
                                      });
                                    },
                                  ),
                                  if (currentMode == 'rename') ...[
                                    const SizedBox(height: 12),
                                    PrismTextFormField(
                                      key: ValueKey('backup-import-name-$index'),
                                      initialValue: (action['profileName'] ?? '')
                                          .toString(),
                                      decoration: const PrismInputDecoration(
                                        labelText: '导入后的名称',
                                      ),
                                      onChanged: (value) => setDialog(
                                        () => action['profileName'] = value,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              prism.TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消'),
              ),
              prism.FilledButton(
                onPressed:
                    actions.any(
                      (action) =>
                          action['mode'] == 'rename' &&
                          (action['profileName'] ?? '')
                              .toString()
                              .trim()
                              .isEmpty,
                    )
                    ? null
                    : () => Navigator.pop(context, actions),
                child: const Text('继续导入'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<Map<String, dynamic>?> _importWithPasswordDialog(
    Future<Map<String, dynamic>> Function(String password) performImport,
  ) async {
    final password = TextEditingController();
    var obscure = true;
    var submitting = false;
    var error = '';

    final result = await showPrismDialog<Map<String, dynamic>>(
      context: context,
      barrierDismissible: false,
      useRootNavigator: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialog) {
          Future<void> submit({required bool skipPassword}) async {
            final value = skipPassword ? '' : password.text;
            if (!skipPassword && value.isNotEmpty && value.runes.length < 8) {
              setDialog(() => error = '迁移密码至少需要 8 个字符，或留空跳过登录态恢复');
              return;
            }
            setDialog(() {
              submitting = true;
              error = '';
            });
            try {
              final imported = await performImport(value);
              if (dialogContext.mounted) {
                Navigator.pop(dialogContext, imported);
              }
            } catch (err) {
              final text = err.toString();
              if (dialogContext.mounted) {
                setDialog(() {
                  submitting = false;
                  error = text;
                });
              }
            }
          }

          return PrismDialog(
            title: const Text('恢复登录态'),
            content: SizedBox(
              width: 440,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '此备份包包含加密的跨设备登录态。输入导出时设置的迁移密码即可恢复 Cookie；留空或点击「跳过登录态」仅恢复配置。',
                    style: prism.AppTextStyle.footnote.of(dialogContext),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: PrismTextField(
                          controller: password,
                          obscureText: obscure,
                          enabled: !submitting,
                          onSubmitted: (_) => submit(skipPassword: false),
                          decoration: PrismInputDecoration(
                            labelText: '迁移密码（至少 8 个字符，可留空）',
                            errorText: error.isEmpty ? null : error,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Padding(
                        padding: const EdgeInsets.only(top: 28),
                        child: prism.IconButton(
                          tooltip: obscure ? '显示密码' : '隐藏密码',
                          onPressed: submitting
                              ? null
                              : () => setDialog(() => obscure = !obscure),
                          icon: PrismGlyph(
                            obscure ? AntGlyphs.eye : AntGlyphs.eyeOff,
                            size: 18,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (error.isNotEmpty) ...[
                    const SizedBox(height: 14),
                    PrismBanner(tone: PrismTone.danger, message: error),
                  ],
                ],
              ),
            ),
            actions: [
              prism.TextButton(
                onPressed: submitting
                    ? null
                    : () => Navigator.pop(dialogContext),
                child: const Text('取消'),
              ),
              prism.OutlinedButton(
                onPressed: submitting ? null : () => submit(skipPassword: true),
                child: const Text('跳过登录态'),
              ),
              prism.FilledButton(
                onPressed: submitting
                    ? null
                    : () => submit(skipPassword: false),
                child: Text(submitting ? '恢复中…' : '确认并导入'),
              ),
            ],
          );
        },
      ),
    );
    password.dispose();
    return result;
  }

  Future<Map<String, dynamic>> _completeProfileImport(
    Map<String, dynamic> result,
  ) async {
    if (result['cancelled'] == true ||
        result['requiresProfileImportConfirmation'] != true) {
      return result;
    }
    final preview = Map<String, dynamic>.from(
      (result['profileImportPreview'] as Map?) ?? result,
    );
    final actions = await _confirmProfileImport(preview);
    if (actions == null) {
      return {'cancelled': true, 'message': '已取消导入'};
    }

    Future<Map<String, dynamic>> invokeImport(String password) async {
      final imported = await AppBridge.call(
        'BrowserProfilePackageImportWithOptions',
        [
          preview['zipPath'] ?? result['zipPath'],
          {
            'conflictMode': 'new',
            'confirmConflict': true,
            'actions': actions,
            'portableSessionPassword': password,
          },
        ],
      );
      return imported is Map
          ? Map<String, dynamic>.from(imported)
          : <String, dynamic>{'message': imported?.toString() ?? '导入完成'};
    }

    if (preview['portableSessionAvailable'] == true) {
      final imported = await _importWithPasswordDialog(invokeImport);
      if (imported == null) {
        return {'cancelled': true, 'message': '已取消导入'};
      }
      return imported;
    }
    return invokeImport('');
  }
}

class _BackupPageState extends State<BackupPage>
    with _BackupProfileImportFlow<BackupPage> {
  int _historyTab = 0; // 0: local, 1: openlist, 2: s3
  String _directory = '';
  List<Map<String, dynamic>> _localBackups = [];
  List<Map<String, dynamic>> _openListBackups = [];
  List<Map<String, dynamic>> _s3Backups = [];
  bool _openListConfigured = false;
  bool _s3Configured = false;
  bool _openListLoaded = false;
  bool _s3Loaded = false;
  Map<String, String> _openListPayload = {};
  Map<String, String> _s3Payload = {};
  Map<String, dynamic> _scheduleSettings = {};
  bool _loading = true;
  final Set<int> _loadingRemote = {};
  final Map<int, String> _remoteHistoryErrors = {};
  String _busy = '';

  Map<String, dynamic>? _activeProgress;
  String _progressKind = '';
  String? _backupOperationId;
  String? _finishedBackupOperationId;
  bool _cancelRequested = false;
  final List<String> _progressLogs = [];
  late final void Function() _removeExportProgressListener;
  late final void Function() _removeImportProgressListener;

  @override
  void initState() {
    super.initState();
    _removeExportProgressListener = AppBridge.onEvent(
      'backup:export:progress',
      (payload) => _onProgressEvent('export', payload),
    );
    _removeImportProgressListener = AppBridge.onEvent(
      'backup:import:progress',
      (payload) => _onProgressEvent('import', payload),
    );
    _load().then((_) {
      if (!mounted) return;
      final draft = widget.takeExportDraft();
      if (draft != null) {
        unawaited(_continueBackup(draft));
      } else {
        unawaited(_resumeBackupProgress());
      }
    });
  }

  @override
  void dispose() {
    _removeExportProgressListener();
    _removeImportProgressListener();
    super.dispose();
  }

  void _onProgressEvent(String kind, dynamic payload) {
    if (!mounted || payload is! Map) return;
    final event = Map<String, dynamic>.from(payload);
    final phase = event['phase'];
    final operationId = event['operationId'] as String?;
    if (operationId != null && operationId == _finishedBackupOperationId) {
      return;
    }
    if (const {'cancelled', 'done', 'error'}.contains(phase)) {
      if (kind == 'export' && operationId != null) {
        _finishedBackupOperationId = operationId;
      }
      if (_progressKind == kind &&
          (operationId == null || _backupOperationId == null || _backupOperationId == operationId)) {
        final refresh = operationId != null && _backupOperationId == operationId && _busy.isEmpty;
        setState(() {
          _clearProgress();
          if (kind == 'export' && operationId != null) {
            if (_backupOperationId == operationId) _backupOperationId = null;
            _cancelRequested = false;
          }
        });
        if (refresh) {
          final message = (event['message'] ?? '').toString().trim();
          if (message.isNotEmpty) _message(message);
          unawaited(_load());
        }
      }
      return;
    }
    if (kind == 'export' && _cancelRequested) return;
    final ts = (event['timestamp'] ?? '').toString().trim();
    final msg = (event['message'] ?? '').toString().trim();
    final comp = (event['componentName'] ?? '').toString().trim();
    final logMessage = phase == 'packing' && comp.isNotEmpty ? '$comp · $msg' : msg;
    final isTransferUpdate = phase == 'uploading' && (event['bytesTransferred'] as num? ?? 0) > 0;
    final isPackingUpdate = phase == 'packing' && msg.startsWith('已读取 ');
    setState(() {
      if (_activeProgress == null || _progressKind != kind) _clearProgress();
      _progressKind = kind;
      if (kind == 'export' && operationId != null) _backupOperationId = operationId;
      _activeProgress = event;
      if (logMessage.isNotEmpty && !isTransferUpdate && !isPackingUpdate) {
        final line = ts.isEmpty ? logMessage : '[$ts] $logMessage';
        if (_progressLogs.isEmpty || _progressLogs.last != line) {
          _progressLogs.add(line);
          if (_progressLogs.length > 200) {
            _progressLogs.removeAt(0);
          }
        }
      }
    });
  }

  Future<void> _resumeBackupProgress() async {
    try {
      final operationId = await AppBridge.call('BackupActiveCreation');
      if (!mounted || _backupOperationId != null || operationId is! String ||
          operationId.isEmpty || operationId == _finishedBackupOperationId) return;
      setState(() {
        _backupOperationId = operationId;
        _progressKind = 'export';
        _activeProgress ??= {'message': '正在备份…'};
      });
    } catch (_) {}
  }

  Future<void> _cancelBackup() async {
    final operationId = _backupOperationId;
    if (operationId == null || _cancelRequested) return;
    setState(() => _cancelRequested = true);
    try {
      final cancelled = await AppBridge.call('BackupCancelCreation', [operationId]);
      if (mounted && cancelled != true) setState(() => _cancelRequested = false);
    } catch (error) {
      if (!mounted) return;
      setState(() => _cancelRequested = false);
      _message(_backupErrorMessage(error));
    }
  }

  void _clearProgress() {
    _activeProgress = null;
    _progressLogs.clear();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final settings = await AppBridge.call('BackupGetLocalSettings');
      _directory = (settings as Map?)?['localDirectory']?.toString() ?? '';
      final result = await AppBridge.call('BackupListLocalBackups', [
        _directory,
      ]);
      _localBackups = (result as List? ?? [])
          .whereType<Map>()
          .map((row) => Map<String, dynamic>.from(row))
          .toList();
    } catch (error) {
      if (mounted) _message(error.toString());
    }
    if (!mounted) return;
    await _loadRemoteMetadata();
    if (!mounted) return;
    setState(() => _loading = false);
    _refreshRemoteHistory();
  }

  Future<void> _loadRemoteMetadata() async {
    try {
      final ol = await AppBridge.call('BackupOpenListGetSettings');
      if (ol is Map) {
        final map = Map<String, dynamic>.from(ol);
        _openListConfigured =
            (map['baseURL'] ?? '').toString().trim().isNotEmpty &&
            map['authConfigured'] == true;
        _openListPayload = {
          'baseURL': (map['baseURL'] ?? '').toString(),
          'remotePath': (map['remotePath'] ?? '').toString(),
          'authMode': (map['authMode'] ?? 'token').toString(),
          'username': (map['username'] ?? '').toString(),
          'password': '',
          'token': '',
          'uploadRateLimitMBps': (map['uploadRateLimitMBps'] ?? 0).toString(),
        };
      }
    } catch (_) {
      _openListConfigured = false;
    }

    try {
      final s3 = await AppBridge.call('BackupS3GetSettings');
      if (s3 is Map) {
        final map = Map<String, dynamic>.from(s3);
        _s3Configured =
            (map['bucket'] ?? '').toString().trim().isNotEmpty &&
            map['credentialsConfigured'] == true;
        _s3Payload = {
          'endpoint': (map['endpoint'] ?? '').toString(),
          'region': (map['region'] ?? 'us-east-1').toString(),
          'bucket': (map['bucket'] ?? '').toString(),
          'prefix': (map['prefix'] ?? '').toString(),
          'forcePathStyle': '${map['forcePathStyle'] == true}',
          'accessKeyID': '',
          'secretAccessKey': '',
          'sessionToken': '',
        };
      }
    } catch (_) {
      _s3Configured = false;
    }

    try {
      final sched = await AppBridge.call('BackupScheduledGetSettings');
      if (sched is Map) {
        _scheduleSettings = Map<String, dynamic>.from(sched);
      }
    } catch (_) {}

    if (!_openListConfigured) {
      _openListLoaded = false;
      _openListBackups = [];
      _remoteHistoryErrors.remove(1);
    }
    if (!_s3Configured) {
      _s3Loaded = false;
      _s3Backups = [];
      _remoteHistoryErrors.remove(2);
    }
  }

  void _refreshRemoteHistory() {
    if (_historyTab == 1) {
      unawaited(_loadOpenListBackups());
    } else if (_historyTab == 2) {
      unawaited(_loadS3Backups());
    }
  }

  Future<void> _loadOpenListBackups() async {
    if (!mounted || !_openListConfigured || _loadingRemote.contains(1)) return;
    setState(() {
      _loadingRemote.add(1);
      _remoteHistoryErrors.remove(1);
    });
    try {
      final value = await AppBridge.call('BackupOpenListList', [
        _openListPayload,
      ]);
      _openListBackups = (value as List? ?? [])
          .whereType<Map>()
          .map((row) => Map<String, dynamic>.from(row))
          .toList();
      _openListLoaded = true;
    } catch (error) {
      _remoteHistoryErrors[1] = _backupErrorMessage(error);
    } finally {
      if (mounted) setState(() => _loadingRemote.remove(1));
    }
  }

  Future<void> _loadS3Backups() async {
    if (!mounted || !_s3Configured || _loadingRemote.contains(2)) return;
    setState(() {
      _loadingRemote.add(2);
      _remoteHistoryErrors.remove(2);
    });
    try {
      final value = await AppBridge.call('BackupS3List', [_s3Payload]);
      _s3Backups = (value as List? ?? [])
          .whereType<Map>()
          .map((row) => Map<String, dynamic>.from(row))
          .toList();
      _s3Loaded = true;
    } catch (error) {
      _remoteHistoryErrors[2] = _backupErrorMessage(error);
    } finally {
      if (mounted) setState(() => _loadingRemote.remove(2));
    }
  }

  void _message(String message) {
    if (mounted) showPrismNotice(context, message);
  }

  Future<void> _run(
    String key,
    Future<dynamic> Function() action, {
    bool resetProgress = false,
  }) async {
    setState(() {
      _busy = key;
      if (resetProgress) _clearProgress();
      if (key == 'backup') {
        _progressKind = 'export';
        _activeProgress = {'message': '正在准备备份…'};
      }
    });
    try {
      final result = await action();
      if (!mounted) return;
      if (result is Map) {
        if (result['cancelled'] == true) {
          if (resetProgress) setState(_clearProgress);
          if (key == 'backup' && result['message'] is String) {
            _message(result['message'] as String);
            await _load();
          }
          return;
        }
        _message(_formatBackupResultSummary(Map<String, dynamic>.from(result)));
      }
      await _load();
    } catch (error) {
      if (mounted) {
        final message = _backupErrorMessage(error);
        _message(message);
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = '';
          if (key == 'backup') {
            _finishedBackupOperationId = _backupOperationId ?? _finishedBackupOperationId;
            _backupOperationId = null;
            _cancelRequested = false;
            _clearProgress();
          }
        });
      }
    }
  }

  Future<void> _chooseDirectory() async {
    await _run('directory', () async {
      final selected = await AppBridge.call('BackupSelectLocalDirectory');
      final selectedMap = selected as Map?;
      if (selectedMap?['cancelled'] == true) return null;
      _directory = selectedMap?['localDirectory']?.toString() ?? '';
      if (_directory.isNotEmpty) {
        await AppBridge.call('BackupSaveLocalDirectory', [_directory]);
      }
      return null;
    });
  }

  Future<void> _openScheduledBackupModal() async {
    Map<String, dynamic> schedule = {};
    try {
      final raw = await AppBridge.call('BackupScheduledGetSettings');
      if (raw is Map) {
        schedule = Map<String, dynamic>.from(raw);
        if (mounted) {
          setState(
            () => _scheduleSettings = Map<String, dynamic>.from(schedule),
          );
        }
      }
    } catch (error) {
      _message('读取定时备份设置失败：$error');
      return;
    }
    if (!mounted) return;

    var enabled = schedule['enabled'] == true;
    final rawDailyTime = (schedule['dailyTime'] ?? '').toString().trim();
    var dailyTime = rawDailyTime.isEmpty ? '03:00' : rawDailyTime;
    var saving = false;
    final timeController = TextEditingController(text: dailyTime);
    var timeError = '';

    await showPrismDialog<void>(
      context: context,
      useRootNavigator: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialog) {
          final authConfigured = schedule['authConfigured'] == true;
          final status = (schedule['status'] ?? 'never').toString();
          final (statusLabel, statusTone) = _scheduleStatusInfo(status);
          final lastSuccessAt = formatDateTime(
            schedule['lastSuccessAt'],
            fallback: '',
            returnRawOnInvalid: true,
          );
          final lastError = (schedule['lastError'] ?? '').toString().trim();
          final lastRemoteName = (schedule['lastRemoteName'] ?? '')
              .toString()
              .trim();
          final recentTimes = (schedule['recentBackupTimes'] as List? ?? [])
              .map(
                (item) => formatDateTime(
                  item,
                  fallback: '',
                  returnRawOnInvalid: true,
                ),
              )
              .where((item) => item.isNotEmpty)
              .toList();
          final colors = prism.Theme.of(dialogContext).colorScheme;

          return PrismDialog(
            title: const Text('定时备份'),
            content: SizedBox(
              width: 520,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!authConfigured) ...[
                      PrismBanner(
                        tone: PrismTone.warning,
                        title: '尚未配置 OpenList',
                        message: '定时备份会自动上传到 OpenList，请先完成连接与认证配置。',
                        trailing: prism.OutlinedButton(
                          onPressed: () {
                            Navigator.pop(dialogContext);
                            widget.onOpenOpenList();
                          },
                          child: const Text('去配置'),
                        ),
                      ),
                      const SizedBox(height: 16),
                    ],
                    prism.Surface(
                      color: colors.surfaceContainerLow,
                      shape: prism.AppShape.lg,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          PrismSwitchTile(
                            title: const Text('启用每日自动备份到 OpenList'),
                            subtitle: const Text(
                              '如果触发时仍有浏览器实例运行，将自动跳过本次任务。',
                            ),
                            value: enabled,
                            onChanged: saving
                                ? null
                                : (value) => setDialog(() => enabled = value),
                          ),
                          const prism.Divider(height: 1),
                          Padding(
                            padding: const EdgeInsets.all(14),
                            child: PrismTextField(
                              controller: timeController,
                              enabled: !saving,
                              keyboardType: TextInputType.datetime,
                              decoration: PrismInputDecoration(
                                labelText: '每日执行时间（24 小时制 HH:mm）',
                                hintText: '例如 03:00',
                                errorText: timeError.isEmpty ? null : timeError,
                              ),
                              onChanged: (_) {
                                if (timeError.isNotEmpty) {
                                  setDialog(() => timeError = '');
                                }
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    prism.Surface(
                      color: colors.surfaceContainerLow,
                      shape: prism.AppShape.lg,
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Text(
                                  '执行状态',
                                  style: prism.AppTextStyle.footnote.of(
                                    dialogContext,
                                    emphasized: true,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                PrismBadge(
                                  label: statusLabel,
                                  tone: statusTone,
                                  dot: true,
                                ),
                              ],
                            ),
                            if (lastSuccessAt.isNotEmpty) ...[
                              const SizedBox(height: 8),
                              Text(
                                '上次成功：$lastSuccessAt',
                                style: prism.AppTextStyle.caption1
                                    .of(dialogContext)
                                    .copyWith(color: colors.onSurfaceVariant),
                              ),
                            ],
                            if (lastRemoteName.isNotEmpty) ...[
                              const SizedBox(height: 6),
                              Text(
                                '最近上传：$lastRemoteName',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: prism.AppTextStyle.caption1
                                    .of(dialogContext)
                                    .copyWith(color: colors.onSurfaceVariant),
                              ),
                            ],
                            if (lastError.isNotEmpty) ...[
                              const SizedBox(height: 10),
                              PrismBanner(
                                tone: PrismTone.danger,
                                message: lastError,
                              ),
                            ],
                            if (recentTimes.isNotEmpty) ...[
                              const SizedBox(height: 10),
                              Text(
                                '最近备份时间',
                                style: prism.AppTextStyle.caption1
                                    .of(dialogContext, emphasized: true)
                                    .copyWith(color: colors.onSurfaceVariant),
                              ),
                              const SizedBox(height: 6),
                              for (final time in recentTimes.take(5))
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: Text(
                                    '• $time',
                                    style: prism.AppTextStyle.caption1
                                        .of(dialogContext)
                                        .copyWith(
                                          color: colors.onSurfaceVariant,
                                        ),
                                  ),
                                ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              prism.TextButton(
                onPressed: saving ? null : () => Navigator.pop(dialogContext),
                child: const Text('关闭'),
              ),
              prism.FilledButton(
                onPressed: saving
                    ? null
                    : () async {
                        final trimmed = timeController.text.trim();
                        if (!RegExp(r'^([01]?\d|2[0-3]):[0-5]\d$')
                            .hasMatch(trimmed)) {
                          setDialog(
                            () => timeError = '请输入有效的 24 小时时间，例如 03:00',
                          );
                          return;
                        }
                        dailyTime = trimmed.length == 4 ? '0$trimmed' : trimmed;
                        setDialog(() => saving = true);
                        try {
                          final updated = await AppBridge.call(
                            'BackupScheduledSaveSettings',
                            [
                              {
                                'enabled': enabled.toString(),
                                'dailyTime': dailyTime,
                              },
                            ],
                          );
                          if (updated is Map) {
                            schedule = Map<String, dynamic>.from(updated);
                            if (mounted) {
                              setState(() {
                                _scheduleSettings = Map<String, dynamic>.from(
                                  schedule,
                                );
                              });
                            }
                          }
                          if (dialogContext.mounted) {
                            showPrismNotice(dialogContext, '定时备份设置已保存');
                            Navigator.pop(dialogContext);
                          }
                        } catch (error) {
                          if (dialogContext.mounted) {
                            setDialog(() => saving = false);
                            showPrismNotice(dialogContext, '$error');
                          }
                        }
                      },
                child: Text(saving ? '保存中…' : '保存设置'),
              ),
            ],
          );
        },
      ),
    );
    timeController.dispose();
  }

  Future<void> _restoreLocal(Map<String, dynamic> backup) async {
    final accepted = await showPrismConfirmDialog(
      context: context,
      title: '合并恢复本地备份？',
      message: '将从「${backup['name'] ?? ''}」合并恢复数据。建议先关闭浏览器实例。',
      confirmLabel: '继续恢复',
    );
    if (accepted) {
      await _run('restore', () async {
        final value = await AppBridge.call('BackupRestoreLocalPackage', [
          backup['path'],
        ]);
        if (value is Map) {
          return _completeProfileImport(Map<String, dynamic>.from(value));
        }
        return value;
      }, resetProgress: true);
    }
  }

  Future<void> _restoreRemote(String channel, String fileName) async {
    final label = channel == 'openlist' ? 'OpenList' : 'S3';
    final accepted = await showPrismConfirmDialog(
      context: context,
      title: '从 $label 合并恢复？',
      message: '将从 $label 合并恢复「$fileName」中的数据；已有数据会保留。',
      confirmLabel: '合并恢复',
    );
    if (!accepted) return;
    await _run('restore', () async {
      final result = await AppBridge.call(
        channel == 'openlist' ? 'BackupOpenListRestore' : 'BackupS3Restore',
        [channel == 'openlist' ? _openListPayload : _s3Payload, fileName],
      );
      if (result is Map) {
        return _completeProfileImport(Map<String, dynamic>.from(result));
      }
      return result;
    }, resetProgress: true);
  }

  Future<void> _downloadRemote(String channel, String fileName) async {
    await _run('download', () async {
      return AppBridge.call(
        channel == 'openlist' ? 'BackupOpenListDownload' : 'BackupS3Download',
        [channel == 'openlist' ? _openListPayload : _s3Payload, fileName],
      );
    });
  }

  Future<void> _deleteBackup(String channel, Map<String, dynamic> backup) async {
    final name = (backup['name'] ?? '').toString();
    if (name.isEmpty || _busy.isNotEmpty || _backupOperationId != null) return;
    final location = switch (channel) {
      'openlist' => 'OpenList',
      's3' => 'S3',
      _ => '本地',
    };
    final accepted = await showPrismConfirmDialog(
      context: context,
      title: '删除备份？',
      message: '将从 $location 删除「$name」及可识别的备份元数据。',
      confirmLabel: '删除',
      destructive: true,
    );
    if (!accepted || !mounted || _busy.isNotEmpty || _backupOperationId != null) return;
    await _run('delete', () => AppBridge.call('BackupDelete', [
      channel,
      name,
      backup['metadataOrphan'] == true,
      backup['metadataAvailable'] == true,
    ]));
  }

  Future<List<String>?> _selectProfileIds() async {
    final result = await AppBridge.call('BrowserProfileList');
    final profiles = (result as List? ?? [])
        .whereType<Map>()
        .map((row) => Map<String, dynamic>.from(row))
        .where((profile) => (profile['profileId'] ?? '').toString().isNotEmpty)
        .toList();
    final selected = <String>{};
    final search = TextEditingController();
    var sortOrder = 'createdAtDesc';
    final resultIds = await showPrismDialog<List<String>>(
      context: context,
      useRootNavigator: false,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) {
          final selectable = profiles
              .where((profile) => profile['running'] != true)
              .toList();
          final allSelected =
              selectable.isNotEmpty &&
              selectable.every(
                (profile) => selected.contains('${profile['profileId']}'),
              );
          final query = search.text.trim().toLowerCase();
          final visible =
              profiles.where((profile) {
                final name = '${profile['profileName'] ?? ''}'.toLowerCase();
                final id = '${profile['profileId'] ?? ''}'.toLowerCase();
                return query.isEmpty ||
                    name.contains(query) ||
                    id.contains(query);
              }).toList()..sort((left, right) {
                final leftName =
                    '${left['profileName'] ?? left['profileId'] ?? ''}'
                        .toLowerCase();
                final rightName =
                    '${right['profileName'] ?? right['profileId'] ?? ''}'
                        .toLowerCase();
                if (sortOrder == 'profileNameAsc') {
                  return leftName.compareTo(rightName);
                }
                if (sortOrder == 'profileNameDesc') {
                  return rightName.compareTo(leftName);
                }
                final leftCreated = DateTime.tryParse(
                  '${left['createdAt'] ?? ''}',
                );
                final rightCreated = DateTime.tryParse(
                  '${right['createdAt'] ?? ''}',
                );
                final comparison = leftCreated == null || rightCreated == null
                    ? leftName.compareTo(rightName)
                    : leftCreated.compareTo(rightCreated);
                return sortOrder == 'createdAtAsc' ? comparison : -comparison;
              });

          final colors = prism.Theme.of(context).colorScheme;
          return PrismDialog(
            title: const Text('选择要备份的实例'),
            content: SizedBox(
              width: 620,
              height: 460,
              child: profiles.isEmpty
                  ? const PrismEmptyState(
                      title: '没有可备份的实例',
                      glyph: AntGlyphs.browser,
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: PrismSearchBar(
                                controller: search,
                                hintText: '搜索名称或实例 ID',
                                onChanged: (_) => setDialog(() {}),
                              ),
                            ),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: 190,
                              child: PrismDropdownField<String>(
                                value: sortOrder,
                                decoration: const PrismInputDecoration(
                                  hintText: '排序方式',
                                  isDense: true,
                                ),
                                items: const [
                                  PrismDropdownItem(
                                    value: 'createdAtDesc',
                                    child: Text('创建时间：新到旧'),
                                  ),
                                  PrismDropdownItem(
                                    value: 'createdAtAsc',
                                    child: Text('创建时间：旧到新'),
                                  ),
                                  PrismDropdownItem(
                                    value: 'profileNameAsc',
                                    child: Text('名称：A 到 Z'),
                                  ),
                                  PrismDropdownItem(
                                    value: 'profileNameDesc',
                                    child: Text('名称：Z 到 A'),
                                  ),
                                ],
                                onChanged: (value) {
                                  if (value != null) {
                                    setDialog(() => sortOrder = value);
                                  }
                                },
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Expanded(
                          child: prism.Surface(
                            color: colors.surfaceContainerLow,
                            shape: prism.AppShape.lg,
                            clipBehavior: Clip.antiAlias,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                PrismListTile(
                                  title: Row(
                                    children: [
                                      const Text('全选未运行实例'),
                                      const SizedBox(width: 8),
                                      PrismBadge(
                                        label: '已选 ${selected.length} 个',
                                        tone: PrismTone.primary,
                                      ),
                                    ],
                                  ),
                                  trailing: prism.Checkbox(
                                    value: allSelected,
                                    onChanged: selectable.isEmpty
                                        ? null
                                        : (checked) => setDialog(() {
                                            if (checked == true) {
                                              selected
                                                ..clear()
                                                ..addAll(
                                                  selectable.map(
                                                    (profile) =>
                                                        '${profile['profileId']}',
                                                  ),
                                                );
                                            } else {
                                              selected.clear();
                                            }
                                          }),
                                  ),
                                  onTap: selectable.isEmpty
                                      ? null
                                      : () => setDialog(() {
                                          if (!allSelected) {
                                            selected
                                              ..clear()
                                              ..addAll(
                                                selectable.map(
                                                  (profile) =>
                                                      '${profile['profileId']}',
                                                ),
                                              );
                                          } else {
                                            selected.clear();
                                          }
                                        }),
                                ),
                                const prism.Divider(height: 1),
                                Expanded(
                                  child: visible.isEmpty
                                      ? const PrismEmptyState(
                                          title: '没有匹配的实例',
                                          glyph: AntGlyphs.search,
                                        )
                                      : ListView.separated(
                                          itemCount: visible.length,
                                          separatorBuilder: (_, __) =>
                                              const prism.Divider(height: 1),
                                          itemBuilder: (context, index) {
                                            final profile = visible[index];
                                            final id =
                                                '${profile['profileId'] ?? ''}';
                                            final running =
                                                profile['running'] == true;
                                            final checked =
                                                selected.contains(id);
                                            return PrismListTile(
                                              title: Row(
                                                children: [
                                                  Flexible(
                                                    child: Text(
                                                      '${profile['profileName'] ?? id}',
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                    ),
                                                  ),
                                                  if (running) ...[
                                                    const SizedBox(width: 8),
                                                    const PrismBadge(
                                                      label: '运行中',
                                                      tone: PrismTone.danger,
                                                    ),
                                                  ],
                                                ],
                                              ),
                                              subtitle: running
                                                  ? const Text('运行中，不能备份')
                                                  : null,
                                              trailing: prism.Checkbox(
                                                value: checked,
                                                onChanged: running
                                                    ? null
                                                    : (next) => setDialog(() {
                                                        if (next == true) {
                                                          selected.add(id);
                                                        } else {
                                                          selected.remove(id);
                                                        }
                                                      }),
                                              ),
                                              onTap: running
                                                  ? null
                                                  : () => setDialog(() {
                                                      if (!checked) {
                                                        selected.add(id);
                                                      } else {
                                                        selected.remove(id);
                                                      }
                                                    }),
                                            );
                                          },
                                        ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
            ),
            actions: [
              prism.TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消'),
              ),
              prism.FilledButton(
                onPressed: selected.isEmpty
                    ? null
                    : () => Navigator.pop(context, selected.toList()),
                child: Text('备份所选（${selected.length}）'),
              ),
            ],
          );
        },
      ),
    );
    search.dispose();
    return resultIds;
  }

  Future<String?> _askExportPassword() async {
    final password = TextEditingController();
    final confirmPassword = TextEditingController();
    var obscure = true;
    var error = '';
    final result = await showPrismDialog<String>(
      context: context,
      useRootNavigator: false,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) => PrismDialog(
          title: const Text('迁移登录态'),
          content: SizedBox(
            width: 440,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '可以设置迁移密码，将实例 Cookie 加密后一并迁移到另一台电脑。',
                  style: prism.AppTextStyle.footnote.of(context),
                ),
                const SizedBox(height: 16),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: PrismTextField(
                        controller: password,
                        obscureText: obscure,
                        onChanged: (_) {
                          if (error.isNotEmpty) setDialog(() => error = '');
                        },
                        decoration: const PrismInputDecoration(
                          labelText: '迁移密码（至少 8 个字符）',
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    prism.IconButton(
                      tooltip: obscure ? '显示密码' : '隐藏密码',
                      onPressed: () => setDialog(() => obscure = !obscure),
                      icon: PrismGlyph(
                        obscure ? AntGlyphs.eye : AntGlyphs.eyeOff,
                        size: 18,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                PrismTextField(
                  controller: confirmPassword,
                  obscureText: obscure,
                  onChanged: (_) {
                    if (error.isNotEmpty) setDialog(() => error = '');
                  },
                  decoration: PrismInputDecoration(
                    labelText: '确认迁移密码',
                    errorText: error.isEmpty ? null : error,
                  ),
                ),
              ],
            ),
          ),
          actions: [
            prism.TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            prism.OutlinedButton(
              onPressed: () => Navigator.pop(context, ''),
              child: const Text('仅导出配置'),
            ),
            prism.FilledButton(
              onPressed: () {
                if (password.text.runes.length < 8) {
                  setDialog(() => error = '密码至少需要 8 个字符');
                  return;
                }
                if (password.text != confirmPassword.text) {
                  setDialog(() => error = '两次输入的密码不一致');
                  return;
                }
                Navigator.pop(context, password.text);
              },
              child: const Text('导出配置和登录态'),
            ),
          ],
        ),
      ),
    );
    password.dispose();
    confirmPassword.dispose();
    return result;
  }

  Future<Set<String>?> _selectDestinations() async {
    await _loadRemoteMetadata();
    if (!mounted) return null;

    final selected = <String>{'local'};
    final destinations = await showPrismDialog<Set<String>>(
      context: context,
      useRootNavigator: false,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) {
          final colors = prism.Theme.of(context).colorScheme;
          final primaryTone = PrismToneColors.of(context, PrismTone.primary);
          final infoTone = PrismToneColors.of(context, PrismTone.info);
          final neutralTone = PrismToneColors.of(context, PrismTone.neutral);
          void toggle(String key, bool? checked) {
            setDialog(() {
              if (checked == true) {
                selected.add(key);
              } else {
                selected.remove(key);
              }
            });
          }

          return PrismDialog(
            title: const Text('选择备份位置'),
            content: SizedBox(
              width: 440,
              child: prism.Surface(
                color: colors.surfaceContainerLow,
                shape: prism.AppShape.lg,
                clipBehavior: Clip.antiAlias,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    PrismListTile(
                      leading: prism.Surface(
                        color: primaryTone.bg,
                        shape: prism.AppShape.md,
                        child: Padding(
                          padding: const EdgeInsets.all(8),
                          child: PrismGlyph(
                            AntGlyphs.archive,
                            size: 18,
                            color: primaryTone.fg,
                          ),
                        ),
                      ),
                      title: const Text('本地 ZIP'),
                      trailing: prism.Checkbox(
                        value: selected.contains('local'),
                        onChanged: (checked) => toggle('local', checked),
                      ),
                      onTap: () => toggle('local', !selected.contains('local')),
                    ),
                    const prism.Divider(height: 1),
                    PrismListTile(
                      leading: prism.Surface(
                        color: _openListConfigured
                            ? infoTone.bg
                            : neutralTone.bg,
                        shape: prism.AppShape.md,
                        child: Padding(
                          padding: const EdgeInsets.all(8),
                          child: PrismGlyph(
                            AntGlyphs.cloud,
                            size: 18,
                            color: _openListConfigured
                                ? infoTone.fg
                                : neutralTone.fg,
                          ),
                        ),
                      ),
                      title: Row(
                        children: [
                          const Text('OpenList'),
                          const SizedBox(width: 8),
                          PrismBadge(
                            label: _openListConfigured ? '已配置' : '未配置',
                            tone: _openListConfigured
                                ? PrismTone.success
                                : PrismTone.neutral,
                          ),
                        ],
                      ),
                      trailing: prism.Checkbox(
                        value: selected.contains('openlist'),
                        onChanged: (checked) => toggle('openlist', checked),
                      ),
                      onTap: () =>
                          toggle('openlist', !selected.contains('openlist')),
                    ),
                    const prism.Divider(height: 1),
                    PrismListTile(
                      leading: prism.Surface(
                        color: _s3Configured ? infoTone.bg : neutralTone.bg,
                        shape: prism.AppShape.md,
                        child: Padding(
                          padding: const EdgeInsets.all(8),
                          child: PrismGlyph(
                            AntGlyphs.cloudUpload,
                            size: 18,
                            color: _s3Configured ? infoTone.fg : neutralTone.fg,
                          ),
                        ),
                      ),
                      title: Row(
                        children: [
                          const Text('S3'),
                          const SizedBox(width: 8),
                          PrismBadge(
                            label: _s3Configured ? '已配置' : '未配置',
                            tone: _s3Configured
                                ? PrismTone.success
                                : PrismTone.neutral,
                          ),
                        ],
                      ),
                      trailing: prism.Checkbox(
                        value: selected.contains('s3'),
                        onChanged: (checked) => toggle('s3', checked),
                      ),
                      onTap: () => toggle('s3', !selected.contains('s3')),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              prism.TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消'),
              ),
              prism.FilledButton(
                onPressed: selected.isEmpty
                    ? null
                    : () => Navigator.pop(context, selected),
                child: const Text('继续'),
              ),
            ],
          );
        },
      ),
    );
    return destinations;
  }

  Future<void> _createBackup({Set<String>? fixedDestinations}) async {
    if (_backupOperationId != null) return;
    final scope = await showPrismDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (context) {
        final colors = prism.Theme.of(context).colorScheme;
        final primaryTone = PrismToneColors.of(context, PrismTone.primary);
        final infoTone = PrismToneColors.of(context, PrismTone.info);
        return PrismDialog(
          title: const Text('选择备份范围'),
          content: SizedBox(
            width: 480,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                PrismHoverCard(
                  radius: prism.AppCorner.lg,
                  lift: true,
                  padding: const EdgeInsets.all(14),
                  onPressed: () => Navigator.pop(context, false),
                  child: Row(
                    children: [
                      prism.Surface(
                        color: primaryTone.bg,
                        shape: prism.AppShape.md,
                        child: Padding(
                          padding: const EdgeInsets.all(10),
                          child: PrismGlyph(
                            AntGlyphs.archive,
                            size: 20,
                            color: primaryTone.fg,
                          ),
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '全量备份',
                              style: prism.AppTextStyle.subheadline.of(
                                context,
                                emphasized: true,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '保存应用配置、代理池、插件与全部托管数据。',
                              style: prism.AppTextStyle.caption1
                                  .of(context)
                                  .copyWith(color: colors.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      PrismGlyph(
                        AntGlyphs.chevronForward,
                        size: 16,
                        color: colors.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                PrismHoverCard(
                  radius: prism.AppCorner.lg,
                  lift: true,
                  padding: const EdgeInsets.all(14),
                  onPressed: () => Navigator.pop(context, true),
                  child: Row(
                    children: [
                      prism.Surface(
                        color: infoTone.bg,
                        shape: prism.AppShape.md,
                        child: Padding(
                          padding: const EdgeInsets.all(10),
                          child: PrismGlyph(
                            AntGlyphs.browser,
                            size: 20,
                            color: infoTone.fg,
                          ),
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '选择实例备份',
                              style: prism.AppTextStyle.subheadline.of(
                                context,
                                emphasized: true,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '仅导出选中的浏览器实例配置、扩展与可选登录态。',
                              style: prism.AppTextStyle.caption1
                                  .of(context)
                                  .copyWith(color: colors.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      PrismGlyph(
                        AntGlyphs.chevronForward,
                        size: 16,
                        color: colors.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          actions: [
            prism.TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
          ],
        );
      },
    );
    if (!mounted || scope == null) return;
    final destinations = fixedDestinations ?? await _selectDestinations();
    if (destinations == null) return;
    List<String> profileIds = [];
    if (scope) {
      final selected = await _selectProfileIds();
      if (selected == null || selected.isEmpty) return;
      profileIds = selected;
    }
    if (!mounted) return;
    await _continueBackup((destinations: destinations, profileIds: profileIds));
  }

  Future<void> _continueBackup(BackupExportDraft draft) async {
    final (:destinations, :profileIds) = draft;
    if (profileIds == null) {
      await _createBackup(fixedDestinations: destinations);
      return;
    }
    if (destinations.contains('openlist') && !_openListConfigured) {
      _message('保存 OpenList 设置后将继续备份');
      widget.onConfigureExport('openlist', draft);
      return;
    }
    if (destinations.contains('s3') && !_s3Configured) {
      _message('保存 S3 设置后将继续备份');
      widget.onConfigureExport('s3', draft);
      return;
    }
    var portableSessionPassword = '';
    if (profileIds.isNotEmpty) {
      final password = await _askExportPassword();
      if (!mounted || password == null) return;
      portableSessionPassword = password;
    }
    if (destinations.length == 1) {
      _historyTab = switch (destinations.single) {
        'openlist' => 1,
        's3' => 2,
        _ => 0,
      };
    }
    final operationId = DateTime.now().microsecondsSinceEpoch.toString();
    _backupOperationId = operationId;
    await _run(
      'backup',
      () => AppBridge.call('BackupCreatePackage', [
        {
          'local': destinations.contains('local').toString(),
          'openList': destinations.contains('openlist').toString(),
          's3': destinations.contains('s3').toString(),
          'operationId': operationId,
          if (profileIds.isNotEmpty) 'profileIds': jsonEncode(profileIds),
          if (portableSessionPassword.isNotEmpty)
            'portableSessionPassword': portableSessionPassword,
        },
      ]),
      resetProgress: true,
    );
  }

  Future<void> _importBackup() async {
    final yes = await showPrismConfirmDialog(
      context: context,
      title: '导入备份？',
      message: '导入会更改当前应用数据，请先确认选择了正确的备份文件。',
      confirmLabel: '继续',
    );
    if (!yes) return;
    await _run('import', () async {
      final value = await AppBridge.call('BackupImportPackage');
      if (value is! Map) return value;
      return _completeProfileImport(Map<String, dynamic>.from(value));
    }, resetProgress: true);
  }

  Widget _buildProgressSection() {
    final event = _activeProgress!;
    final colors = prism.Theme.of(context).colorScheme;
    final phase = event['phase'];
    final progressNum = (event['progress'] as num?)?.toDouble();
    final componentName = (event['componentName'] ?? '').toString().trim();
    final message = (event['message'] ?? '').toString().trim();
    final entryIndex = (event['entryIndex'] as num?)?.toInt() ?? 0;
    final entryTotal = (event['entryTotal'] as num?)?.toInt() ?? 0;
    final rate = _formatTransferRate(event['bytesPerSecond']);
    final transferred = (event['bytesTransferred'] as num?)?.toInt() ?? 0;
    final totalBytes = (event['totalBytes'] as num?)?.toInt() ?? 0;
    final progressValue = switch (phase) {
      'uploading' => totalBytes > 0 ? transferred / totalBytes : null,
      'packing' => progressNum == null ? null : progressNum / 100,
      _ => _progressKind == 'import' && progressNum != null
          ? progressNum / 100
          : null,
    };
    final kindLabel = switch (phase) {
      'packing' => '正在打包备份',
      'uploading' => '正在上传备份',
      'verifying' => '正在确认远端备份',
      'finalizing' => '正在整理备份文件',
      _ => _progressKind == 'import' ? '正在恢复备份' : '正在导出备份',
    };
    final title = _cancelRequested ? '正在取消备份…' : kindLabel;
    final showTransferDetails = phase != 'uploading' || message.isEmpty;
    final subtitleParts = <String>[
      if (entryIndex > 0 && entryTotal > 0) '$entryIndex / $entryTotal',
      if (componentName.isNotEmpty) componentName,
      if (message.isNotEmpty) message,
      if (showTransferDetails && transferred > 0 && totalBytes > 0)
        '${formatByteSize(transferred, fallback: '0 B')} / ${formatByteSize(totalBytes, fallback: '0 B')}',
      if (showTransferDetails && rate.isNotEmpty) '速度 $rate',
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PrismProgressPanel(
          title: title,
          subtitle: subtitleParts.join(' · '),
          progress: _cancelRequested ? null : progressValue?.clamp(0.0, 1.0),
          trailing: _progressKind == 'export' && _backupOperationId != null
              ? prism.OutlinedButton(
                  onPressed: _cancelRequested ? null : _cancelBackup,
                  child: const Text('取消备份'),
                )
              : null,
        ),
        if (_progressLogs.isNotEmpty) ...[
          const SizedBox(height: 12),
          prism.Surface(
            color: colors.surfaceContainerLow,
            shape: prism.AppShape.lg,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 130),
              child: ListView.builder(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                shrinkWrap: true,
                reverse: true,
                itemCount: _progressLogs.length,
                itemBuilder: (context, index) => Padding(
                  padding: const EdgeInsets.symmetric(vertical: 1.5),
                  child: Text(
                    _progressLogs[_progressLogs.length - 1 - index],
                    style: prism.AppTextStyle.caption2
                        .of(context)
                        .copyWith(
                          fontFamily: prismMonoFontFamily,
                          color: colors.onSurfaceVariant,
                        ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Uri? _openListBackupLocation() {
    final base = Uri.tryParse(_openListPayload['baseURL'] ?? '');
    if (base == null ||
        (base.scheme != 'http' && base.scheme != 'https') ||
        base.host.isEmpty ||
        base.userInfo.isNotEmpty) return null;
    return base.replace(pathSegments: [
      ...base.pathSegments.where((part) => part.isNotEmpty),
      ...(_openListPayload['remotePath'] ?? '').split('/').where((part) => part.isNotEmpty),
    ]);
  }

  String _s3BackupLocation() {
    final endpoint = (_s3Payload['endpoint'] ?? '').replaceFirst(RegExp(r'/+$'), '');
    final bucket = _s3Payload['bucket'] ?? '';
    final prefix = (_s3Payload['prefix'] ?? '').split('/').where((part) => part.isNotEmpty).join('/');
    final root = endpoint.isEmpty ? 's3://$bucket' : '$endpoint/$bucket';
    return prefix.isEmpty ? root : '$root/$prefix';
  }

  Widget _buildBackupHistoryItem(
    Map<String, dynamic> backup, {
    required String channel,
  }) {
    final isLocal = channel == 'local';
    final colors = prism.Theme.of(context).colorScheme;
    final name = (backup['name'] ?? '').toString();
    final path = (backup['path'] ?? '').toString();
    final openListLocation = channel == 'openlist' ? _openListBackupLocation() : null;
    final location = isLocal ? path : openListLocation?.toString() ??
        (channel == 's3' ? _s3BackupLocation() : '');
    final sizeText = formatByteSize(backup['size'], fallback: '0 B');
    final modifiedAt = formatDateTime(
      backup['modifiedAt'],
      fallback: '',
      returnRawOnInvalid: true,
    );
    final (badgeLabel, badgeTone) = _backupPackageBadge(
      backup,
      isLocal: isLocal,
    );
    final profileNames = (backup['profileNames'] as List? ?? [])
        .map((e) => e.toString().trim())
        .where((e) => e.isNotEmpty)
        .toList();
    final profileCount = (backup['profileCount'] as num?)?.toInt() ?? 0;
    final metadataOrphan = backup['metadataOrphan'] == true;
    final metadataUnavailable =
        isLocal &&
        backup.containsKey('metadataAvailable') &&
        backup['metadataAvailable'] == false;
    final metadataError = (backup['metadataError'] ?? '').toString().trim();
    final restoreBlocked = metadataOrphan || metadataUnavailable;

    final leadingTone = PrismToneColors.of(
      context,
      restoreBlocked
          ? (metadataOrphan ? PrismTone.danger : PrismTone.warning)
          : isLocal
          ? PrismTone.primary
          : PrismTone.info,
    );
    final leadingGlyph = switch (channel) {
      'openlist' => AntGlyphs.cloud,
      's3' => AntGlyphs.cloudUpload,
      _ => AntGlyphs.archive,
    };

    return PrismHoverGlow(
      radius: prism.AppCorner.lg,
      child: prism.Surface(
        color: colors.surfaceContainerLow,
        shape: prism.AppShape.lg,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  prism.Surface(
                    color: leadingTone.bg,
                    shape: prism.AppShape.md,
                    child: Padding(
                      padding: const EdgeInsets.all(9),
                      child: PrismGlyph(
                        leadingGlyph,
                        size: 18,
                        color: leadingTone.fg,
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 12,
                          runSpacing: 10,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              name,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: prism.AppTextStyle.subheadline.of(
                                context,
                                emphasized: true,
                              ),
                            ),
                            PrismBadge(label: badgeLabel, tone: badgeTone),
                            if ((backup['size'] as num?) != null)
                              PrismBadge(
                                label: sizeText,
                                tone: PrismTone.neutral,
                              ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          modifiedAt.isEmpty ? '时间未知' : modifiedAt,
                          style: prism.AppTextStyle.caption1
                              .of(context)
                              .copyWith(color: colors.onSurfaceVariant),
                        ),
                        if (location.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          prism.SelectableText(
                            '位置：$location',
                            style: prism.AppTextStyle.caption1
                                .of(context)
                                .copyWith(color: colors.onSurfaceVariant),
                          ),
                        ],
                        if (profileCount > 0 || profileNames.isNotEmpty) ...[
                          const SizedBox(height: 6),
                          Text(
                            profileNames.isNotEmpty
                                ? '包含 ${profileCount > 0 ? profileCount : profileNames.length} 个实例：${profileNames.take(5).join('、')}${profileNames.length > 5 ? ' 等' : ''}'
                                : '包含 $profileCount 个实例',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: prism.AppTextStyle.caption1
                                .of(context)
                                .copyWith(color: colors.onSurfaceVariant),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: 14),
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (openListLocation != null)
                        prism.IconButton(
                          tooltip: '在浏览器打开 OpenList 位置',
                          onPressed: () =>
                              AppBridge.openExternal(openListLocation.toString()),
                          icon: const PrismGlyph(AntGlyphs.openInNew, size: 18),
                        ),
                      if (isLocal)
                        prism.IconButton(
                          tooltip: '打开文件位置',
                          onPressed: path.isEmpty
                              ? null
                              : () => _run(
                                  'open',
                                  () => AppBridge.call('OpenBackupPath', [path]),
                                ),
                          icon: const PrismGlyph(AntGlyphs.folder, size: 18),
                        )
                      else
                        prism.OutlinedButton.icon(
                          onPressed: _busy.isEmpty
                              ? () => _downloadRemote(channel, name)
                              : null,
                          icon: const PrismGlyph(AntGlyphs.download, size: 15),
                          label: const Text('下载到本地'),
                        ),
                      prism.FilledButton.icon(
                        onPressed: (_busy.isEmpty && !restoreBlocked)
                            ? () => isLocal
                                  ? _restoreLocal(backup)
                                  : _restoreRemote(channel, name)
                            : null,
                        icon: const PrismGlyph(AntGlyphs.restore, size: 15),
                        label: const Text('合并恢复'),
                      ),
                      prism.IconButton(
                        tooltip: '删除备份',
                        onPressed: _busy.isEmpty &&
                                _backupOperationId == null &&
                                name.isNotEmpty
                            ? () => _deleteBackup(channel, backup)
                            : null,
                        icon: const PrismGlyph(AntGlyphs.delete, size: 18),
                      ),
                    ],
                  ),
                ],
              ),
              if (restoreBlocked) ...[
                const SizedBox(height: 12),
                PrismBanner(
                  tone: metadataOrphan ? PrismTone.danger : PrismTone.warning,
                  message: metadataOrphan
                      ? '仅找到元数据文件，对应的备份包已缺失，无法恢复。'
                      : (metadataError.isNotEmpty
                            ? '备份元数据不可用（$metadataError），已阻止恢复。'
                            : '备份包信息不可用或已损坏，已阻止恢复。'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHistoryBody() {
    if (_loading || _loadingRemote.contains(_historyTab)) {
      return const Center(child: PrismProgressIndicator());
    }
    if (_remoteHistoryErrors[_historyTab] case final error?) {
      final openList = _historyTab == 1;
      return PrismEmptyState(
        title: openList ? '读取 OpenList 备份失败' : '读取 S3 备份失败',
        subtitle: error,
        glyph: AntGlyphs.cloudOff,
        action: prism.OutlinedButton(
          onPressed: openList ? widget.onOpenOpenList : widget.onOpenS3,
          child: const Text('检查设置'),
        ),
      );
    }
    if (_historyTab == 0) {
      if (_localBackups.isEmpty) {
        return const PrismEmptyState(
          title: '没有找到本地备份',
          glyph: AntGlyphs.archive,
        );
      }
      return ListView.separated(
        padding: kPrismListPadding,
        itemCount: _localBackups.length,
        separatorBuilder: (_, __) => const SizedBox(height: 14),
        itemBuilder: (context, index) =>
            _buildBackupHistoryItem(_localBackups[index], channel: 'local'),
      );
    }
    if (_historyTab == 1) {
      if (!_openListConfigured) {
        return PrismEmptyState(
          title: '尚未配置 OpenList',
          glyph: AntGlyphs.cloudOff,
          action: PrismHoverMotion(
            child: prism.FilledButton(
              onPressed: widget.onOpenOpenList,
              child: const Text('前往配置 OpenList'),
            ),
          ),
        );
      }
      if (_openListBackups.isEmpty) {
        return const PrismEmptyState(
          title: '没有找到 OpenList 备份',
          glyph: AntGlyphs.cloud,
        );
      }
      return ListView.separated(
        padding: kPrismListPadding,
        itemCount: _openListBackups.length,
        separatorBuilder: (_, __) => const SizedBox(height: 14),
        itemBuilder: (context, index) => _buildBackupHistoryItem(
          _openListBackups[index],
          channel: 'openlist',
        ),
      );
    }
    if (!_s3Configured) {
      return PrismEmptyState(
        title: '尚未配置 S3 存储',
        glyph: AntGlyphs.cloudOff,
        action: PrismHoverMotion(
          child: prism.FilledButton(
            onPressed: widget.onOpenS3,
            child: const Text('前往配置 S3'),
          ),
        ),
      );
    }
    if (_s3Backups.isEmpty) {
      return const PrismEmptyState(
        title: '没有找到 S3 备份',
        glyph: AntGlyphs.cloud,
      );
    }
    return ListView.separated(
      padding: kPrismListPadding,
      itemCount: _s3Backups.length,
      separatorBuilder: (_, __) => const SizedBox(height: 14),
      itemBuilder: (context, index) =>
          _buildBackupHistoryItem(_s3Backups[index], channel: 's3'),
    );
  }

  void _selectHistoryTab(int value) {
    setState(() => _historyTab = value);
    _refreshRemoteHistory();
  }

  Widget _buildOverviewStrip(BuildContext context) {
    var localTotalBytes = 0.0;
    for (final backup in _localBackups) {
      final size = backup['size'];
      if (size is num) {
        localTotalBytes += size.toDouble();
      } else {
        localTotalBytes += double.tryParse('$size') ?? 0;
      }
    }
    final scheduledEnabled = _scheduleSettings['enabled'] == true;
    final rawScheduledTime = (_scheduleSettings['dailyTime'] ?? '')
        .toString()
        .trim();
    final scheduledTime = rawScheduledTime.isEmpty ? '03:00' : rawScheduledTime;
    final scheduledStatus = (_scheduleSettings['status'] ?? 'never').toString();
    final (scheduledStatusLabel, _) = _scheduleStatusInfo(scheduledStatus);

    final tiles = [
      PrismMetricTile(
        label: '本地备份',
        value: '${_localBackups.length}',
        subtitle: _localBackups.isEmpty
            ? null
            : '共 ${formatByteSize(localTotalBytes, fallback: '0 B')}',
        glyph: AntGlyphs.archive,
        tone: PrismTone.primary,
        onPressed: () => _selectHistoryTab(0),
        staggerIndex: 0,
        staggerDelay: const Duration(milliseconds: 45),
      ),
      PrismMetricTile(
        label: 'OpenList',
        value: _openListConfigured
            ? (_openListLoaded ? '${_openListBackups.length}' : '已配置')
            : '未配置',
        glyph: _openListConfigured ? AntGlyphs.cloud : AntGlyphs.cloudOff,
        tone: _openListConfigured ? PrismTone.info : PrismTone.neutral,
        onPressed: widget.onOpenOpenList,
        staggerIndex: 1,
        staggerDelay: const Duration(milliseconds: 45),
      ),
      PrismMetricTile(
        label: 'S3 存储',
        value: _s3Configured
            ? (_s3Loaded ? '${_s3Backups.length}' : '已配置')
            : '未配置',
        glyph: _s3Configured ? AntGlyphs.cloudUpload : AntGlyphs.cloudOff,
        tone: _s3Configured ? PrismTone.info : PrismTone.neutral,
        onPressed: widget.onOpenS3,
        staggerIndex: 2,
        staggerDelay: const Duration(milliseconds: 45),
      ),
      PrismMetricTile(
        label: '定时备份',
        value: scheduledEnabled ? '每日 $scheduledTime' : '未启用',
        subtitle: scheduledEnabled ? scheduledStatusLabel : null,
        glyph: AntGlyphs.schedule,
        tone: scheduledEnabled
            ? (scheduledStatus == 'failed'
                  ? PrismTone.danger
                  : PrismTone.success)
            : PrismTone.neutral,
        onPressed: _openScheduledBackupModal,
        staggerIndex: 3,
        staggerDelay: const Duration(milliseconds: 45),
      ),
    ];

    return PrismMetricGrid(tiles: tiles);
  }

  Widget _buildToolbar(BuildContext context) {
    final colors = prism.Theme.of(context).colorScheme;
    final primaryTone = PrismToneColors.of(context, PrismTone.primary);
    final directoryInfo = Row(
      children: [
        prism.Surface(
          color: primaryTone.bg,
          shape: prism.AppShape.md,
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: PrismGlyph(
              AntGlyphs.folder,
              size: 17,
              color: primaryTone.fg,
            ),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '本地备份目录',
                style: prism.AppTextStyle.caption1.of(
                  context,
                  emphasized: true,
                ),
              ),
              const SizedBox(height: 6),
              prism.SelectableText(
                _directory.isEmpty ? '尚未选择目录' : _directory,
                maxLines: 1,
                style: prism.AppTextStyle.footnote
                    .of(context)
                    .copyWith(color: colors.onSurfaceVariant),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        prism.OutlinedButton(
          onPressed: _busy.isEmpty ? _chooseDirectory : null,
          child: const Text('选择目录'),
        ),
      ],
    );

    final actionWidgets = <Widget>[
      prism.PopupAnchor(
        targetBuilder: (open) => PrismTonalButton(
          onPressed: open,
          child: const Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              PrismGlyph(AntGlyphs.tune, size: 15),
              SizedBox(width: 6),
              Text('存储与定时'),
              SizedBox(width: 4),
              PrismGlyph(AntGlyphs.chevronDown, size: 14),
            ],
          ),
        ),
        popupBuilder: (_) => prism.PopupMenu(
          items: [
            prism.PopupMenuItem(
              label: 'OpenList 配置',
              glyph: AntGlyphs.cloud,
              onPressed: widget.onOpenOpenList,
            ),
            prism.PopupMenuItem(
              label: 'S3 存储配置',
              glyph: AntGlyphs.cloudUpload,
              onPressed: widget.onOpenS3,
            ),
            prism.PopupMenuItem(
              label: '定时备份设置',
              glyph: AntGlyphs.schedule,
              onPressed: _openScheduledBackupModal,
            ),
          ],
        ),
      ),
      prism.OutlinedButton.icon(
        onPressed: _busy.isEmpty ? _importBackup : null,
        icon: const PrismGlyph(AntGlyphs.restore, size: 15),
        label: const Text('导入备份'),
      ),
      PrismHoverMotion(
        enabled: _busy.isEmpty && _backupOperationId == null,
        child: prism.FilledButton.icon(
          onPressed: _busy.isEmpty && _backupOperationId == null ? _createBackup : null,
          icon: const PrismGlyph(AntGlyphs.archive, size: 15),
          label: Text(_busy == 'backup' ? '备份中…' : '立即备份'),
        ),
      ),
    ];

    return PrismHoverCard(
      staggerIndex: 4,
      staggerDelay: const Duration(milliseconds: 45),
      radius: prism.AppCorner.xl,
      lift: true,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth >= 880) {
            return Row(
              children: [
                Expanded(child: directoryInfo),
                const SizedBox(width: 16),
                Wrap(
                  spacing: 12,
                  runSpacing: 10,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: actionWidgets,
                ),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              directoryInfo,
              const SizedBox(height: 12),
              const prism.Divider(height: 1),
              const SizedBox(height: 12),
              Wrap(
                spacing: 12,
                runSpacing: 10,
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: actionWidgets,
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildHistorySection(BuildContext context) {
    final currentCount = switch (_historyTab) {
      0 => _localBackups.length,
      1 => _openListBackups.length,
      _ => _s3Backups.length,
    };
    return PrismHoverCard(
      staggerIndex: 5,
      staggerDelay: const Duration(milliseconds: 45),
      radius: prism.AppCorner.xl,
      lift: true,
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          prism.InfoHeader(
            info: const prism.Info(label: '备份历史', glyph: AntGlyphs.history),
            actions: [
              prism.IconButton(
                tooltip: '刷新备份列表',
                onPressed: _loading ? null : _load,
                icon: const PrismGlyph(AntGlyphs.refresh, size: 16),
              ),
              PrismBadge(
                label: '$currentCount 个',
                tone: currentCount == 0 ? PrismTone.neutral : PrismTone.primary,
              ),
              SizedBox(
                width: 280,
                child: prism.SegmentedControl<int>(
                  segments: const [(0, '本地'), (1, 'OpenList'), (2, 'S3')],
                  value: _historyTab,
                  onChanged: _selectHistoryTab,
                ),
              ),
            ],
            padding: const EdgeInsets.fromLTRB(16, 12, 14, 10),
          ),
          const prism.Divider(height: 1),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
              child: prism.PageTransitionSwitcher(
                duration: PrismMotionSpec.current.pageDuration,
                transitionBuilder: PrismSlideThroughTransition.builder,
                child: KeyedSubtree(
                  key: ValueKey(_historyTab),
                  child: _buildHistoryBody(),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 4, 24, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildOverviewStrip(context),
          const SizedBox(height: 16),
          _buildToolbar(context),
          if (_activeProgress != null) ...[
            const SizedBox(height: 16),
            _buildProgressSection(),
          ],
          const SizedBox(height: 16),
          Expanded(child: _buildHistorySection(context)),
        ],
      ),
    );
  }
}

class S3ConfigPage extends StatefulWidget {
  const S3ConfigPage({
    super.key,
    required this.onBack,
    required this.onCreateBackup,
    this.onSaved,
  });
  final VoidCallback onBack;
  final VoidCallback onCreateBackup;
  final VoidCallback? onSaved;
  @override
  State<S3ConfigPage> createState() => _S3ConfigPageState();
}

class OpenListConfigPage extends StatefulWidget {
  const OpenListConfigPage({
    super.key,
    required this.onBack,
    required this.onCreateBackup,
    this.onSaved,
  });
  final VoidCallback onBack;
  final VoidCallback onCreateBackup;
  final VoidCallback? onSaved;
  @override
  State<OpenListConfigPage> createState() => _OpenListConfigPageState();
}

class _OpenListConfigPageState extends State<OpenListConfigPage>
    with _BackupProfileImportFlow<OpenListConfigPage> {
  final _url = TextEditingController();
  final _path = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _token = TextEditingController();
  final _rate = TextEditingController(text: '0');
  String _mode = 'token';
  bool _loading = true;
  bool _loadingFiles = false;
  String? _filesError;
  String _busy = '';
  bool _tokenConfigured = false;
  bool _passwordConfigured = false;
  bool _tokenVisible = false;
  bool _passwordVisible = false;
  bool _revealingToken = false;
  _TestResultState? _testResult;
  List<Map<String, dynamic>> _files = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _url.dispose();
    _path.dispose();
    _username.dispose();
    _password.dispose();
    _token.dispose();
    _rate.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final value = Map<String, dynamic>.from(
        await AppBridge.call('BackupOpenListGetSettings') as Map,
      );
      if (!mounted) return;
      _url.text = (value['baseURL'] ?? '').toString();
      _path.text = (value['remotePath'] ?? '').toString();
      _username.text = (value['username'] ?? '').toString();
      _mode = (value['authMode'] ?? 'token').toString();
      _tokenConfigured = value['tokenConfigured'] == true;
      _passwordConfigured =
          value['passwordConfigured'] == true ||
          (_mode == 'basic' && value['authConfigured'] == true);
      _rate.text = (value['uploadRateLimitMBps'] ?? 0).toString();
      if (_url.text.isNotEmpty && value['authConfigured'] == true) {
        unawaited(_refreshFiles());
      }
    } catch (error) {
      if (mounted) showPrismNotice(context, error.toString());
    }
    if (mounted) setState(() => _loading = false);
  }

  Map<String, String> get _payload => {
    'baseURL': _url.text.trim(),
    'remotePath': _path.text.trim(),
    'authMode': _mode,
    'username': _username.text.trim(),
    'password': _password.text,
    'token': _token.text.trim(),
    'uploadRateLimitMBps': _rate.text.trim(),
  };

  String? _validateForm() {
    final baseUrl = _url.text.trim();
    if (baseUrl.isEmpty) return '请填写 OpenList 服务地址';
    final uri = Uri.tryParse(baseUrl);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return 'OpenList 地址格式无效，需以 http:// 或 https:// 开头';
    }
    if (_mode == 'basic') {
      if (_username.text.trim().isEmpty) return 'Basic 认证需要填写用户名';
      if (_password.text.isEmpty && !_passwordConfigured) {
        return 'Basic 认证需要填写密码';
      }
    } else {
      if (_token.text.trim().isEmpty && !_tokenConfigured) {
        return 'Token 认证需要填写 Token';
      }
    }
    final rateText = _rate.text.trim();
    if (rateText.isNotEmpty) {
      final parsed = double.tryParse(rateText);
      if (parsed == null || parsed < 0) return '上传限速必须为非负数字';
    }
    return null;
  }

  Future<void> _toggleTokenVisibility() async {
    if (_tokenVisible) {
      setState(() => _tokenVisible = false);
      return;
    }
    if (_token.text.isEmpty) {
      setState(() => _revealingToken = true);
      try {
        _token.text = (await AppBridge.call('BackupOpenListRevealToken') ?? '')
            .toString();
      } catch (error) {
        if (mounted) showPrismNotice(context, error.toString());
        return;
      } finally {
        if (mounted) setState(() => _revealingToken = false);
      }
    }
    if (mounted) setState(() => _tokenVisible = true);
  }

  Future<void> _loadFiles() async {
    final value = await AppBridge.call('BackupOpenListList', [_payload]);
    _files = (value as List? ?? [])
        .whereType<Map>()
        .map((row) => Map<String, dynamic>.from(row))
        .toList();
    if (mounted) setState(() {});
  }

  Future<void> _refreshFiles() async {
    if (_loadingFiles) return;
    setState(() {
      _loadingFiles = true;
      _filesError = null;
      _files = [];
    });
    try {
      await _loadFiles();
    } catch (error) {
      _filesError = _backupErrorMessage(error);
    } finally {
      if (mounted) setState(() => _loadingFiles = false);
    }
  }

  Future<void> _action(String action) async {
    final validationError = _validateForm();
    if (validationError != null) {
      setState(
        () => _testResult = _TestResultState(ok: false, message: validationError),
      );
      showPrismNotice(context, validationError);
      return;
    }
    setState(() => _busy = action);
    try {
      if (action == 'test') {
        await AppBridge.call('BackupOpenListTest', [_payload]);
        if (mounted) {
          final msg = _backupConnectionResult(context, 'OpenList', true);
          setState(
            () => _testResult = _TestResultState(ok: true, message: msg),
          );
          showPrismNotice(context, msg);
        }
      } else {
        await AppBridge.call('BackupOpenListSaveSettings', [_payload]);
        if (!mounted) return;
        if (action == 'upload') {
          widget.onCreateBackup();
          return;
        }
        showPrismNotice(context, _backupSettingsSaved(context));
        (widget.onSaved ?? widget.onBack)();
      }
    } catch (error) {
      if (mounted) {
        if (action == 'test') {
          final msg = _backupConnectionResult(context, 'OpenList', false);
          setState(
            () => _testResult = _TestResultState(
              ok: false,
              message: '$msg\n${_backupErrorMessage(error)}',
            ),
          );
          showPrismNotice(context, msg);
        } else {
          showPrismNotice(context, _backupErrorMessage(error));
        }
      }
    } finally {
      if (mounted) setState(() => _busy = '');
    }
  }

  Future<void> _restore(String fileName) async {
    final yes = await showPrismConfirmDialog(
      context: context,
      title: '从 OpenList 恢复？',
      message: '将合并恢复「$fileName」中的数据；已有数据会保留。',
      confirmLabel: '恢复',
    );
    if (!yes) return;
    setState(() => _busy = 'restore');
    try {
      final result = await AppBridge.call('BackupOpenListRestore', [
        _payload,
        fileName,
      ]);
      final completed = result is Map
          ? await _completeProfileImport(Map<String, dynamic>.from(result))
          : <String, dynamic>{'message': result?.toString() ?? '恢复完成'};
      if (mounted && completed['cancelled'] != true) {
        showPrismNotice(context, _formatBackupResultSummary(completed));
      }
    } catch (error) {
      if (mounted) showPrismNotice(context, error.toString());
    } finally {
      if (mounted) setState(() => _busy = '');
    }
  }

  Future<void> _download(String fileName) async {
    setState(() => _busy = 'download');
    try {
      final result = await AppBridge.call('BackupOpenListDownload', [
        _payload,
        fileName,
      ]);
      if (mounted) {
        showPrismNotice(
          context,
          ((result as Map?)?['message']?.toString() ?? '下载完成'),
        );
      }
    } catch (error) {
      if (mounted) showPrismNotice(context, error.toString());
    } finally {
      if (mounted) setState(() => _busy = '');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: PrismProgressIndicator());
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 6, 24, 24),
      children: [
        Row(
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 18),
              child: prism.IconButton(
                onPressed: widget.onBack,
                tooltip: '返回',
                icon: const PrismGlyph(AntGlyphs.arrowBack, size: 18),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: PrismPageContextBar(
                glyph: AntGlyphs.cloud,
                title: 'OpenList 备份设置',
                actions: [
                  prism.OutlinedButton(
                    onPressed: _busy.isEmpty ? () => _action('test') : null,
                    child: Text(_busy == 'test' ? '测试中…' : '测试连接'),
                  ),
                  PrismHoverMotion(
                    enabled: _busy.isEmpty,
                    child: prism.FilledButton(
                      onPressed: _busy.isEmpty ? () => _action('save') : null,
                      child: Text(widget.onSaved == null ? '保存' : '保存并继续备份'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        if (_testResult != null) ...[
          const SizedBox(height: 16),
          PrismBanner(
            tone: _testResult!.ok ? PrismTone.success : PrismTone.danger,
            message: _testResult!.message,
          ),
        ],
        const SizedBox(height: 16),
        PrismSectionCard(
          title: '连接与认证',
          glyph: AntGlyphs.cloud,
          staggerIndex: 0,
          staggerDelay: const Duration(milliseconds: 45),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              PrismTextField(
                controller: _url,
                decoration: const PrismInputDecoration(
                  labelText: 'OpenList 地址',
                  hintText: 'https://alist.example.com',
                ),
              ),
              const SizedBox(height: 14),
              PrismTextField(
                controller: _path,
                decoration: const PrismInputDecoration(
                  labelText: '远程目录',
                  hintText: '留空使用 WebDAV 根目录',
                ),
              ),
              const SizedBox(height: 14),
              PrismDropdownField<String>(
                initialValue: _mode,
                decoration: const PrismInputDecoration(labelText: '认证方式'),
                items: const [
                  PrismDropdownItem(value: 'token', child: Text('Token')),
                  PrismDropdownItem(value: 'basic', child: Text('用户名和密码')),
                ],
                onChanged: (value) => setState(() => _mode = value ?? 'token'),
              ),
              const SizedBox(height: 14),
              if (_mode == 'basic') ...[
                PrismTextField(
                  controller: _username,
                  decoration: const PrismInputDecoration(labelText: '用户名'),
                ),
                const SizedBox(height: 14),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: PrismTextField(
                        controller: _password,
                        obscureText: !_passwordVisible,
                        decoration: PrismInputDecoration(
                          labelText: '密码（留空保留原密码）',
                          hintText: _passwordConfigured ? '已保存，留空将保留原密码' : null,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    prism.IconButton(
                      tooltip: _passwordVisible ? '隐藏密码' : '显示密码',
                      onPressed: () =>
                          setState(() => _passwordVisible = !_passwordVisible),
                      icon: PrismGlyph(
                        _passwordVisible ? AntGlyphs.eyeOff : AntGlyphs.eye,
                        size: 18,
                      ),
                    ),
                  ],
                ),
              ] else
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: PrismTextField(
                        controller: _token,
                        obscureText: !_tokenVisible,
                        decoration: PrismInputDecoration(
                          labelText: 'Token（留空保留原 Token）',
                          hintText: _tokenConfigured ? '已保存，点击眼睛查看' : null,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    prism.IconButton(
                      tooltip: _tokenVisible ? '隐藏 Token' : '显示 Token',
                      onPressed: _busy.isEmpty && !_revealingToken
                          ? _toggleTokenVisibility
                          : null,
                      icon: _revealingToken
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: PrismProgressIndicator(size: 18),
                            )
                          : PrismGlyph(
                              _tokenVisible ? AntGlyphs.eyeOff : AntGlyphs.eye,
                              size: 18,
                            ),
                    ),
                  ],
                ),
              const SizedBox(height: 14),
              PrismTextField(
                controller: _rate,
                keyboardType: TextInputType.number,
                decoration: const PrismInputDecoration(
                  labelText: '上传限速 MB/s（0 表示不限速）',
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        Builder(
          builder: (context) {
            final colors = prism.Theme.of(context).colorScheme;
            final infoTone = PrismToneColors.of(context, PrismTone.info);
            return PrismHoverCard(
              staggerIndex: 1,
              staggerDelay: const Duration(milliseconds: 45),
              radius: prism.AppCorner.xl,
              lift: true,
              padding: EdgeInsets.zero,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  prism.InfoHeader(
                    info: const prism.Info(
                      label: '远程备份文件',
                      glyph: AntGlyphs.cloud,
                    ),
                    actions: [
                      PrismBadge(
                        label: '${_files.length} 个',
                        tone: _files.isEmpty
                            ? PrismTone.neutral
                            : PrismTone.info,
                      ),
                      prism.IconButton(
                        tooltip: '刷新列表',
                        onPressed: _busy.isEmpty && !_loadingFiles
                            ? _refreshFiles
                            : null,
                        icon: const PrismGlyph(AntGlyphs.refresh, size: 18),
                      ),
                      PrismHoverMotion(
                        enabled: _busy.isEmpty,
                        child: prism.FilledButton.icon(
                          onPressed: _busy.isEmpty
                              ? () => _action('upload')
                              : null,
                          icon: const PrismGlyph(
                            AntGlyphs.cloudUpload,
                            size: 16,
                          ),
                          label: Text(_busy == 'upload' ? '保存中…' : '创建并上传备份'),
                        ),
                      ),
                    ],
                    padding: const EdgeInsets.fromLTRB(16, 12, 14, 10),
                  ),
                  const prism.Divider(height: 1),
                  Padding(
                    padding: const EdgeInsets.all(14),
                    child: _loadingFiles
                        ? const Padding(
                            padding: EdgeInsets.symmetric(vertical: 24),
                            child: Center(child: PrismProgressIndicator()),
                          )
                        : _filesError != null
                        ? PrismEmptyState(
                            title: '读取远程备份失败',
                            subtitle: _filesError,
                            glyph: AntGlyphs.cloudOff,
                          )
                        : _files.isEmpty
                        ? const PrismEmptyState(
                            title: '没有找到远程备份',
                            glyph: AntGlyphs.cloud,
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (var i = 0; i < _files.length; i++) ...[
                                if (i > 0) const SizedBox(height: 10),
                                prism.Surface(
                                  color: colors.surfaceContainerLow,
                                  shape: prism.AppShape.lg,
                                  child: PrismListTile(
                                    leading: prism.Surface(
                                      color: infoTone.bg,
                                      shape: prism.AppShape.md,
                                      child: Padding(
                                        padding: const EdgeInsets.all(8),
                                        child: PrismGlyph(
                                          AntGlyphs.cloud,
                                          size: 18,
                                          color: infoTone.fg,
                                        ),
                                      ),
                                    ),
                                    title: Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            (_files[i]['name'] ?? '').toString(),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        PrismBadge(
                                          label: formatByteSize(
                                            _files[i]['size'],
                                            fallback: '0 B',
                                          ),
                                          tone: PrismTone.neutral,
                                        ),
                                      ],
                                    ),
                                    subtitle: Text(
                                      formatDateTime(
                                        _files[i]['modifiedAt'],
                                        fallback: '时间未知',
                                        returnRawOnInvalid: true,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    trailing: Wrap(
                                      spacing: 8,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: [
                                        prism.IconButton(
                                          tooltip: '下载到本地',
                                          onPressed: _busy.isEmpty
                                              ? () => _download(
                                                  (_files[i]['name'] ?? '')
                                                      .toString(),
                                                )
                                              : null,
                                          icon: const PrismGlyph(
                                            AntGlyphs.download,
                                            size: 18,
                                          ),
                                        ),
                                        prism.TextButton(
                                          onPressed: _busy.isEmpty
                                              ? () => _restore(
                                                  (_files[i]['name'] ?? '')
                                                      .toString(),
                                                )
                                              : null,
                                          child: const Text('合并恢复'),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                  ),
                ],
              ),
            );
          },
        ),
      ],
    );
  }
}

class _S3ConfigPageState extends State<S3ConfigPage>
    with _BackupProfileImportFlow<S3ConfigPage> {
  final _endpoint = TextEditingController();
  final _region = TextEditingController(text: 'us-east-1');
  final _bucket = TextEditingController();
  final _prefix = TextEditingController();
  final _accessKey = TextEditingController();
  final _secret = TextEditingController();
  final _token = TextEditingController();
  final Map<String, bool> _credentialConfigured = {};
  final Map<String, bool> _visibleCredentials = {};
  bool _pathStyle = false;
  bool _loading = true;
  bool _loadingFiles = false;
  String? _filesError;
  String _busy = '';
  String _revealingCredential = '';
  _TestResultState? _testResult;
  List<Map<String, dynamic>> _files = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _endpoint.dispose();
    _region.dispose();
    _bucket.dispose();
    _prefix.dispose();
    _accessKey.dispose();
    _secret.dispose();
    _token.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final value = Map<String, dynamic>.from(
        await AppBridge.call('BackupS3GetSettings') as Map,
      );
      if (!mounted) return;
      _endpoint.text = (value['endpoint'] ?? '').toString();
      final rawRegion = (value['region'] ?? '').toString().trim();
      _region.text = rawRegion.isEmpty ? 'us-east-1' : rawRegion;
      _bucket.text = (value['bucket'] ?? '').toString();
      _prefix.text = (value['prefix'] ?? '').toString();
      _pathStyle = value['forcePathStyle'] == true;
      _credentialConfigured
        ..['accessKeyID'] = value['accessKeyIDConfigured'] == true
        ..['secretAccessKey'] = value['secretAccessKeyConfigured'] == true
        ..['sessionToken'] = value['sessionTokenConfigured'] == true;
      if (_bucket.text.isNotEmpty && value['credentialsConfigured'] == true) {
        unawaited(_refreshS3());
      }
    } catch (error) {
      if (mounted) showPrismNotice(context, error.toString());
    }
    if (mounted) setState(() => _loading = false);
  }

  Map<String, String> get _payload => {
    'endpoint': _endpoint.text.trim(),
    'region': _region.text.trim(),
    'bucket': _bucket.text.trim(),
    'prefix': _prefix.text.trim(),
    'forcePathStyle': '$_pathStyle',
    'accessKeyID': _accessKey.text.trim(),
    'secretAccessKey': _secret.text.trim(),
    'sessionToken': _token.text.trim(),
  };

  String? _validateForm() {
    final endpoint = _endpoint.text.trim();
    if (endpoint.isNotEmpty) {
      final uri = Uri.tryParse(endpoint);
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty) {
        return 'Endpoint 格式无效，需以 http:// 或 https:// 开头';
      }
      if (uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) {
        return 'Endpoint 不能包含用户信息、查询参数或片段';
      }
    }
    final region = _region.text.trim();
    if (region.isEmpty) return '请填写 Region';
    if (RegExp(r'\s').hasMatch(region)) return 'Region 不能包含空白';
    final bucket = _bucket.text.trim();
    if (bucket.isEmpty) return '请填写 Bucket 名称';
    if (RegExp(r'[\\/\s]').hasMatch(bucket)) return 'Bucket 不能包含斜杠或空白';
    if (_prefix.text.split('/').any((part) => part.trim() == '..')) {
      return '对象前缀不能包含 ..';
    }
    if (_accessKey.text.trim().isEmpty &&
        _credentialConfigured['accessKeyID'] != true) {
      return '请填写 Access Key ID';
    }
    if (_secret.text.trim().isEmpty &&
        _credentialConfigured['secretAccessKey'] != true) {
      return '请填写 Secret Access Key';
    }
    return null;
  }

  Future<void> _toggleCredentialVisibility(
    String field,
    TextEditingController controller,
  ) async {
    if (_visibleCredentials[field] == true) {
      setState(() => _visibleCredentials[field] = false);
      return;
    }
    setState(() => _revealingCredential = field);
    try {
      if (controller.text.isEmpty) {
        controller.text =
            (await AppBridge.call('BackupS3RevealCredential', [field]) ?? '')
                .toString();
      }
      if (mounted) setState(() => _visibleCredentials[field] = true);
    } catch (error) {
      if (mounted) showPrismNotice(context, error.toString());
    } finally {
      if (mounted) setState(() => _revealingCredential = '');
    }
  }

  Widget _credentialVisibilityButton(
    String field,
    TextEditingController controller,
  ) => prism.IconButton(
    tooltip: _visibleCredentials[field] == true ? '隐藏凭据' : '显示凭据',
    onPressed: _busy.isEmpty && _revealingCredential.isEmpty
        ? () => _toggleCredentialVisibility(field, controller)
        : null,
    icon: _revealingCredential == field
        ? const SizedBox(
            width: 18,
            height: 18,
            child: PrismProgressIndicator(size: 18),
          )
        : PrismGlyph(
            _visibleCredentials[field] == true
                ? AntGlyphs.eyeOff
                : AntGlyphs.eye,
            size: 18,
          ),
  );

  Future<void> _action(String method, {bool createBackup = false}) async {
    final validationError = _validateForm();
    if (validationError != null) {
      setState(
        () =>
            _testResult = _TestResultState(ok: false, message: validationError),
      );
      showPrismNotice(context, validationError);
      return;
    }
    setState(() => _busy = createBackup ? 'upload' : method);
    try {
      if (method == 'BackupS3Test') {
        await AppBridge.call(method, [_payload]);
        if (mounted) {
          final msg = _backupConnectionResult(context, 'S3', true);
          setState(
            () => _testResult = _TestResultState(ok: true, message: msg),
          );
          showPrismNotice(context, msg);
        }
      } else {
        await AppBridge.call('BackupS3SaveSettings', [_payload]);
        if (!mounted) return;
        if (createBackup) {
          widget.onCreateBackup();
          return;
        }
        showPrismNotice(context, _backupSettingsSaved(context));
        (widget.onSaved ?? widget.onBack)();
      }
    } catch (error) {
      if (mounted) {
        if (method == 'BackupS3Test') {
          final msg = _backupConnectionResult(context, 'S3', false);
          setState(
            () => _testResult = _TestResultState(
              ok: false,
              message: '$msg\n${_backupErrorMessage(error)}',
            ),
          );
          showPrismNotice(context, msg);
        } else {
          showPrismNotice(context, _backupErrorMessage(error));
        }
      }
    } finally {
      if (mounted) setState(() => _busy = '');
    }
  }

  Future<void> _loadFiles() async {
    final value = await AppBridge.call('BackupS3List', [_payload]);
    _files = (value as List? ?? [])
        .whereType<Map>()
        .map((row) => Map<String, dynamic>.from(row))
        .toList();
    if (mounted) setState(() {});
  }

  Future<void> _refreshS3() async {
    if (_loadingFiles) return;
    setState(() {
      _loadingFiles = true;
      _filesError = null;
      _files = [];
    });
    try {
      await _loadFiles();
    } catch (error) {
      _filesError = _backupErrorMessage(error);
    } finally {
      if (mounted) setState(() => _loadingFiles = false);
    }
  }

  Future<void> _restoreS3(String name) async {
    final yes = await showPrismConfirmDialog(
      context: context,
      title: '从 S3 恢复？',
      message: '将合并恢复「$name」中的数据；已有数据会保留。',
      confirmLabel: '恢复',
    );
    if (!yes) return;
    setState(() => _busy = 'restore');
    try {
      final result = await AppBridge.call('BackupS3Restore', [_payload, name]);
      final completed = result is Map
          ? await _completeProfileImport(Map<String, dynamic>.from(result))
          : <String, dynamic>{'message': result?.toString() ?? '恢复完成'};
      if (mounted && completed['cancelled'] != true) {
        showPrismNotice(context, _formatBackupResultSummary(completed));
      }
    } catch (error) {
      if (mounted) showPrismNotice(context, error.toString());
    } finally {
      if (mounted) setState(() => _busy = '');
    }
  }

  Future<void> _downloadS3(String name) async {
    setState(() => _busy = 'download');
    try {
      final result = await AppBridge.call('BackupS3Download', [_payload, name]);
      if (mounted) {
        showPrismNotice(
          context,
          ((result as Map?)?['message']?.toString() ?? '下载完成'),
        );
      }
    } catch (error) {
      if (mounted) showPrismNotice(context, error.toString());
    } finally {
      if (mounted) setState(() => _busy = '');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: PrismProgressIndicator());
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 6, 24, 24),
      children: [
        Row(
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 18),
              child: prism.IconButton(
                onPressed: widget.onBack,
                tooltip: '返回',
                icon: const PrismGlyph(AntGlyphs.arrowBack, size: 18),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: PrismPageContextBar(
                glyph: AntGlyphs.cloudUpload,
                title: 'S3 备份设置',
                actions: [
                  prism.OutlinedButton(
                    onPressed: _busy.isEmpty
                        ? () => _action('BackupS3Test')
                        : null,
                    child: Text(_busy == 'BackupS3Test' ? '测试中…' : '测试连接'),
                  ),
                  PrismHoverMotion(
                    enabled: _busy.isEmpty,
                    child: prism.FilledButton(
                      onPressed: _busy.isEmpty ? () => _action('save') : null,
                      child: Text(widget.onSaved == null ? '保存' : '保存并继续备份'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        if (_testResult != null) ...[
          const SizedBox(height: 16),
          PrismBanner(
            tone: _testResult!.ok ? PrismTone.success : PrismTone.danger,
            message: _testResult!.message,
          ),
        ],
        const SizedBox(height: 16),
        PrismSectionCard(
          title: '存储桶与凭据',
          glyph: AntGlyphs.cloudUpload,
          staggerIndex: 0,
          staggerDelay: const Duration(milliseconds: 45),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              PrismTextField(
                controller: _endpoint,
                decoration: const PrismInputDecoration(
                  labelText: 'Endpoint',
                  hintText: '留空使用 AWS S3 默认地址',
                ),
              ),
              const SizedBox(height: 14),
              PrismTextField(
                controller: _region,
                decoration: const PrismInputDecoration(labelText: 'Region'),
              ),
              const SizedBox(height: 14),
              PrismTextField(
                controller: _bucket,
                decoration: const PrismInputDecoration(labelText: 'Bucket'),
              ),
              const SizedBox(height: 14),
              PrismTextField(
                controller: _prefix,
                decoration: const PrismInputDecoration(labelText: '备份目录前缀'),
              ),
              const SizedBox(height: 14),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: PrismTextField(
                      controller: _accessKey,
                      obscureText: _visibleCredentials['accessKeyID'] != true,
                      decoration: PrismInputDecoration(
                        labelText: 'Access Key ID',
                        hintText: _credentialConfigured['accessKeyID'] == true
                            ? '已保存，点击眼睛查看'
                            : null,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _credentialVisibilityButton('accessKeyID', _accessKey),
                ],
              ),
              const SizedBox(height: 14),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: PrismTextField(
                      controller: _secret,
                      obscureText:
                          _visibleCredentials['secretAccessKey'] != true,
                      decoration: PrismInputDecoration(
                        labelText: 'Secret Access Key',
                        hintText:
                            _credentialConfigured['secretAccessKey'] == true
                            ? '已保存，点击眼睛查看'
                            : null,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _credentialVisibilityButton('secretAccessKey', _secret),
                ],
              ),
              const SizedBox(height: 14),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: PrismTextField(
                      controller: _token,
                      obscureText: _visibleCredentials['sessionToken'] != true,
                      decoration: PrismInputDecoration(
                        labelText: 'Session Token（可选）',
                        hintText: _credentialConfigured['sessionToken'] == true
                            ? '已保存，点击眼睛查看'
                            : null,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _credentialVisibilityButton('sessionToken', _token),
                ],
              ),
              const SizedBox(height: 14),
              prism.Surface(
                color: prism.Theme.of(context).colorScheme.surfaceContainerLow,
                shape: prism.AppShape.lg,
                child: PrismSwitchTile(
                  title: const Text('强制使用路径风格地址'),
                  value: _pathStyle,
                  onChanged: (value) => setState(() => _pathStyle = value),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        Builder(
          builder: (context) {
            final colors = prism.Theme.of(context).colorScheme;
            final infoTone = PrismToneColors.of(context, PrismTone.info);
            return PrismHoverCard(
              staggerIndex: 1,
              staggerDelay: const Duration(milliseconds: 45),
              radius: prism.AppCorner.xl,
              lift: true,
              padding: EdgeInsets.zero,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  prism.InfoHeader(
                    info: const prism.Info(
                      label: 'S3 备份文件',
                      glyph: AntGlyphs.cloud,
                    ),
                    actions: [
                      PrismBadge(
                        label: '${_files.length} 个',
                        tone: _files.isEmpty
                            ? PrismTone.neutral
                            : PrismTone.info,
                      ),
                      prism.IconButton(
                        tooltip: '刷新列表',
                        onPressed: _busy.isEmpty && !_loadingFiles
                            ? _refreshS3
                            : null,
                        icon: const PrismGlyph(AntGlyphs.refresh, size: 18),
                      ),
                      PrismHoverMotion(
                        enabled: _busy.isEmpty,
                        child: prism.FilledButton.icon(
                          onPressed: _busy.isEmpty
                              ? () => _action(
                                  'BackupS3SaveSettings',
                                  createBackup: true,
                                )
                              : null,
                          icon: const PrismGlyph(
                            AntGlyphs.cloudUpload,
                            size: 16,
                          ),
                          label: Text(_busy == 'upload' ? '保存中…' : '创建并上传备份'),
                        ),
                      ),
                    ],
                    padding: const EdgeInsets.fromLTRB(16, 12, 14, 10),
                  ),
                  const prism.Divider(height: 1),
                  Padding(
                    padding: const EdgeInsets.all(14),
                    child: _loadingFiles
                        ? const Padding(
                            padding: EdgeInsets.symmetric(vertical: 24),
                            child: Center(child: PrismProgressIndicator()),
                          )
                        : _filesError != null
                        ? PrismEmptyState(
                            title: '读取 S3 备份失败',
                            subtitle: _filesError,
                            glyph: AntGlyphs.cloudOff,
                          )
                        : _files.isEmpty
                        ? const PrismEmptyState(
                            title: '没有找到 S3 备份文件',
                            glyph: AntGlyphs.cloud,
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (var i = 0; i < _files.length; i++) ...[
                                if (i > 0) const SizedBox(height: 10),
                                prism.Surface(
                                  color: colors.surfaceContainerLow,
                                  shape: prism.AppShape.lg,
                                  child: PrismListTile(
                                    leading: prism.Surface(
                                      color: infoTone.bg,
                                      shape: prism.AppShape.md,
                                      child: Padding(
                                        padding: const EdgeInsets.all(8),
                                        child: PrismGlyph(
                                          AntGlyphs.cloud,
                                          size: 18,
                                          color: infoTone.fg,
                                        ),
                                      ),
                                    ),
                                    title: Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            (_files[i]['name'] ?? '').toString(),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        PrismBadge(
                                          label: formatByteSize(
                                            _files[i]['size'],
                                            fallback: '0 B',
                                          ),
                                          tone: PrismTone.neutral,
                                        ),
                                      ],
                                    ),
                                    subtitle: Text(
                                      formatDateTime(
                                        _files[i]['modifiedAt'],
                                        fallback: '时间未知',
                                        returnRawOnInvalid: true,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    trailing: Wrap(
                                      spacing: 8,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: [
                                        prism.IconButton(
                                          tooltip: '下载到本地',
                                          onPressed: _busy.isEmpty
                                              ? () => _downloadS3(
                                                  (_files[i]['name'] ?? '')
                                                      .toString(),
                                                )
                                              : null,
                                          icon: const PrismGlyph(
                                            AntGlyphs.download,
                                            size: 18,
                                          ),
                                        ),
                                        prism.TextButton(
                                          onPressed: _busy.isEmpty
                                              ? () => _restoreS3(
                                                  (_files[i]['name'] ?? '')
                                                      .toString(),
                                                )
                                              : null,
                                          child: const Text('合并恢复'),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                  ),
                ],
              ),
            );
          },
        ),
      ],
    );
  }
}
