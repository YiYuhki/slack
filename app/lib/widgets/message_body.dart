import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../format.dart';
import '../store.dart';
import 'common.dart';

class MessageBody extends StatefulWidget {
  const MessageBody(this.body, {super.key, this.edited = false});
  final String body;
  final bool edited;

  @override
  State<MessageBody> createState() => _MessageBodyState();
}

class _MessageBodyState extends State<MessageBody> {
  final _links = <TapGestureRecognizer>[];

  void _disposeLinks() {
    for (final l in _links) {
      l.dispose();
    }
    _links.clear();
  }

  @override
  void dispose() {
    _disposeLinks();
    super.dispose();
  }

  InlineSpan _span(Segment seg, Store s, ColorScheme scheme) {
    final has = seg.styles.contains;
    if (has(Style.codeBlock)) {
      return WidgetSpan(
        child: Container(
          width: double.infinity,
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            border: Border.all(color: scheme.outlineVariant),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(seg.text, style: const TextStyle(fontFamily: 'Mono', fontSize: 13)),
        ),
      );
    }
    if (has(Style.emoji)) {
      return WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: Tooltip(
          message: ':${seg.text}:',
          child: EmojiView(':${seg.text}:', size: 17),
        ),
      );
    }
    final toMe = has(Style.mention) && (seg.userId == null || s.isMe(seg.userId!));
    TapGestureRecognizer? tap;
    if (has(Style.link)) {
      tap = TapGestureRecognizer()
        ..onTap = () =>
            launchUrl(Uri.parse(seg.text), mode: LaunchMode.externalApplication);
      _links.add(tap);
    }
    return TextSpan(
      text: seg.text,
      recognizer: tap,
      style: TextStyle(
        fontWeight: has(Style.bold) || has(Style.mention) ? FontWeight.w700 : null,
        fontStyle: has(Style.italic) ? FontStyle.italic : null,
        decoration: has(Style.strike)
            ? TextDecoration.lineThrough
            : has(Style.link)
            ? TextDecoration.underline
            : null,
        fontFamily: has(Style.code) ? 'Mono' : null,
        color: toMe
            ? scheme.tertiary
            : has(Style.link) || has(Style.mention)
            ? scheme.primary
            : null,
        backgroundColor: has(Style.code)
            ? scheme.surfaceContainerHighest
            : toMe
            ? scheme.tertiary.withValues(alpha: .14)
            : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = context.watch<Store>();
    final t = Theme.of(context);
    _disposeLinks();
    return Text.rich(
      TextSpan(
        style: t.textTheme.bodyMedium?.copyWith(fontSize: 15, height: 1.45),
        children: [
          for (final seg in parseMarkup(
            widget.body,
            s.nameOf,
            const {},
            s.emoji.keys.toSet(),
          ))
            _span(seg, s, t.colorScheme),
          if (widget.edited) TextSpan(text: ' (편집됨)', style: t.textTheme.bodySmall),
        ],
      ),
    );
  }
}
