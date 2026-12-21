import 'dart:typed_data';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:material_ui/material_ui.dart';

import '../notifier.dart';

/// Lets files be dragged onto [child] from other programs.
class FileDrop extends StatefulWidget {
  const FileDrop({super.key, required this.onFiles, required this.child});
  final void Function(List<({String name, Uint8List bytes})>) onFiles;
  final Widget child;

  @override
  State<FileDrop> createState() => _FileDropState();
}

class _FileDropState extends State<FileDrop> {
  bool _over = false;

  Future<void> _done(DropDoneDetails d) async {
    setState(() => _over = false);
    final files = [
      for (final f in d.files)
        if (f is! DropItemDirectory) (name: f.name, bytes: await f.readAsBytes()),
    ];
    if (mounted) widget.onFiles(files);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return DropTarget(
      enable: !isMobile,
      onDragEntered: (_) => setState(() => _over = true),
      onDragExited: (_) => setState(() => _over = false),
      onDragDone: _done,
      child: Stack(
        children: [
          widget.child,
          if (_over)
            Positioned.fill(
              child: IgnorePointer(
                child: Container(
                  margin: const EdgeInsets.all(8),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: scheme.primaryContainer.withValues(alpha: .85),
                    border: Border.all(color: scheme.primary, width: 2),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    '여기에 놓아 첨부',
                    style: Theme.of(context).textTheme.titleLarge
                        ?.copyWith(color: scheme.onPrimaryContainer),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
