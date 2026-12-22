import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../store.dart';
import 'admin.dart';
import 'ai.dart';
import 'common.dart';
import 'dialogs.dart';
import 'search.dart';
import 'settings.dart';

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
              PopupMenuItem(value: () => copyInvite(s), child: const Text('초대 코드 복사')),
              PopupMenuItem(
                value: () => showWorkspaceMembers(context),
                child: const Text('멤버'),
              ),
              PopupMenuItem(
                value: () => showEmojiManager(context),
                child: const Text('커스텀 이모지'),
              ),
              if (s.isAdmin) ...[
                PopupMenuItem(
                  value: () => showRename(context),
                  child: const Text('이름 변경'),
                ),
                PopupMenuItem(
                  value: () => confirmRotateInvite(context),
                  child: const Text('초대 코드 새로 만들기'),
                ),
              ],
              if (s.isAdmin && s.config.ai)
                PopupMenuItem(
                  value: () => toggleAi(context),
                  child: Text(s.workspace!.aiEnabled ? 'AI 기능 끄기' : 'AI 기능 켜기'),
                ),
              if (s.isOwner)
                PopupMenuItem(
                  value: () => exportWorkspace(context),
                  child: const Text('데이터 내보내기'),
                ),
              PopupMenuItem(
                value: () => confirmLeaveWorkspace(context),
                child: const Text('워크스페이스 나가기'),
              ),
              const PopupMenuDivider(),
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
                    if (q.trim().isEmpty) return;
                    s.openFeed(FeedKind.search, search: SearchQuery(text: q.trim()));
                  },
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '메시지 검색',
                    prefixIcon: const Icon(Icons.search, size: 18),
                    suffixIcon: IconButton(
                      tooltip: '상세 검색',
                      iconSize: 18,
                      onPressed: () => showSearchFilters(context, _search.text),
                      icon: const Icon(Icons.tune),
                    ),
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
              PopupMenuItem(
                value: () => showAvatarEditor(context),
                child: const Text('프로필 사진'),
              ),
              PopupMenuItem(
                value: () => showNotificationSettings(context),
                child: const Text('알림 설정'),
              ),
              PopupMenuItem(
                value: () => showPasswordEditor(context),
                child: const Text('비밀번호 변경'),
              ),
              PopupMenuItem(
                value: () => showDeleteAccount(context),
                child: const Text('계정 삭제'),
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
