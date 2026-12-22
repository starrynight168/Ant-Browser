import 'dart:convert';

import 'package:prism_ui/prism_ui.dart' as prism;

import 'app_bridge.dart';
import 'prism_widgets.dart';

class _BookmarkEntry {
  _BookmarkEntry({
    required this.id,
    required String name,
    required String url,
    required this.openOnStart,
    this.isProtected = false,
  }) : nameController = TextEditingController(text: name),
       urlController = TextEditingController(text: url);

  final int id;
  final TextEditingController nameController;
  final TextEditingController urlController;
  bool openOnStart;

  final bool isProtected;

  Map<String, dynamic> toJson() => {
    'name': nameController.text,
    'url': urlController.text,
    'openOnStart': openOnStart,
  };

  void dispose() {
    nameController.dispose();
    urlController.dispose();
  }
}

class BookmarksPage extends StatefulWidget {
  const BookmarksPage({super.key, this.onDirtyChanged});

  final ValueChanged<bool>? onDirtyChanged;

  @override
  State<BookmarksPage> createState() => _BookmarksPageState();
}

class _BookmarkSyncFeedback {
  const _BookmarkSyncFeedback({
    required this.tone,
    required this.title,
    required this.lines,
  });

  final PrismTone tone;
  final String title;
  final List<String> lines;
}

class _BookmarksPageState extends State<BookmarksPage> {
  static const _protectedUrl = 'ant://fingerprint-check';
  final List<_BookmarkEntry> _entries = [];
  final _searchController = TextEditingController();
  int _nextId = 1;
  bool _protectedExpanded = false;
  bool _loading = true;
  bool _loadFailed = false;
  bool _saving = false;
  bool _syncing = false;
  bool _dirty = false;
  _BookmarkSyncFeedback? _syncFeedback;

  void _setDirty(bool value) {
    if (_dirty == value) return;
    _dirty = value;
    widget.onDirtyChanged?.call(value);
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    if (_dirty) {
      widget.onDirtyChanged?.call(false);
    }
    _searchController.dispose();
    for (final entry in _entries) {
      entry.dispose();
    }
    super.dispose();
  }

  List<_BookmarkEntry> get _protectedEntries =>
      _entries.where((e) => e.isProtected).toList();

  List<_BookmarkEntry> get _regularEntries =>
      _entries.where((e) => !e.isProtected).toList();

