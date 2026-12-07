import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import 'app_bridge.dart';
import 'prism_widgets.dart';

class BrowserProfileToolsPage extends StatefulWidget {
  const BrowserProfileToolsPage({
    super.key,
    required this.profileId,
    required this.onBack,
    required this.onEdit,
  });

  final String profileId;
  final VoidCallback onBack;
  final ValueChanged<String> onEdit;

  @override
  State<BrowserProfileToolsPage> createState() =>
      _BrowserProfileToolsPageState();
}

class _BrowserProfileToolsPageState extends State<BrowserProfileToolsPage> {
  Map<String, dynamic>? _profile;
  Map<String, String> _groupNames = {};
  Map<String, String> _coreNames = {};
  List<Map<String, dynamic>> _snapshots = [];
  List<Map<String, dynamic>> _tabs = [];
  List<Map<String, dynamic>> _cookies = [];
  final _url = TextEditingController();
  final _cookieFilter = TextEditingController();
  bool _loading = true;
  bool _cookiesLoadedForRun = false;
  String _busy = '';
  String _cookieExport = '';
  int _selectedDetailTab = 0;
  final List<void Function()> _eventUnsubscribers = [];

  bool get _running => _profile?['running'] == true;
  bool get _debugReady => _running && _profile?['debugReady'] == true;

  @override
  void initState() {
    super.initState();
    _reload();
    _listenInstanceEvents();
  }

  /// 监听实例状态事件，自动刷新详情数据（旧版 BrowserDetailPage 行为）。
  void _listenInstanceEvents() {
    for (final event in const [
      'browser:instance:started',
      'browser:instance:stopped',
      'browser:instance:updated',
      'browser:instance:crashed',
    ]) {
      _eventUnsubscribers.add(
        AppBridge.onEvent(event, (payload) {
          final id = payload is Map ? '${payload['profileId'] ?? ''}' : '';
          if (id.isNotEmpty && id != widget.profileId) return;
          if (!mounted) return;
          _reload(silent: true);
        }),
      );
    }
  }

  @override
  void dispose() {
    for (final remove in _eventUnsubscribers) {
      remove();
    }
    _url.dispose();
    _cookieFilter.dispose();
    super.dispose();
  }

  Future<void> _reload({bool silent = false}) async {
    if (mounted && !silent) setState(() => _loading = true);
    try {
      final results = await Future.wait([
        AppBridge.call('BrowserProfileList'),
        AppBridge.call('ListGroups').catchError((_) => const []),
        AppBridge.call('BrowserCoreList').catchError((_) => const []),
      ]);
      final rows = (results[0] as List? ?? [])
          .whereType<Map>()
          .map((row) => Map<String, dynamic>.from(row))
          .toList();
      final matched = rows.where(
        (row) => row['profileId']?.toString() == widget.profileId,
      );
      _profile = matched.isEmpty ? null : matched.first;
      _groupNames = {
        for (final row in (results[1] as List? ?? []).whereType<Map>())
          if ('${row['groupId'] ?? ''}'.trim().isNotEmpty)
            '${row['groupId']}'.trim(): '${row['groupName'] ?? '分组'}'.trim(),
      };
      _coreNames = {
        for (final row in (results[2] as List? ?? []).whereType<Map>())
          if ('${row['coreId'] ?? ''}'.trim().isNotEmpty)
            '${row['coreId']}'.trim():
                '${row['coreName'] ?? row['coreId'] ?? ''}'.trim(),
      };
      await _loadSnapshots();
      if (_debugReady) {
        await _loadTabs();
        if (!_cookiesLoadedForRun) {
          _cookiesLoadedForRun = true;
          await _loadCookies(silent: true);
        }
      } else {
        _tabs = [];
        if (!_running) {
          _cookies = [];
          _cookieExport = '';
          _cookiesLoadedForRun = false;
        }
      }
    } catch (error) {
      if (!silent) _message(error.toString());
    }
    if (mounted) {
      setState(() {
        if (!silent) _loading = false;
      });
    }
  }

  Future<void> _loadSnapshots() async {
    final value = await AppBridge.call('BrowserSnapshotList', [
      widget.profileId,
    ]);
    _snapshots = (value as List? ?? [])
        .whereType<Map>()
        .map((row) => Map<String, dynamic>.from(row))
        .toList();
  }

  Future<void> _loadTabs() async {
    if (!_debugReady) return;
    try {
      final value = await AppBridge.call('BrowserInstanceGetTabs', [
        widget.profileId,
      ]);
      _tabs = (value as List? ?? [])
          .whereType<Map>()
          .map((row) => Map<String, dynamic>.from(row))
          .toList();
      if (mounted) setState(() {});
    } catch (error) {
      _message(error.toString());
    }
  }

  Future<void> _loadCookies({bool silent = false}) async {
    if (!_debugReady) return;
    if (!silent && mounted) setState(() => _busy = 'cookies');
    try {
      final value = await AppBridge.call('BrowserGetCookies', [
        widget.profileId,
      ]);
      _cookies = (value as List? ?? [])
          .whereType<Map>()
          .map((row) => Map<String, dynamic>.from(row))
          .toList();
      _cookieExport = '';
    } catch (error) {
      if (!silent) _message(error.toString());
    } finally {
      if (mounted) {
        setState(() {
          if (!silent) _busy = '';
        });
      }
    }
  }

