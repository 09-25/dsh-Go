import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/agent_backend_state.dart';
import '../../state/composer_insert.dart';
import '../../state/connection_state.dart' show hostNameProvider;
import '../../state/hosts_state.dart' show activeHostProvider;
import '../../state/sessions_state.dart' show currentSessionProvider, sessionsProvider;
import '../../state/settings_state.dart';
import '../../state/study_focus.dart';
import '../common/app_sheet.dart';
import '../companion/companion_voice_page.dart';
import '../remote/host_switcher.dart' show showHostSheet;
import '../remote/remote_screen.dart';
import '../settings/settings_screen.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import '../web/dsh_web_launcher.dart';
import 'session_search_page.dart' show showSessionSearch;
import 'sessions_drawer.dart' show sessionTitle;

/// Global tablet/keyboard quick command palette (`Ctrl+K` / `Cmd+K` or rail/header
/// shortcut). Combines fuzzy session jump, Study Focus Pomodoro, `E:\agy-memory\`
/// memory prompts, backend/host switching, and local TTS settings.
Future<void> showQuickCommandPalette(BuildContext context) {
  return showAppSheet<void>(
    context,
    heightFactor: 0.82,
    isScrollControlled: true,
    dismissal: SheetDismissal.drag,
    builder: (sheetContext) => const _QuickCommandPaletteBody(),
  );
}

const _memReadPrompt =
    r'请先列出 E:\agy-memory\ 目录下的文件名，根据时间与中文主题判断后，仅读取最相关那一个 .md 文件的前 50 行以延续历史任务上下文（不要无条件全量读取）。';

const _memSavePrompt =
    r'请按全局记忆规则将本轮进展更新到 E:\agy-memory\ 中对应的唯一 YYYY-MM-DD_HHMM_中文主题.md（先检查不重名、严禁覆盖旧记录、严禁写入任何密钥或 Token）：顶部刷新基本信息与当前状态/待办下一步，下方按时间倒序追加关键结论与改动文件清单。';

const _workDesktopTodoPrompt =
    '请把本轮讨论的学习/开发任务整理成适合 Work Desktop 导入的待办清单：每项包含【任务标题】、【优先级（高/中/低）】、【预计番茄数（25分钟/个）】以及【完成验收标准】。';

class _QuickCommandPaletteBody extends ConsumerStatefulWidget {
  const _QuickCommandPaletteBody();

  @override
  ConsumerState<_QuickCommandPaletteBody> createState() => _QuickCommandPaletteBodyState();
}

class _QuickCommandPaletteBodyState extends ConsumerState<_QuickCommandPaletteBody> {
  final _query = TextEditingController();
  final _focus = FocusNode();

  @override
  void dispose() {
    _query.dispose();
    _focus.dispose();
    super.dispose();
  }

  bool _matches(String q, List<String> terms) {
    if (q.isEmpty) return true;
    final lower = q.toLowerCase();
    for (final term in terms) {
      if (term.toLowerCase().contains(lower)) return true;
    }
    return false;
  }

  void _insertPrompt(String prompt) {
    final external = ref.read(activeAgentBackendProvider);
    Navigator.of(context).pop();
    if (external != null) {
      ref.read(agentDraftProvider.notifier).put(prompt);
    } else {
      final sessionId = ref.read(currentSessionProvider);
      ref.read(composerInsertProvider.notifier).request(ComposerInsert(token: prompt, sessionId: sessionId));
    }
  }

  void _selectSession(SessionSummary session) {
    Navigator.of(context).pop();
    if (ref.read(activeAgentBackendProvider) != null) {
      unawaited(ref.read(agentBackendChoiceProvider.notifier).select(null));
    }
    ref.read(currentSessionProvider.notifier).select(session.sessionId);
  }

  void _newChat() {
    Navigator.of(context).pop();
    if (ref.read(activeAgentBackendProvider) != null) {
      unawaited(ref.read(agentBackendChoiceProvider.notifier).select(null));
    }
    ref.read(currentSessionProvider.notifier).select(null);
  }

  void _switchBackend(String? backendId) {
    Navigator.of(context).pop();
    unawaited(ref.read(agentBackendChoiceProvider.notifier).select(backendId));
  }

