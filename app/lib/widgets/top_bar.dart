import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../store.dart';
import 'common.dart';
import 'dialogs.dart';

class TopBar extends StatefulWidget {
  const TopBar({super.key});

  @override
  State<TopBar> createState() => _TopBarState();
}

class _TopBarState extends State<TopBar> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final t = Theme.of(context);
    return Container(
      height: 54,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: t.colorScheme.surfaceContainerLow,
        border: Border(bottom: BorderSide(color: t.colorScheme.outlineVariant)),
      ),
      child: Row(
        children: [
          PopupMenuButton<VoidCallback>(
            tooltip: '워크스페이스',
            onSelected: (run) => run(),
            itemBuilder: (_) => [
              for (final w in s.workspaces)
                CheckedPopupMenuItem(
                  value: () => s.attempt(() => s.openWorkspace(w)),
                  checked: w.id == s.workspace?.id,
                  child: Text(w.name),
                ),
              const PopupMenuDivider(),
              PopupMenuItem(
                value: () async {
                  await Clipboard.setData(ClipboardData(text: s.workspace!.inviteCode));
                  s.notices.add('초대 코드를 복사했습니다: ${s.workspace!.inviteCode}');
                },
                child: const Text('초대 코드 복사'),
              ),
              PopupMenuItem(
                value: () => showAddWorkspace(context),
                child: const Text('워크스페이스 추가'),
              ),
            ],
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 220),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      s.workspace?.name ?? '',
                      overflow: TextOverflow.ellipsis,
                      style: t.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w800,
                        color: t.colorScheme.primary,
                      ),
                    ),
                  ),
                  const Icon(Icons.unfold_more, size: 18),
                ],
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: TextField(
                  controller: _search,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (q) {
                    if (q.trim().isNotEmpty) s.openFeed(FeedKind.search, query: q.trim());
                  },
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '메시지 검색',
                    prefixIcon: const Icon(Icons.search, size: 18),
                    filled: true,
                    fillColor: t.colorScheme.surface,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(20),
                      borderSide: BorderSide(color: t.colorScheme.outlineVariant),
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          if (!s.connected)
            Tooltip(
              message: '서버에 다시 연결하는 중',
              child: Icon(Icons.cloud_off, color: t.colorScheme.tertiary),
            ),
          const SizedBox(width: 8),
          PopupMenuButton<VoidCallback>(
            tooltip: '내 프로필',
            onSelected: (run) => run(),
            itemBuilder: (_) => [
              PopupMenuItem(
                value: () => showProfileEditor(context),
                child: const Text('프로필 및 상태'),
              ),
              PopupMenuItem(value: s.logout, child: const Text('로그아웃')),
            ],
            child: Avatar(s.me!.id, size: 32, presence: true),
          ),
        ],
      ),
    );
  }
}