  Future<void> _warmProfileProxy() async {
    final profile = _profile;
    if (profile == null) return;
    final proxyId = '${profile['proxyId'] ?? ''}'.trim();
    final proxyConfig = '${profile['proxyConfig'] ?? ''}'.trim();
    if (proxyId.isEmpty && proxyConfig.isEmpty) return;
    try {
      await AppBridge.call('BrowserProxyWarmupBridgeWithConfig', [
        proxyId,
        proxyConfig,
      ]);
    } catch (_) {}
  }

  Future<void> _perform(String key, Future<dynamic> Function() action) async {
    setState(() => _busy = key);
    try {
      await action();
      await _reload();
    } catch (error) {
      _message(error.toString());
    } finally {
      if (mounted) setState(() => _busy = '');
    }
  }

  String _cookieExpiry(dynamic value) {
    final expires = double.tryParse(value?.toString() ?? '') ?? 0;
    if (expires <= 0) return '会话 Cookie';
    final local = DateTime.fromMillisecondsSinceEpoch((expires * 1000).round())
        .toLocal();
    return '到期 ${formatDateTime(local, includeSeconds: false)}';
  }

  String _defaultSnapshotName() {
    final formatted = formatDateTime(
      DateTime.now(),
      includeSeconds: false,
    ).replaceFirst(' ', '_');
    return '快照_$formatted';
  }

  String _resolveGroupName(Map<String, dynamic> profile) {
    final id = '${profile['groupId'] ?? ''}'.trim();
    if (id.isEmpty) return '未分组';
    return _groupNames[id] ?? id;
  }

  String _resolveCoreName(Map<String, dynamic> profile) {
    final id = '${profile['coreId'] ?? ''}'.trim();
    if (id.isEmpty) return '默认内核';
    return _coreNames[id] ?? id;
  }

  ({String label, PrismTone tone, bool dot}) _runtimeStatusInfo(
    Map<String, dynamic> profile,
  ) {
    if (_busy == 'instance') {
      return (label: '处理中…', tone: PrismTone.info, dot: true);
    }
    if (_running && _debugReady) {
      return (label: '运行中', tone: PrismTone.success, dot: true);
    }
    if (_running && !_debugReady) {
      return (label: '运行中（待就绪）', tone: PrismTone.warning, dot: true);
    }
    final lastError = '${profile['lastError'] ?? ''}'.trim();
    if (lastError.isNotEmpty) {
      return (label: '异常', tone: PrismTone.danger, dot: true);
    }
    return (label: '已停止', tone: PrismTone.neutral, dot: false);
  }

  void _message(String text) {
    if (mounted) {
      showPrismNotice(context, text);
    }
  }

  Future<void> _toggle() => _perform('instance', () async {
    if (!_running) {
      await _warmProfileProxy();
    }
    await AppBridge.call(
      _running ? 'BrowserInstanceStop' : 'BrowserInstanceStart',
      [widget.profileId],
    );
  });

  Future<void> _restart() => _perform('instance', () async {
    await _warmProfileProxy();
    await AppBridge.call('BrowserInstanceRestart', [widget.profileId]);
  });

  Future<void> _openUserDataDir() async {
    final path = (_profile?['userDataDir'] ?? '').toString().trim();
    if (path.isEmpty) {
      _message('该实例没有用户数据目录');
      return;
    }
    await _perform('folder', () => AppBridge.call('OpenUserDataDir', [path]));
  }

  Future<void> _openUrl() async {
    final value = _url.text.trim();
    if (value.isEmpty) return;
    await _perform('url', () async {
      final opened = await AppBridge.call('BrowserInstanceOpenUrl', [
        widget.profileId,
        value,
      ]);
      _message(opened == true ? '已在运行中实例打开地址' : '打开指令未执行');
    });
  }

  Future<void> _copyLaunchCode(Map<String, dynamic> profile) async {
    final code = '${profile['launchCode'] ?? ''}'.trim();
    if (code.isEmpty) {
      _message('此实例没有启动码');
      return;
    }
    try {
      await Clipboard.setData(ClipboardData(text: code));
      if (mounted) _message('启动码已复制');
    } catch (error) {
      if (mounted) _message('复制启动码失败：$error');
    }
  }

  Future<void> _regenerateLaunchCode() async {
    final accepted = await showPrismConfirmDialog(
      context: context,
      title: '重新生成启动码？',
      message: '旧启动码将立即失效，使用旧码的接口或脚本需要更新。',
      confirmLabel: '重新生成',
    );
    if (!accepted) return;
    setState(() => _busy = 'launch-code');
    try {
      await AppBridge.call('BrowserProfileRegenerateCode', [widget.profileId]);
      await _reload(silent: true);
      if (mounted) _message('启动码已重新生成');
    } catch (error) {
      if (mounted) _message('重新生成启动码失败：$error');
    } finally {
      if (mounted) setState(() => _busy = '');
    }
  }