  void _openPage(Widget page) {
    final nav = Navigator.of(context);
    nav.pop();
    unawaited(nav.push(MaterialPageRoute<void>(builder: (_) => page)));
  }

  void _openSearch() {
    final nav = Navigator.of(context);
    final rootContext = nav.context;
    nav.pop();
    unawaited(() async {
      final sessionId = await showSessionSearch(rootContext);
      if (sessionId == null) return;
      if (ref.read(activeAgentBackendProvider) != null) {
        unawaited(ref.read(agentBackendChoiceProvider.notifier).select(null));
      }
      ref.read(currentSessionProvider.notifier).select(sessionId);
    }());
  }

  void _openHosts() {
    final nav = Navigator.of(context);
    final rootContext = nav.context;
    nav.pop();
    unawaited(
      showHostSheet(
        rootContext,
        onManage: () => Navigator.of(rootContext).push(MaterialPageRoute<void>(builder: (_) => const RemoteScreen())),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final q = _query.text.trim();

    final sessions = ref.watch(sessionsProvider).asData?.value ?? const <SessionSummary>[];
    final currentSessionId = ref.watch(currentSessionProvider);
    final activeBackend = ref.watch(activeAgentBackendProvider);
    final backends = ref.watch(agentBackendsProvider).asData?.value?.backends ?? const [];
    final host = ref.watch(activeHostProvider);
    final hostName = ref.watch(hostNameProvider(host)) ?? (host.isLocal ? (zh ? '本机' : 'Local') : (zh ? '远程电脑' : 'Remote'));
    final settings = ref.watch(settingsProvider);

    final matchedSessions = <SessionSummary>[
      for (final s in sessions)
        if (_matches(q, [sessionTitle(s), s.sessionId])) s,
    ].take(q.isEmpty ? 4 : 8).toList();

    final showFocusSection = _matches(q, ['专注', '番茄', '计时', 'pomodoro', 'focus', 'timer', 'study', '桌宠']);
    final showMemorySection = _matches(q, ['记忆', 'agy-memory', 'memory', 'mem', '归档', '待办', 'work desktop', 'todo']);
    final showBackendSection =
        backends.isNotEmpty &&
        _matches(q, [
          'agent',
          'codex',
          'claude',
          'dsh',
          '引擎',
          '后端',
          for (final b in backends) ...[b.id, b.label],
        ]);

    return SafeArea(
      top: false,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(kSheetGutter, 8, kSheetGutter, 10),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _query,
                    focusNode: _focus,
                    onChanged: (_) => setState(() {}),
                    textInputAction: TextInputAction.search,
                    decoration: InputDecoration(
                      prefixIcon: Icon(AppIcons.search, size: 20, color: dsh.textTertiary),
                      suffixIcon: q.isEmpty
                          ? null
                          : IconButton(
                              onPressed: () {
                                _query.clear();
                                setState(() {});
                              },
                              icon: Icon(AppIcons.close, size: 18, color: dsh.textTertiary),
                            ),
                      hintText: zh ? '搜索对话、记忆指令、专注计时、设置…' : 'Search chats, memory, focus, settings…',
                      isDense: true,
                      filled: true,
                      fillColor: colors.surfaceContainerHighest.withValues(alpha: 0.45),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  tooltip: zh ? '关闭' : 'Close',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: Icon(AppIcons.close, size: 20, color: colors.onSurfaceVariant),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 20),
              children: [
                if (showFocusSection) ...[
                  _SectionLabel(zh ? '学习专注护航 · 番茄钟' : 'Study Focus Pomodoro'),
                  _StudyFocusCard(
                    zh: zh,
                    typingFocusOn: settings.typingFocusOptimization,
                    onToggleTypingFocus: (on) =>
                        unawaited(ref.read(settingsProvider.notifier).setTypingFocusOptimization(on)),
                  ),
                  const SizedBox(height: 14),
                ],
                if (showMemorySection) ...[
                  _SectionLabel(zh ? r'全局记忆与任务（E:\agy-memory\）' : r'Global Memory (E:\agy-memory\)'),
                  _PaletteCard(
                    children: [
                      _PaletteTile(
                        icon: AppIcons.files,
                        title: zh ? '读取历史记忆（按需前 50 行）' : 'Read relevant memory (top 50 lines)',
                        subtitle: zh ? r'列出 E:\agy-memory\ 并仅读相关主题' : r'List E:\agy-memory\ and read matching topic',
                        onTap: () => _insertPrompt(_memReadPrompt),
                      ),
                      _PaletteTile(
                        icon: AppIcons.shareFile,
                        title: zh ? '归档本轮进展到记忆库' : 'Archive progress to memory',
                        subtitle: zh ? '按时间倒序追加结论，自动脱敏不覆盖' : 'Append conclusions without overwriting or secrets',
                        onTap: () => _insertPrompt(_memSavePrompt),
                      ),
                      _PaletteTile(
                        icon: AppIcons.appRules,
                        title: zh ? '导出为 Work Desktop 待办清单' : 'Format tasks for Work Desktop',
                        subtitle: zh ? '生成带优先级与预计番茄数的待办条目' : 'Generate prioritized tasks with Pomodoro estimates',
                        onTap: () => _insertPrompt(_workDesktopTodoPrompt),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                ],
                if (matchedSessions.isNotEmpty) ...[
                  _SectionLabel(zh ? '最近对话' : 'Recent conversations'),
                  _PaletteCard(
                    children: [
                      for (final s in matchedSessions)
                        _PaletteTile(
                          icon: AppIcons.chat,
                          title: sessionTitle(s),
                          subtitle: s.sessionId == currentSessionId && activeBackend == null
                              ? (zh ? '当前对话' : 'Current')
                              : null,
                          selected: s.sessionId == currentSessionId && activeBackend == null,
                          onTap: () => _selectSession(s),
                        ),
                    ],
                  ),
                  const SizedBox(height: 14),
                ],
                if (showBackendSection) ...[
                  _SectionLabel(zh ? '切换对话引擎' : 'Switch engine'),
                  _PaletteCard(
                    children: [
                      _PaletteTile(
                        icon: AppIcons.featured,
                        title: zh ? 'DSH 原生引擎' : 'DSH Native',
                        selected: activeBackend == null,
                        onTap: () => _switchBackend(null),
                      ),
                      for (final b in backends)
                        if (b.installed && _matches(q, ['agent', '引擎', '后端', b.id, b.label]))
                          _PaletteTile(
                            icon: AppIcons.bot,
                            title: b.label,
                            subtitle: b.id,
                            selected: activeBackend == b.id,
                            onTap: () => _switchBackend(b.id),
                          ),
                    ],
                  ),
                  const SizedBox(height: 14),
                ],
                _SectionLabel(zh ? '快捷直达' : 'Quick actions'),
                _PaletteCard(
                  children: [
                    if (_matches(q, ['搜索', '历史', 'search', 'chat']))
                      _PaletteTile(
                        icon: AppIcons.search,
                        title: zh ? '全文搜索历史对话' : 'Full conversation search',
                        onTap: _openSearch,
                      ),
                    if (_matches(q, ['新建', '新对话', 'new']))
                      _PaletteTile(
                        icon: AppIcons.newChat,
                        title: zh ? '新建对话' : 'New chat',
                        onTap: _newChat,
                      ),
                    if (_matches(q, ['主机', '电脑', '远程', 'host', 'remote', hostName]))
                      _PaletteTile(
                        icon: AppIcons.swap,
                        title: zh ? '切换主机 / 远程电脑' : 'Switch host / computer',
                        subtitle: hostName,
                        onTap: _openHosts,
                      ),
                    if (_matches(q, ['语音', '朗读', 'tts', 'qwen', '音色', 'voice']))
                      _PaletteTile(
                        icon: AppIcons.readAloud,
                        title: zh ? '朗读音色 / 本地 Qwen3-TTS 配置' : 'Read-aloud voice / Local Qwen3-TTS',
                        subtitle: zh ? '支持局域网 OpenAI WAV 语音流' : 'Supports LAN OpenAI WAV stream',
                        onTap: () => _openPage(const CompanionVoicePage(shared: true)),
                      ),
                    if (_matches(q, ['网页', 'web']))
                      _PaletteTile(
                        icon: AppIcons.webApp,
                        title: zh ? '打开网页版 DSH' : 'Open DSH Web',
                        onTap: () {
                          final nav = Navigator.of(context);
                          final rootContext = nav.context;
                          nav.pop();
                          openDshWeb(rootContext, ref);
                        },
                      ),
                    if (_matches(q, ['设置', 'settings']))
                      _PaletteTile(
                        icon: AppIcons.settings,
                        title: zh ? '应用设置' : 'Settings',
                        onTap: () => _openPage(const SettingsScreen()),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(left: 4, bottom: 6),
    child: Text(
      text,
      style: Theme.of(context).textTheme.labelMedium?.copyWith(color: DshColors.of(context).textTertiary),
    ),
  );
}

class _PaletteCard extends StatelessWidget {
  const _PaletteCard({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    if (children.isEmpty) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.surfaceContainerHighest.withValues(alpha: 0.38),
      shape: Squircle.border(AppShape.md),
      clipBehavior: Clip.antiAlias,
      child: Column(mainAxisSize: MainAxisSize.min, children: children),
    );
  }
}

class _PaletteTile extends StatelessWidget {
  const _PaletteTile({
    required this.icon,
    required this.title,
    this.subtitle,
    this.selected = false,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        child: Row(
          children: [
            Icon(icon, size: 19, color: selected ? colors.primary : colors.onSurfaceVariant),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                      color: selected ? colors.primary : null,
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty)
                    Text(
                      subtitle!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                    ),
                ],
              ),
            ),
            if (selected)
              Icon(AppIcons.selected, size: 18, color: colors.primary)
            else
              Icon(AppIcons.disclosure, size: 16, color: dsh.textTertiary),
          ],
        ),
      ),
    );
  }
}

class _StudyFocusCard extends StatelessWidget {
  const _StudyFocusCard({
    required this.zh,
    required this.typingFocusOn,
    required this.onToggleTypingFocus,
  });

  final bool zh;
  final bool typingFocusOn;
  final ValueChanged<bool> onToggleTypingFocus;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    return ValueListenableBuilder<StudyFocusState>(
      valueListenable: StudyFocus.state,
      builder: (context, s, _) => _PaletteCard(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(AppIcons.queued, size: 20, color: s.active ? colors.primary : colors.onSurfaceVariant),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            s.active
                                ? (s.paused
                                      ? (zh ? '已暂停 · ${s.formatted}' : 'Paused · ${s.formatted}')
                                      : (zh ? '专注中 · ${s.formatted}' : 'Focusing · ${s.formatted}'))
                                : (zh ? '未开启专注计时' : 'Focus timer idle'),
                            style: AppType.tabular(
                              theme.textTheme.titleSmall!.copyWith(
                                fontWeight: FontWeight.w600,
                                color: s.active ? colors.primary : null,
                              ),
                            ),
                          ),
                          Text(
                            zh
                                ? '已完成 ${s.completedCount} 个番茄 · 专注期间自动静默桌宠动画'
                                : '${s.completedCount} completed · pauses pet animation while focusing',
                            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                          ),
                        ],
                      ),
                    ),
                    if (s.active) ...[
                      TextButton(
                        onPressed: StudyFocus.togglePause,
                        child: Text(s.paused ? (zh ? '继续' : 'Resume') : (zh ? '暂停' : 'Pause')),
                      ),
                      TextButton(
                        onPressed: StudyFocus.stop,
                        style: TextButton.styleFrom(foregroundColor: dsh.danger),
                        child: Text(zh ? '结束' : 'Stop'),
                      ),
                    ],
                  ],
                ),
                if (s.active) ...[
                  const SizedBox(height: 8),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(value: s.progress, minHeight: 4),
                  ),
                ],
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final mins in StudyFocus.presetsMinutes)
                      ChoiceChip(
                        label: Text(zh ? '$mins 分钟' : '${mins}m'),
                        selected: s.active && s.totalSeconds == mins * 60,
                        onSelected: (_) => StudyFocus.start(mins),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        zh ? '输入期专注优化（打字暂停桌宠）' : 'Typing focus (pause pet while typing)',
                        style: theme.textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                      ),
                    ),
                    Switch.adaptive(value: typingFocusOn, onChanged: onToggleTypingFocus),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