  Future<void> _load({bool confirmDiscard = false}) async {
    if (confirmDiscard && _dirty) {
      final confirmed = await _confirm(
        '放弃未保存的修改？',
        '当前书签列表有未保存的更改，刷新后将丢失这些修改。',
      );
      if (!confirmed || !mounted) return;
    }
    setState(() => _loading = true);
    try {
      final result = await AppBridge.call('BookmarkList');
      if (!mounted) return;
      if (result is! List) throw const FormatException('书签列表格式无效');
      final rawList = result
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();
      final nextEntries = [
        for (final item in rawList)
          _BookmarkEntry(
            id: _nextId++,
            name: '${item['name'] ?? ''}',
            url: '${item['url'] ?? ''}',
            openOnStart: item['openOnStart'] == true,
            isProtected: '${item['url'] ?? ''}'.trim().toLowerCase() == _protectedUrl,
          ),
      ];
      final old = List<_BookmarkEntry>.of(_entries);
      setState(() {
        _loadFailed = false;
        _entries
          ..clear()
          ..addAll(nextEntries);
        _setDirty(false);
      });
      for (final item in old) {
        item.dispose();
      }
    } catch (error) {
      if (mounted) {
        setState(() => _loadFailed = true);
        _message('读取书签失败：$error');
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _add() {
    if (_searchController.text.isNotEmpty) {
      _searchController.clear();
    }
    setState(() {
      _entries.add(
        _BookmarkEntry(id: _nextId++, name: '', url: '', openOnStart: false),
      );
      _setDirty(true);
    });
  }

  void _removeEntry(_BookmarkEntry entry) {
    if (entry.isProtected) return;
    setState(() {
      _entries.remove(entry);
      _setDirty(true);
    });
    entry.dispose();
  }

  void _reorderRegular(int oldIndex, int newIndex) {
    final protected = _protectedEntries;
    final regular = _regularEntries;
    if (oldIndex < 0 || oldIndex >= regular.length) return;
    final target = newIndex.clamp(0, regular.length - 1).toInt();
    setState(() {
      final moved = regular.removeAt(oldIndex);
      regular.insert(target, moved);
      _entries
        ..clear()
        ..addAll(protected)
        ..addAll(regular);
      _setDirty(true);
    });
  }

  Future<void> _save() async {
    if (_loadFailed || _loading || _saving) return;
    final payload = _entries.map((entry) => entry.toJson()).toList();
    if (payload.any(
      (item) =>
          '${item['name'] ?? ''}'.trim().isEmpty ||
          '${item['url'] ?? ''}'.trim().isEmpty,
    )) {
      _message('请填写每个书签的名称和网址');
      return;
    }
    setState(() => _saving = true);
    try {
      await AppBridge.call('BookmarkSave', [payload]);
      if (mounted &&
          jsonEncode(payload) ==
              jsonEncode(_entries.map((entry) => entry.toJson()).toList())) {
        setState(() => _setDirty(false));
      }
      try {
        final result = await AppBridge.call('BookmarkSyncToProfiles');
        final feedback = _buildSyncFeedback(
          result,
          title: '书签已保存并同步',
          alwaysShowSynced: false,
        );
        if (mounted) setState(() => _syncFeedback = feedback);
        _message(_syncMessage(result, prefix: '书签已保存'));
      } catch (error) {
        if (mounted) {
          setState(
            () => _syncFeedback = _BookmarkSyncFeedback(
              tone: PrismTone.warning,
              title: '书签已保存，但同步失败',
              lines: ['$error'],
            ),
          );
        }
        _message('书签已保存，但同步失败：$error');
      }
    } catch (error) {
      _message('保存失败：$error');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _reset() async {
    if (!await _confirm('恢复默认书签', '自定义书签将被默认书签替换。')) return;
    try {
      await AppBridge.call('BookmarkReset');
      await _load();
      if (mounted) setState(() => _syncFeedback = null);
      _message('已恢复默认书签');
    } catch (error) {
      _message('恢复失败：$error');
    }
  }

  Future<void> _sync() async {
    if (_dirty) {
      final proceed = await _confirm(
        '存在未保存修改',
        '同步只会把上次已保存的书签写入现有实例。是否继续同步？',
      );
      if (!proceed || !mounted) return;
    } else {
      if (!await _confirm('同步到现有实例', '把当前书签同步到已停止的浏览器实例。')) return;
    }
    setState(() => _syncing = true);
    try {
      final result = await AppBridge.call('BookmarkSyncToProfiles');
      final feedback = _buildSyncFeedback(
        result,
        title: '书签同步完成',
        alwaysShowSynced: true,
      );
      if (mounted) setState(() => _syncFeedback = feedback);
      _message(_syncMessage(result, prefix: '书签同步完成'));
    } catch (error) {
      _message('同步失败：$error');
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  _BookmarkSyncFeedback _buildSyncFeedback(
    dynamic result, {
    required String title,
    required bool alwaysShowSynced,
  }) {
    if (result is! Map) {
      return _BookmarkSyncFeedback(
        tone: PrismTone.success,
        title: title,
        lines: const [],
      );
    }
    final synced = (result['synced'] as num?)?.toInt() ?? 0;
    final skipped = (result['skipped'] as num?)?.toInt() ?? 0;
    final failed = (result['failed'] as num?)?.toInt() ?? 0;
    String joinNames(dynamic raw) => (raw is List ? raw : const [])
        .map((e) => '$e'.trim())
        .where((e) => e.isNotEmpty)
        .join('、');
    final lines = <String>[];
    if (synced > 0 || alwaysShowSynced) {
      lines.add('已同步 $synced 个实例');
    }
    if (skipped > 0) {
      final names = joinNames(result['skippedList']);
      lines.add(
        '运行中跳过 $skipped 个${names.isNotEmpty ? '：$names' : ''}（停止后再同步）',
      );
    }
    if (failed > 0) {
      final names = joinNames(result['failedList']);
      lines.add('同步失败 $failed 个${names.isNotEmpty ? '：$names' : ''}');
    }
    return _BookmarkSyncFeedback(
      tone: failed > 0 || skipped > 0 ? PrismTone.warning : PrismTone.success,
      title: title,
      lines: lines,
    );
  }

  Future<bool> _confirm(String title, String message) =>
      showPrismConfirmDialog(
        context: context,
        title: title,
        message: message,
        confirmLabel: '继续',
      );

  String _syncMessage(dynamic result, {required String prefix}) {
    if (result is! Map) return prefix;
    final synced = result['synced'] ?? 0;
    final skipped = result['skipped'] ?? 0;
    final failed = result['failed'] ?? 0;
    return '$prefix：已同步 $synced 个实例，跳过 $skipped 个，失败 $failed 个';
  }

  void _message(String value) {
    if (!mounted) return;
    showPrismNotice(context, value);
  }

  Widget _buildBookmarkRow(
    _BookmarkEntry entry, {
    required bool protected,
    int? dragIndex,
    EdgeInsetsGeometry margin = const EdgeInsets.only(bottom: 14),
  }) {
    final colors = prism.Theme.of(context).colorScheme;
    return Padding(
      key: ValueKey('bookmark-entry-${entry.id}'),
      padding: margin,
      child: PrismHoverGlow(
        radius: prism.AppCorner.lg,
        color: colors.surfaceContainerLow,
        child: prism.Surface(
          shape: prism.AppShape.lg,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (protected)
                  const Padding(
                    padding: EdgeInsets.only(right: 10),
                    child: PrismBadge(
                      label: '内置',
                      tone: PrismTone.info,
                      glyph: AntGlyphs.shield,
                    ),
                  )
                else if (dragIndex != null) ...[
                  prism.ReorderDragStartListener(
                    index: dragIndex,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 5),
                      child: PrismGlyph(
                        AntGlyphs.dragHandle,
                        size: 18,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                Expanded(
                  flex: 2,
                  child: PrismTextField(
                    controller: entry.nameController,
                    readOnly: protected,
                    onChanged: protected
                        ? null
                        : (_) {
                            if (!_dirty) setState(() => _setDirty(true));
                          },
                    decoration: const PrismInputDecoration(
                      labelText: '名称',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  flex: 4,
                  child: PrismTextField(
                    controller: entry.urlController,
                    readOnly: protected,
                    onChanged: protected
                        ? null
                        : (_) {
                            if (!_dirty) setState(() => _setDirty(true));
                          },
                    decoration: const PrismInputDecoration(
                      labelText: '网址',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                prism.PressRegion(
                  onTap: () => setState(() {
                    entry.openOnStart = !entry.openOnStart;
                    _setDirty(true);
                  }),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      prism.Checkbox(
                        value: entry.openOnStart,
                        onChanged: (value) => setState(() {
                          entry.openOnStart = value == true;
                          _setDirty(true);
                        }),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '启动时打开',
                        style: prism.AppTextStyle.caption1.of(context),
                      ),
                    ],
                  ),
                ),
                if (!protected) ...[
                  const SizedBox(width: 8),
                  prism.IconButton(
                    tooltip: '删除',
                    onPressed: () => _removeEntry(entry),
                    icon: PrismGlyph(
                      AntGlyphs.delete,
                      size: 18,
                      color: colors.error,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  bool _matchesQuery(_BookmarkEntry entry, String query) {
    if (query.isEmpty) return true;
    return entry.nameController.text.toLowerCase().contains(query) ||
        entry.urlController.text.toLowerCase().contains(query);
  }

  Widget _buildOverviewStrip(
    List<_BookmarkEntry> protectedEntries,
    List<_BookmarkEntry> filteredProtected,
    List<_BookmarkEntry> regularEntries,
    bool isFiltering,
  ) {
    final openOnStartCount = regularEntries.where((e) => e.openOnStart).length;
    final tiles = [
      PrismMetricTile(
        label: '书签总数',
        value: '${_entries.length}',
        glyph: AntGlyphs.bookmark,
        tone: PrismTone.primary,
        staggerIndex: 0,
        staggerDelay: const Duration(milliseconds: 45),
      ),
      PrismMetricTile(
        label: '自定义书签',
        value: '${regularEntries.length}',
        subtitle: openOnStartCount > 0 ? '启动打开 $openOnStartCount 项' : null,
        glyph: AntGlyphs.link,
        tone: PrismTone.info,
        staggerIndex: 1,
        staggerDelay: const Duration(milliseconds: 45),
      ),
      PrismMetricTile(
        label: '内置检测',
        value: '${protectedEntries.length}',
        subtitle: protectedEntries.any((e) => e.openOnStart) ? '启动时打开' : null,
        glyph: AntGlyphs.shield,
        tone: PrismTone.success,
        onPressed: filteredProtected.isEmpty
            ? null
            : () => setState(() => _protectedExpanded = !_protectedExpanded),
        staggerIndex: 2,
        staggerDelay: const Duration(milliseconds: 45),
      ),
      PrismMetricTile(
        label: '拖拽排序',
        value: isFiltering ? '已暂停' : '已就绪',
        glyph: AntGlyphs.sort,
        tone: isFiltering ? PrismTone.warning : PrismTone.neutral,
        onPressed: isFiltering
            ? () => setState(() => _searchController.clear())
            : null,
        staggerIndex: 3,
        staggerDelay: const Duration(milliseconds: 45),
      ),
    ];

    return PrismMetricGrid(tiles: tiles);
  }

  Widget _buildToolbar() {
    final actionWidgets = <Widget>[
      PrismHoverMotion(
        enabled: !_loading,
        child: prism.FilledButton.icon(
          onPressed: _loading ? null : _add,
          icon: const PrismGlyph(AntGlyphs.add, size: 15),
          label: const Text('添加书签'),
        ),
      ),
      PrismHoverMotion(
        enabled: !_saving && !_loading && !_loadFailed,
        child: PrismTonalButton.icon(
          onPressed: _saving || _loading || _loadFailed ? null : _save,
          icon: const PrismGlyph(AntGlyphs.save, size: 15),
          child: Text(_saving ? '保存中' : '保存'),
        ),
      ),
      PrismPopupMenuButton<String>(
        tooltip: '更多操作',
        enabled: !_loading,
        onSelected: (action) {
          switch (action) {
            case 'sync':
              _sync();
            case 'reset':
              _reset();
          }
        },
        itemBuilder: (_) => [
          PrismMenuItem(
            value: 'sync',
            enabled: !_syncing,
            child: Text(_syncing ? '同步中…' : '手动同步'),
          ),
          const PrismMenuItem(value: 'reset', child: Text('恢复默认')),
        ],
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
          final wide = constraints.maxWidth >= 760;
          if (wide) {
            return Row(
              children: [
                Expanded(
                  child: PrismSearchBar(
                    controller: _searchController,
                    hintText: '搜索书签名称或网址…',
                    height: 36,
                    onChanged: (_) => setState(() {}),
                  ),
                ),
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
              PrismSearchBar(
                controller: _searchController,
                hintText: '搜索书签名称或网址…',
                height: 36,
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 14),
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

  Widget _buildProtectedBar(
    BuildContext context,
    List<_BookmarkEntry> filteredProtected,
  ) {
    final colors = prism.Theme.of(context).colorScheme;
    final openOnStart = filteredProtected.any((e) => e.openOnStart);
    return PrismHoverCard(
      staggerIndex: 5,
      staggerDelay: const Duration(milliseconds: 45),
      radius: prism.AppCorner.xl,
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              children: [
                Expanded(
                  child: Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          PrismGlyph(
                            AntGlyphs.shield,
                            size: 16,
                            color: colors.onSurfaceVariant,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '内置检测',
                            style: prism.AppTextStyle.subheadline.of(
                              context,
                              emphasized: true,
                            ),
                          ),
                        ],
                      ),
                      PrismBadge(
                        label: '${filteredProtected.length} 项',
                        tone: PrismTone.info,
                      ),
                      PrismBadge(
                        label: openOnStart ? '启动时打开：开启' : '启动时打开：关闭',
                        tone: openOnStart
                            ? PrismTone.success
                            : PrismTone.neutral,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                prism.TextButton.icon(
                  onPressed: () => setState(
                    () => _protectedExpanded = !_protectedExpanded,
                  ),
                  icon: PrismGlyph(
                    _protectedExpanded
                        ? AntGlyphs.chevronUp
                        : AntGlyphs.chevronDown,
                    size: 14,
                  ),
                  label: Text(_protectedExpanded ? '收起' : '展开'),
                ),
              ],
            ),
          ),
          PrismCollapsible(
            expanded: _protectedExpanded,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                const prism.Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                  child: Column(
                    children: [
                      for (var i = 0; i < filteredProtected.length; i++)
                        _buildBookmarkRow(
                          filteredProtected[i],
                          protected: true,
                          margin: i == filteredProtected.length - 1
                              ? EdgeInsets.zero
                              : const EdgeInsets.only(bottom: 14),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final protectedEntries = _protectedEntries;
    final regularEntries = _regularEntries;
    final query = _searchController.text.trim().toLowerCase();
    final isFiltering = query.isNotEmpty;
    final filteredProtected = protectedEntries
        .where((e) => _matchesQuery(e, query))
        .toList();
    final filteredRegular = regularEntries
        .where((e) => _matchesQuery(e, query))
        .toList();

    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 4, 24, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildOverviewStrip(
            protectedEntries,
            filteredProtected,
            regularEntries,
            isFiltering,
          ),
          const SizedBox(height: 16),
          _buildToolbar(),
          if (_loadFailed) ...[
            const SizedBox(height: 12),
            PrismBanner(
              tone: PrismTone.danger,
              title: '书签加载失败',
              message: '请重新加载书签后再保存，避免覆盖已有数据。',
              trailing: prism.TextButton(
                onPressed: _loading ? null : () => _load(confirmDiscard: true),
                child: const Text('重新加载'),
              ),
            ),
          ],
          if (_dirty) ...[
            const SizedBox(height: 12),
            PrismBanner(
              tone: PrismTone.warning,
              title: '有未保存的书签修改',
              message: '离开页面或刷新前请点击“保存”，保存后会自动同步到未运行的实例。',
            ),
          ],
          if (_syncFeedback != null) ...[
            const SizedBox(height: 12),
            PrismBanner(
              tone: _syncFeedback!.tone,
              title: _syncFeedback!.title,
              message: _syncFeedback!.lines.isEmpty
                  ? '已完成同步。'
                  : _syncFeedback!.lines.join('\n'),
              trailing: prism.TextButton(
                onPressed: () => setState(() => _syncFeedback = null),
                child: const Text('关闭'),
              ),
            ),
          ],
          const SizedBox(height: 16),
          Expanded(
            child: _loading
                ? const Center(child: PrismProgressIndicator())
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (filteredProtected.isNotEmpty) ...[
                        _buildProtectedBar(context, filteredProtected),
                        const SizedBox(height: 16),
                      ],
                      Expanded(
                        child: PrismHoverCard(
                          staggerIndex: 6,
                          staggerDelay: const Duration(milliseconds: 45),
                          radius: prism.AppCorner.xl,
                          padding: EdgeInsets.zero,
                          hoverGlow: true,
                          lift: true,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              prism.InfoHeader(
                                info: const prism.Info(
                                  label: '书签列表',
                                  glyph: AntGlyphs.bookmark,
                                ),
                                actions: [
                                  if (isFiltering) ...[
                                    const PrismBadge(
                                      label: '筛选中 · 拖拽已暂停',
                                      tone: PrismTone.warning,
                                    ),
                                    prism.TextButton(
                                      onPressed: () => setState(
                                        () => _searchController.clear(),
                                      ),
                                      child: const Text('清空筛选'),
                                    ),
                                  ],
                                  PrismBadge(
                                    label: '${filteredRegular.length} 项',
                                    tone: filteredRegular.isEmpty
                                        ? PrismTone.neutral
                                        : PrismTone.primary,
                                  ),
                                  prism.IconButton(
                                    tooltip: '刷新书签列表',
                                    onPressed: _loading
                                        ? null
                                        : () => _load(confirmDiscard: true),
                                    icon: const PrismGlyph(
                                      AntGlyphs.refresh,
                                      size: 16,
                                    ),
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
                                child: prism.PageTransitionSwitcher(
                                  duration:
                                      PrismMotionSpec.current.pageDuration,
                                  transitionBuilder:
                                      PrismSlideThroughTransition.builder,
                                  child: KeyedSubtree(
                                    key: ValueKey(
                                      '$isFiltering-${filteredRegular.isEmpty}',
                                    ),
                                    child: filteredRegular.isEmpty
                                        ? (regularEntries.isEmpty
                                              ? PrismEmptyState(
                                                  glyph: AntGlyphs.bookmark,
                                                  title: '暂无自定义书签',
                                                  action: PrismHoverMotion(
                                                    child:
                                                        prism
                                                            .OutlinedButton.icon(
                                                          onPressed: _add,
                                                          icon:
                                                              const PrismGlyph(
                                                                AntGlyphs.add,
                                                                size: 16,
                                                              ),
                                                          label: const Text(
                                                            '添加书签',
                                                          ),
                                                        ),
                                                  ),
                                                )
                                              : PrismEmptyState(
                                                  glyph: AntGlyphs.search,
                                                  title: '没有匹配的书签',
                                                  action: prism.OutlinedButton(
                                                    onPressed: () => setState(
                                                      () => _searchController
                                                          .clear(),
                                                    ),
                                                    child: const Text('清空搜索'),
                                                  ),
                                                ))
                                        : Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 10,
                                              vertical: 6,
                                            ),
                                            child: isFiltering
                                                ? ListView.builder(
                                                    padding: const EdgeInsets.fromLTRB(6, 10, 6, 20),
                                                    itemCount:
                                                        filteredRegular.length,
                                                    itemBuilder:
                                                        (
                                                          context,
                                                          index,
                                                        ) => _buildBookmarkRow(
                                                          filteredRegular[index],
                                                          protected: false,
                                                        ),
                                                  )
                                                : prism.PrismReorderableListView(
                                                    padding: const EdgeInsets.fromLTRB(6, 10, 6, 20),
                                                    proxyDecorator: (
                                                      child,
                                                      index,
                                                      animation,
                                                    ) => child,
                                                    itemCount:
                                                        regularEntries.length,
                                                    onReorderItem:
                                                        _reorderRegular,
                                                    itemBuilder:
                                                        (
                                                          context,
                                                          index,
                                                        ) => _buildBookmarkRow(
                                                          regularEntries[index],
                                                          protected: false,
                                                          dragIndex: index,
                                                        ),
                                                  ),
                                          ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
          ),
        ],
      ),
    );
  }
}
