import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../store.dart';
import '../widgets/call_view.dart';
import '../widgets/conversation.dart';
import '../widgets/dialogs.dart';
import '../widgets/feed_view.dart';
import '../widgets/sidebar.dart';
import '../widgets/thread_panel.dart';
import '../widgets/top_bar.dart';

/// Wide: sidebar | conversation | thread. Narrow: one of them at a time.
class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final wide = MediaQuery.sizeOf(context).width >= 760;
    final nothingOpen = s.channelId == null && s.feed == null;
    if (wide && nothingOpen && s.channels.isNotEmpty) {
      final first = s.channels.firstWhere(
        (c) => c.isDefault,
        orElse: () => s.channels.first,
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (s.channelId == null && s.feed == null) s.openChannel(first.id);
      });
    }

    final calling = s.call.active && s.call.expanded;
    final main = calling
        ? const CallView()
        : s.feed != null
        ? FeedView(feed: s.feed!, wide: wide)
        : s.channel != null
        ? Conversation(key: ValueKey(s.channelId), channel: s.channel!, wide: wide)
        : const SizedBox();
    final thread = s.threadId == null
        ? null
        : ThreadPanel(key: ValueKey(s.threadId), wide: wide);

    final Widget body;
    if (wide) {
      body = Column(
        children: [
          const TopBar(),
          Expanded(
            child: Row(
              children: [
                const SizedBox(width: 256, child: Sidebar()),
                const VerticalDivider(),
                Expanded(child: main),
                if (thread != null) ...[
                  const VerticalDivider(),
                  SizedBox(
                    width: (MediaQuery.sizeOf(context).width * .3).clamp(300, 420),
                    child: thread,
                  ),
                ],
              ],
            ),
          ),
        ],
      );
    } else if (calling) {
      body = main;
    } else if (nothingOpen) {
      body = const Column(
        children: [
          TopBar(),
          Expanded(child: Sidebar()),
        ],
      );
    } else {
      body = thread ?? main;
    }

    void quickSwitch() => showQuickSwitcher(context);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): quickSwitch,
        const SingleActivator(LogicalKeyboardKey.keyK, meta: true): quickSwitch,
      },
      child: PopScope(
        canPop: wide || nothingOpen,
        onPopInvokedWithResult: (popped, _) {
          if (!popped) thread != null ? s.closeThread() : s.goHome();
        },
        child: Focus(
          autofocus: true,
          child: Scaffold(
            body: SafeArea(
              child: Column(
                children: [
                  Expanded(child: body),
                  const CallBar(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