  Future<void> _createSnapshot() async {
    final name = TextEditingController(text: _defaultSnapshotName());
    final value = await showPrismDialog<String>(
      context: context,
      useRootNavigator: false,
      builder: (context) => PrismDialog(
        title: const Text('创建快照'),
        content: SizedBox(
          width: 420,
          child: PrismTextField(
            controller: name,
            autofocus: true,
            decoration: const PrismInputDecoration(
              labelText: '快照名称',
              hintText: '快照_YYYY-MM-DD_HH:mm',
            ),
          ),
        ),
        actions: [
          prism.TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          prism.FilledButton(
            onPressed: () => Navigator.pop(context, name.text.trim()),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    name.dispose();
    if (value == null || value.isEmpty) return;
    await _perform(
      'snapshot',
      () => AppBridge.call('BrowserSnapshotCreate', [widget.profileId, value]),
    );
  }

  Future<void> _restoreSnapshot(Map<String, dynamic> snapshot) async {
    final yes = await showPrismConfirmDialog(
      context: context,
      title: '恢复快照？',
      message: '将用“${snapshot['name'] ?? ''}”替换此实例的浏览器数据。请先关闭实例。',
      confirmLabel: '恢复',
    );
    if (!yes) return;
    await _perform(
      'snapshot',
      () => AppBridge.call('BrowserSnapshotRestore', [
        widget.profileId,
        snapshot['snapshotId'],
      ]),
    );
  }

  Future<void> _deleteSnapshot(Map<String, dynamic> snapshot) async {
    final yes = await showPrismConfirmDialog(
      context: context,
      title: '删除快照？',
      message: '将删除“${snapshot['name'] ?? ''}”的本地备份文件。',
      confirmLabel: '删除',
      destructive: true,
    );
    if (!yes) return;
    await _perform(
      'snapshot',
      () => AppBridge.call('BrowserSnapshotDelete', [
        widget.profileId,
        snapshot['snapshotId'],
      ]),
    );
  }

  Future<void> _exportCookies() async {
    if (!_debugReady) return;
    setState(() => _busy = 'cookies');
    try {
      _cookieExport = (await AppBridge.call('BrowserExportCookies', [
        widget.profileId,
      ])).toString();
      if (mounted) setState(() {});
    } catch (error) {
      _message(error.toString());
    } finally {
      if (mounted) setState(() => _busy = '');
    }
  }

  Future<void> _saveCookieExportToFile() async {
    if (_cookieExport.isEmpty) return;
    final safeName = '${_profile?['profileName'] ?? widget.profileId}'
        .replaceAll(RegExp(r'[\\/:*?"<>|\s]+'), '_');
    final baseDir = Directory.systemTemp.path;
    final defaultPath =
        '$baseDir${Platform.pathSeparator}cookies_$safeName.txt';
    final pathController = TextEditingController(text: defaultPath);
    final chosenPath = await showPrismDialog<String>(
      context: context,
      useRootNavigator: false,
      builder: (context) => PrismDialog(
        title: const Text('保存 Netscape Cookie 到文件'),
        content: SizedBox(
          width: 520,
          child: PrismTextField(
            controller: pathController,
            autofocus: true,
            decoration: const PrismInputDecoration(
              labelText: '保存路径',
              hintText: '输入目标 .txt 文件完整路径',
            ),
          ),
        ),
        actions: [
          prism.TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          prism.FilledButton.icon(
            onPressed: () => Navigator.pop(context, pathController.text.trim()),
            icon: const PrismGlyph(AntGlyphs.save, size: 15),
            label: const Text('保存'),
          ),
        ],
      ),
    );
    pathController.dispose();
    if (chosenPath == null || chosenPath.isEmpty) return;
    try {
      final file = File(chosenPath);
      await file.parent.create(recursive: true);
      await file.writeAsString(_cookieExport);
      if (mounted) {
        _message('Cookie 已保存到：$chosenPath');
      }
    } catch (error) {
      if (mounted) _message('保存文件失败：$error');
    }
  }

  Future<void> _importCookies() async {
    if (!_debugReady) return;
    final input = TextEditingController();
    final text = await showPrismDialog<String>(
      context: context,
      useRootNavigator: false,
      builder: (context) => PrismDialog(
        title: const Text('导入 Cookie'),
        content: SizedBox(
          width: 520,
          child: PrismTextField(
            controller: input,
            minLines: 8,
            maxLines: 16,
            decoration: const PrismInputDecoration(
              labelText: 'Cookie JSON 数组',
              hintText: '[{"name":"session","value":"...","domain":"example.com","path":"/"}]',
            ),
          ),
        ),
        actions: [
          prism.TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          prism.FilledButton(
            onPressed: () => Navigator.pop(context, input.text),
            child: const Text('导入'),
          ),
        ],
      ),
    );
    input.dispose();
    if (text == null || text.trim().isEmpty) return;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! List || decoded.any((item) => item is! Map)) {
        throw const FormatException('请输入 Cookie JSON 数组');
      }
      await _perform(
        'cookies',
        () => AppBridge.call('BrowserSetCookies', [
          widget.profileId,
          decoded
              .map((item) => Map<String, dynamic>.from(item as Map))
              .toList(),
        ]),
      );
      await _loadCookies(silent: true);
    } catch (error) {
      _message(error.toString());
    }
  }

  Future<void> _clearCookies() async {
    if (!_debugReady) return;
    final yes = await showPrismConfirmDialog(
      context: context,
      title: '清除全部 Cookie？',
      message: '此操作会退出相关网站账号。',
      confirmLabel: '清除',
      destructive: true,
    );
    if (!yes) return;
    await _perform(
      'cookies',
      () => AppBridge.call('BrowserClearCookies', [widget.profileId]),
    );
    if (mounted) {
      setState(() {
        _cookies = [];
        _cookieExport = '';
      });
    }
  }

  Widget _infoRow(BuildContext context, String label, String value) {
    final colors = prism.Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 108,
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: prism.AppTextStyle.footnote
                  .of(context, emphasized: true)
                  .copyWith(color: colors.onSurfaceVariant),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              value.isEmpty ? '-' : value,
              style: prism.AppTextStyle.footnote.of(context),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: PrismProgressIndicator());
    final profile = _profile;
    if (profile == null) {
      return PrismEmptyState(
        glyph: AntGlyphs.browserOff,
        title: '实例不存在',
        subtitle: '该实例可能已被删除或移动',
        action: PrismHoverMotion(
          child: prism.FilledButton(
            onPressed: widget.onBack,
            child: const Text('返回列表'),
          ),
        ),
      );
    }

    final colors = prism.Theme.of(context).colorScheme;
    final statusInfo = _runtimeStatusInfo(profile);
    final profileName = '${profile['profileName'] ?? ''}'.trim();
    final launchCode = '${profile['launchCode'] ?? ''}'.trim();
    final lastError = '${profile['lastError'] ?? ''}'.trim();
    final runtimeWarning = '${profile['runtimeWarning'] ?? ''}'.trim();
    final pid = (profile['pid'] as num?)?.toInt() ?? 0;
    final debugPort = (profile['debugPort'] as num?)?.toInt() ?? 0;
    final tags = (profile['tags'] as List? ?? const [])
        .map((e) => '$e'.trim())
        .where((e) => e.isNotEmpty)
        .toList();

    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 6, 24, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Padding(
                padding: const EdgeInsets.only(bottom: 18),
                child: prism.IconButton(
                  tooltip: '返回',
                  onPressed: widget.onBack,
                  icon: const PrismGlyph(AntGlyphs.arrowBack, size: 18),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: PrismPageContextBar(
                  glyph: AntGlyphs.browser,
                  title: profileName.isEmpty ? '实例详情' : profileName,
                  actions: [
                    PrismBadge(
                      label: statusInfo.label,
                      tone: statusInfo.tone,
                      dot: statusInfo.dot,
                    ),
                    PrismTonalButton.icon(
                      onPressed: _busy.isEmpty ? _toggle : null,
                      icon: PrismGlyph(
                        _running ? AntGlyphs.stop : AntGlyphs.play,
                        size: 16,
                      ),
                      child: Text(
                        _busy == 'instance'
                            ? '处理中…'
                            : _running
                            ? '关闭实例'
                            : '启动实例',
                      ),
                    ),
                    prism.OutlinedButton.icon(
                      onPressed: _busy.isEmpty
                          ? () => widget.onEdit(widget.profileId)
                          : null,
                      icon: const PrismGlyph(AntGlyphs.edit, size: 15),
                      label: const Text('编辑配置'),
                    ),
                    prism.PopupAnchor(
                      targetBuilder: (open) => prism.OutlinedButton(
                        onPressed: _busy.isEmpty ? open : null,
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text('更多'),
                            SizedBox(width: 4),
                            PrismGlyph(AntGlyphs.chevronDown, size: 14),
                          ],
                        ),
                      ),
                      popupBuilder: (_) => prism.PopupMenu(
                        items: [
                          prism.PopupMenuItem(
                            label: '重启实例',
                            glyph: AntGlyphs.restart,
                            onPressed: _busy.isEmpty ? _restart : null,
                          ),
                          prism.PopupMenuItem(
                            label: '打开数据目录',
                            glyph: AntGlyphs.folder,
                            onPressed: _busy.isEmpty ? _openUserDataDir : null,
                          ),
                        ],
                      ),
                    ),
                    prism.IconButton(
                      tooltip: '刷新状态',
                      onPressed: _busy.isEmpty ? () => _reload() : null,
                      icon: const PrismGlyph(AntGlyphs.refresh, size: 17),
                    ),
                  ],
                ),
              ),
            ],
          ),
          prism.SegmentedControl<int>(
            segments: const [(0, '概览与标签页'), (1, '数据快照'), (2, 'Cookie')],
            value: _selectedDetailTab,
            onChanged: (value) {
              setState(() => _selectedDetailTab = value);
              if (value == 2 && _debugReady && !_cookiesLoadedForRun) {
                _cookiesLoadedForRun = true;
                _loadCookies();
              }
            },
          ),
          Expanded(
            child: prism.PageTransitionSwitcher(
              duration: PrismMotionSpec.current.pageDuration,
              transitionBuilder: PrismSlideThroughTransition.builder,
              child: KeyedSubtree(
                key: ValueKey(_selectedDetailTab),
                child: switch (_selectedDetailTab) {
                  0 => ListView(
                    padding: const EdgeInsets.fromLTRB(4, 16, 4, 24),
                    children: [
                      if (lastError.isNotEmpty) ...[
                        PrismBanner(
                          tone: PrismTone.danger,
                          title: '最近错误',
                          message: lastError,
                        ),
                        const SizedBox(height: 14),
                      ],
                      if (runtimeWarning.isNotEmpty) ...[
                        PrismBanner(
                          tone: PrismTone.warning,
                          title: '运行提示',
                          message: runtimeWarning,
                        ),
                        const SizedBox(height: 14),
                      ],
                      PrismMetricGrid(
                        tiles: [
                          PrismMetricTile(
                            label: '运行状态',
                            value: statusInfo.label,
                            glyph: AntGlyphs.browser,
                            tone: statusInfo.tone,
                            staggerIndex: 0,
                            staggerDelay: const Duration(milliseconds: 45),
                          ),
                          PrismMetricTile(
                            label: '进程 PID',
                            value: pid > 0 ? '$pid' : '-',
                            glyph: AntGlyphs.cpu,
                            tone: pid > 0 ? PrismTone.info : PrismTone.neutral,
                            staggerIndex: 1,
                            staggerDelay: const Duration(milliseconds: 45),
                          ),
                          PrismMetricTile(
                            label: '调试端口',
                            value: debugPort > 0 ? '$debugPort' : '-',
                            subtitle: _running
                                ? (_debugReady ? 'CDP 已就绪' : '等待 CDP 就绪')
                                : null,
                            glyph: AntGlyphs.api,
                            tone: _debugReady
                                ? PrismTone.success
                                : _running
                                ? PrismTone.warning
                                : PrismTone.neutral,
                            staggerIndex: 2,
                            staggerDelay: const Duration(milliseconds: 45),
                          ),
                          PrismMetricTile(
                            label: '最近启动',
                            value: formatDateTime(
                              profile['lastStartAt'],
                              includeSeconds: false,
                              returnRawOnInvalid: true,
                            ),
                            glyph: AntGlyphs.schedule,
                            tone: PrismTone.neutral,
                            staggerIndex: 3,
                            staggerDelay: const Duration(milliseconds: 45),
                          ),
                        ],
                      ),
                      const SizedBox(height: 18),
                      PrismSectionCard(
                        title: '实例配置与启动码',
                        glyph: AntGlyphs.settings,
                        staggerIndex: 4,
                        staggerDelay: const Duration(milliseconds: 45),
                        // 整卡单个 SelectionArea + 普通 Text，
                        // 避免逐行 SelectableText 在滚动容器内堆叠。
                        child: RepaintBoundary(
                          child: prism.SelectionArea(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                _infoRow(
                                  context,
                                  '浏览器内核',
                                  _resolveCoreName(profile),
                                ),
                                _infoRow(
                                  context,
                                  '所属分组',
                                  _resolveGroupName(profile),
                                ),
                                _infoRow(
                                  context,
                                  '代理配置',
                                  '${profile['proxyConfig'] ?? ''}'
                                          .trim()
                                          .isEmpty
                                      ? '直连'
                                      : '${profile['proxyConfig']}',
                                ),
                                _infoRow(
                                  context,
                                  '用户数据目录',
                                  '${profile['userDataDir'] ?? ''}',
                                ),
                                if (tags.isNotEmpty) ...[
                                  const SizedBox(height: 10),
                                  Wrap(
                                    spacing: 12,
                                    runSpacing: 10,
                                    children: [
                                      for (final tag in tags)
                                        PrismBadge(
                                          label: tag,
                                          tone: PrismTone.info,
                                          glyph: AntGlyphs.tag,
                                        ),
                                    ],
                                  ),
                                ],
                                const SizedBox(height: 14),
                                const prism.Divider(height: 1),
                                const SizedBox(height: 14),
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        '启动码：${launchCode.isEmpty ? '未分配' : launchCode}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: prism.AppTextStyle.subheadline
                                            .of(context, emphasized: true),
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Wrap(
                                      spacing: 8,
                                      runSpacing: 6,
                                      children: [
                                        prism.OutlinedButton.icon(
                                          onPressed: () =>
                                              _copyLaunchCode(profile),
                                          icon: const PrismGlyph(
                                            AntGlyphs.copy,
                                            size: 14,
                                          ),
                                          label: const Text('复制'),
                                        ),
                                        prism.OutlinedButton.icon(
                                          onPressed: _busy.isEmpty
                                              ? _regenerateLaunchCode
                                              : null,
                                          icon: const PrismGlyph(
                                            AntGlyphs.refresh,
                                            size: 14,
                                          ),
                                          label: const Text('重新生成'),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 18),
                      PrismSectionCard(
                        title: '打开网址与标签页',
                        glyph: AntGlyphs.globe,
                        staggerIndex: 5,
                        staggerDelay: const Duration(milliseconds: 45),
                        actions: [
                          prism.IconButton(
                            tooltip: '刷新标签页',
                            onPressed: _debugReady ? _loadTabs : null,
                            icon: const PrismGlyph(AntGlyphs.refresh, size: 16),
                          ),
                        ],
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: PrismTextField(
                                    controller: _url,
                                    enabled: _debugReady,
                                    onSubmitted: (_) {
                                      if (_debugReady && _busy.isEmpty) {
                                        _openUrl();
                                      }
                                    },
                                    decoration: const PrismInputDecoration(
                                      hintText: 'https://example.com',
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                PrismHoverMotion(
                                  enabled: _debugReady && _busy.isEmpty,
                                  child: prism.FilledButton.icon(
                                    onPressed: _debugReady && _busy.isEmpty
                                        ? _openUrl
                                        : null,
                                    icon: const PrismGlyph(
                                      AntGlyphs.openInNew,
                                      size: 15,
                                    ),
                                    label: const Text('打开'),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 16),
                            if (!_running)
                              const PrismEmptyState(
                                glyph: AntGlyphs.browser,
                                title: '实例未启动',
                              )
                            else if (!_debugReady)
                              const PrismBanner(
                                tone: PrismTone.warning,
                                message: '等待 CDP 调试端口就绪…',
                              )
                            else if (_tabs.isEmpty)
                              const PrismEmptyState(
                                glyph: AntGlyphs.globe,
                                title: '暂无可显示的标签页',
                              )
                            else
                              for (final tab in _tabs)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 14),
                                  child: PrismHoverGlow(
                                    radius: prism.AppCorner.lg,
                                    child: prism.Surface(
                                      color: colors.surfaceContainerLow,
                                      shape: prism.AppShape.lg,
                                      child: Builder(
                                        builder: (context) {
                                          final tabTone = PrismToneColors.of(
                                            context,
                                            PrismTone.info,
                                          );
                                          return PrismListTile(
                                            leading: prism.Surface(
                                              color: tabTone.bg,
                                              shape: prism.AppShape.md,
                                              child: SizedBox(
                                                width: 32,
                                                height: 32,
                                                child: Center(
                                                  child: PrismGlyph(
                                                    AntGlyphs.globe,
                                                    size: 16,
                                                    color: tabTone.fg,
                                                  ),
                                                ),
                                              ),
                                            ),
                                            title: Text(
                                              '${tab['title'] ?? ''}'
                                                      .trim()
                                                      .isEmpty
                                                  ? '新标签页'
                                                  : '${tab['title']}'.trim(),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: prism
                                                  .AppTextStyle
                                                  .subheadline
                                                  .of(
                                                    context,
                                                    emphasized: true,
                                                  ),
                                            ),
                                            subtitle: Text(
                                              (tab['url'] ?? '').toString(),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: prism.AppTextStyle.caption1
                                                  .of(context)
                                                  .copyWith(
                                                    color:
                                                        colors.onSurfaceVariant,
                                                  ),
                                            ),
                                          );
                                        },
                                      ),
                                    ),
                                  ),
                                ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  1 => Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 16, bottom: 14),
                        child: Row(
                          children: [
                            if (_running)
                              const Expanded(
                                child: PrismBanner(
                                  tone: PrismTone.warning,
                                  message: '实例正在运行，请先关闭后再创建或恢复快照。',
                                ),
                              )
                            else
                              const Spacer(),
                            if (_running) const SizedBox(width: 12),
                            PrismHoverMotion(
                              enabled: !_running && _busy.isEmpty,
                              child: prism.FilledButton.icon(
                                onPressed: !_running && _busy.isEmpty
                                    ? _createSnapshot
                                    : null,
                                icon: const PrismGlyph(AntGlyphs.add, size: 16),
                                label: const Text('创建快照'),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: PrismHoverCard(
                          lift: true,
                          radius: prism.AppCorner.xl,
                          padding: EdgeInsets.zero,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              prism.InfoHeader(
                                info: const prism.Info(
                                  label: '数据快照',
                                  glyph: AntGlyphs.archive,
                                ),
                                actions: [
                                  PrismBadge(
                                    label: '${_snapshots.length} 项',
                                    tone: _snapshots.isEmpty
                                        ? PrismTone.neutral
                                        : PrismTone.primary,
                                  ),
                                ],
                                padding: const EdgeInsets.fromLTRB(
                                  16,
                                  12,
                                  14,
                                  10,
                                ),
                              ),
                              const prism.Divider(height: 1),
                              Expanded(
                                child: _snapshots.isEmpty
                                    ? const PrismEmptyState(
                                        glyph: AntGlyphs.archive,
                                        title: '暂无数据快照',
                                      )
                                    : ListView.separated(
                                        padding: kPrismListPadding,
                                        itemCount: _snapshots.length,
                                        separatorBuilder: (_, __) =>
                                            const SizedBox(height: 12),
                                        itemBuilder: (context, index) {
                                          final snapshot = _snapshots[index];
                                          final archiveTone =
                                              PrismToneColors.of(
                                                context,
                                                PrismTone.info,
                                              );
                                          return PrismHoverGlow(
                                            radius: prism.AppCorner.lg,
                                            child: prism.Surface(
                                              color: colors.surfaceContainerLow,
                                              shape: prism.AppShape.lg,
                                              child: PrismListTile(
                                                leading: prism.Surface(
                                                  color: archiveTone.bg,
                                                  shape: prism.AppShape.md,
                                                  child: SizedBox(
                                                    width: 36,
                                                    height: 36,
                                                    child: Center(
                                                      child: PrismGlyph(
                                                        AntGlyphs.archive,
                                                        size: 18,
                                                        color: archiveTone.fg,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                                title: Text(
                                                  '${snapshot['name'] ?? ''}'
                                                          .trim()
                                                          .isEmpty
                                                      ? '未命名快照'
                                                      : '${snapshot['name']}'
                                                            .trim(),
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: prism
                                                      .AppTextStyle
                                                      .subheadline
                                                      .of(
                                                        context,
                                                        emphasized: true,
                                                      ),
                                                ),
                                                subtitle: Text(
                                                  '${formatDateTime(snapshot['createdAt'], includeSeconds: false, returnRawOnInvalid: true)} · '
                                                  '${formatByteSize(((snapshot['sizeMB'] is num) ? (snapshot['sizeMB'] as num).toDouble() : double.tryParse('${snapshot['sizeMB'] ?? ''}') ?? 0.0) * 1024 * 1024)}',
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: prism
                                                      .AppTextStyle
                                                      .caption1
                                                      .of(context)
                                                      .copyWith(
                                                        color: colors
                                                            .onSurfaceVariant,
                                                      ),
                                                ),
                                                trailing:
                                                    prism.TonalButtonGroup(
                                                      size: prism
                                                          .TonalButtonSize
                                                          .section,
                                                      children: [
                                                        prism.IconButton(
                                                          tooltip: '恢复快照',
                                                          onPressed:
                                                              !_running &&
                                                                  _busy.isEmpty
                                                              ? () =>
                                                                    _restoreSnapshot(
                                                                      snapshot,
                                                                    )
                                                              : null,
                                                          icon:
                                                              const PrismGlyph(
                                                                AntGlyphs
                                                                    .restore,
                                                                size: 17,
                                                              ),
                                                        ),
                                                        prism.IconButton(
                                                          tooltip: '删除快照',
                                                          onPressed:
                                                              _busy.isEmpty
                                                              ? () =>
                                                                    _deleteSnapshot(
                                                                      snapshot,
                                                                    )
                                                              : null,
                                                          icon: PrismGlyph(
                                                            AntGlyphs.delete,
                                                            size: 17,
                                                            color: colors.error,
                                                          ),
                                                        ),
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
                      ),
                    ],
                  ),
                  _ => Builder(
                    builder: (context) {
                      final query = _cookieFilter.text.trim().toLowerCase();
                      final filteredCookies = _cookies.where((cookie) {
                        return query.isEmpty ||
                            (cookie['domain'] ?? '')
                                .toString()
                                .toLowerCase()
                                .contains(query);
                      }).toList();
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const SizedBox(height: 16),
                          PrismHoverCard(
                            lift: true,
                            radius: prism.AppCorner.xl,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 12,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                PrismSearchBar(
                                  controller: _cookieFilter,
                                  hintText: '按域名过滤 Cookie...',
                                  onChanged: (_) => setState(() {}),
                                ),
                                const SizedBox(height: 12),
                                Wrap(
                                  spacing: 12,
                                  runSpacing: 10,
                                  children: [
                                    prism.OutlinedButton.icon(
                                      onPressed: _debugReady && _busy.isEmpty
                                          ? _loadCookies
                                          : null,
                                      icon: const PrismGlyph(
                                        AntGlyphs.refresh,
                                        size: 15,
                                      ),
                                      label: const Text('读取'),
                                    ),
                                    prism.OutlinedButton.icon(
                                      onPressed: _debugReady && _busy.isEmpty
                                          ? _exportCookies
                                          : null,
                                      icon: const PrismGlyph(
                                        AntGlyphs.download,
                                        size: 15,
                                      ),
                                      label: const Text('导出 Netscape'),
                                    ),
                                    prism.OutlinedButton.icon(
                                      onPressed: _debugReady && _busy.isEmpty
                                          ? _importCookies
                                          : null,
                                      icon: const PrismGlyph(
                                        AntGlyphs.upload,
                                        size: 15,
                                      ),
                                      label: const Text('导入 JSON'),
                                    ),
                                    prism.TextButton.icon(
                                      onPressed: _debugReady && _busy.isEmpty
                                          ? _clearCookies
                                          : null,
                                      icon: PrismGlyph(
                                        AntGlyphs.delete,
                                        size: 15,
                                        color: _debugReady
                                            ? colors.error
                                            : null,
                                      ),
                                      label: const Text('清空'),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 14),
                          if (_cookieExport.isNotEmpty) ...[
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    '导出的 Netscape Cookie',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: prism.AppTextStyle.footnote.of(
                                      context,
                                      emphasized: true,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                prism.OutlinedButton.icon(
                                  onPressed: _saveCookieExportToFile,
                                  icon: const PrismGlyph(
                                    AntGlyphs.save,
                                    size: 14,
                                  ),
                                  label: const Text('保存到文件'),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            PrismCodeSurface(
                              code: _cookieExport,
                              language: 'netscape',
                              maxHeight: 150,
                              showCopy: true,
                            ),
                            const SizedBox(height: 14),
                          ],
                          Expanded(
                            child: PrismHoverCard(
                              lift: true,
                              radius: prism.AppCorner.xl,
                              padding: EdgeInsets.zero,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  prism.InfoHeader(
                                    info: const prism.Info(
                                      label: 'Cookie 列表',
                                      glyph: AntGlyphs.shield,
                                    ),
                                    actions: [
                                      PrismBadge(
                                        label: '${filteredCookies.length} 项',
                                        tone: filteredCookies.isEmpty
                                            ? PrismTone.neutral
                                            : PrismTone.primary,
                                      ),
                                    ],
                                    padding: const EdgeInsets.fromLTRB(
                                      16,
                                      12,
                                      14,
                                      10,
                                    ),
                                  ),
                                  const prism.Divider(height: 1),
                                  Expanded(
                                    child: !_running
                                        ? const PrismEmptyState(
                                            glyph: AntGlyphs.shield,
                                            title: '实例未启动',
                                          )
                                        : !_debugReady
                                        ? const PrismEmptyState(
                                            glyph: AntGlyphs.pending,
                                            title: '等待调试端口就绪',
                                          )
                                        : _cookies.isEmpty
                                        ? PrismEmptyState(
                                            glyph: AntGlyphs.shield,
                                            title: '暂无 Cookie',
                                            action: prism.OutlinedButton.icon(
                                              onPressed: _busy.isEmpty
                                                  ? _loadCookies
                                                  : null,
                                              icon: const PrismGlyph(
                                                AntGlyphs.refresh,
                                                size: 15,
                                              ),
                                              label: const Text('重新读取'),
                                            ),
                                          )
                                        : filteredCookies.isEmpty
                                        ? const PrismEmptyState(
                                            glyph: AntGlyphs.search,
                                            title: '没有匹配的 Cookie',
                                          )
                                        // 列表外层单个 SelectionArea 覆盖全部条目，
                                        // Cookie value 改用普通 Text 避免手势区域碎片化。
                                        : RepaintBoundary(
                                            child: prism.SelectionArea(
                                              child: ListView.separated(
                                                padding: kPrismListPadding,
                                                itemCount:
                                                    filteredCookies.length,
                                                separatorBuilder: (_, __) =>
                                                    const SizedBox(height: 12),
                                                itemBuilder: (context, index) {
                                                  final cookie =
                                                      filteredCookies[index];
                                                  return prism.Surface(
                                                    color: colors
                                                        .surfaceContainerLow,
                                                    shape: prism.AppShape.lg,
                                                    child: Padding(
                                                      padding:
                                                          const EdgeInsets.all(
                                                            16,
                                                          ),
                                                      child: Column(
                                                        crossAxisAlignment:
                                                            CrossAxisAlignment
                                                                .start,
                                                        children: [
                                                          Row(
                                                            children: [
                                                              Expanded(
                                                                child: Text(
                                                                  (cookie['name'] ??
                                                                          '')
                                                                      .toString(),
                                                                  maxLines: 1,
                                                                  overflow:
                                                                      TextOverflow
                                                                          .ellipsis,
                                                                  style: prism
                                                                      .AppTextStyle
                                                                      .subheadline
                                                                      .of(
                                                                        context,
                                                                        emphasized:
                                                                            true,
                                                                      ),
                                                                ),
                                                              ),
                                                              if (cookie['httpOnly'] ==
                                                                  true)
                                                                const Padding(
                                                                  padding:
                                                                      EdgeInsets.only(
                                                                        left: 6,
                                                                      ),
                                                                  child: PrismBadge(
                                                                    label:
                                                                        'HttpOnly',
                                                                    tone: PrismTone
                                                                        .info,
                                                                  ),
                                                                ),
                                                              if (cookie['secure'] ==
                                                                  true)
                                                                const Padding(
                                                                  padding:
                                                                      EdgeInsets.only(
                                                                        left: 6,
                                                                      ),
                                                                  child: PrismBadge(
                                                                    label:
                                                                        'Secure',
                                                                    tone: PrismTone
                                                                        .success,
                                                                  ),
                                                                ),
                                                            ],
                                                          ),
                                                          const SizedBox(
                                                            height: 6,
                                                          ),
                                                          Text(
                                                            '${cookie['domain'] ?? ''} · '
                                                            '${cookie['path'] ?? '/'} · '
                                                            '${_cookieExpiry(cookie['expires'])}',
                                                            maxLines: 2,
                                                            overflow:
                                                                TextOverflow
                                                                    .ellipsis,
                                                            style: prism
                                                                .AppTextStyle
                                                                .caption1
                                                                .of(context)
                                                                .copyWith(
                                                                  color: colors
                                                                      .onSurfaceVariant,
                                                                ),
                                                          ),
                                                          const SizedBox(
                                                            height: 8,
                                                          ),
                                                          Text(
                                                            (cookie['value'] ??
                                                                    '')
                                                                .toString(),
                                                            maxLines: 2,
                                                            overflow:
                                                                TextOverflow
                                                                    .ellipsis,
                                                            style: prism
                                                                .AppTextStyle
                                                                .caption1
                                                                .of(context)
                                                                .copyWith(
                                                                  fontFamily:
                                                                      prismMonoFontFamily,
                                                                ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                  );
                                                },
                                              ),
                                            ),
                                          ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}
