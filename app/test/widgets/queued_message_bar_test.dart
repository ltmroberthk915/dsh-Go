import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/ui/chat/queued_message_bar.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Widget page(List<Widget> rows, {bool dark = false}) => MaterialApp(
  locale: const Locale('en'),
  localizationsDelegates: L10n.localizationsDelegates,
  supportedLocales: L10n.supportedLocales,
  theme: dark ? ThemeData.dark() : ThemeData.light(),
  home: Scaffold(
    body: SizedBox(
      width: 300,
      child: Column(children: rows),
    ),
  ),
);

void main() {
  testWidgets('actions stay scoped to one queue entry and do not overlap', (tester) async {
    final done = Completer<bool>();
    final calls = <String>[];
    Widget bar(String id) => QueuedMessageBar(
      key: ValueKey(id),
      text: 'Two pending messages can have exactly the same text',
      imageCount: 1,
      onSteer: () {
        calls.add('steer $id');
        return done.future;
      },
      onDelete: () async {
        calls.add('delete $id');
        return true;
      },
    );
    await tester.pumpWidget(page([bar('a'), bar('b')], dark: true));
    await tester.pumpAndSettle();
    expect(find.byIcon(AppIcons.image), findsNWidgets(2));
    await tester.tap(find.text('Steer').last);
    await tester.tap(find.text('Steer').last);
    await tester.pump();
    await tester.tap(find.byTooltip('Delete').last);
    expect(calls, ['steer b']);
    await tester.pumpWidget(page([bar('b'), bar('a')], dark: true));
    await tester.pump();
    await tester.tap(find.byTooltip('Delete').last);
    expect(calls, ['steer b', 'delete a']);
    done.complete(false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Something went wrong. Try again.'), findsOneWidget);
    await tester.pumpAndSettle();
  });

  testWidgets('unavailable steering explains why and more copies the entire text', (tester) async {
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    const text = 'Queue item that is much too long for one row.\nKeep every line on copy.';
    await tester.pumpWidget(
      page([
        QueuedMessageBar(
          text: text,
          imageCount: 2,
          onSteer: null,
          onDelete: () async => true,
          disabledReason: 'Desktop owns this turn',
        ),
      ]),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.text(text)).overflow, TextOverflow.ellipsis);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Steer')).onPressed, isNull);
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    expect(find.text('Desktop owns this turn'), findsOneWidget);
    expect(find.text('Image × 2'), findsOneWidget);
    expect(tester.widget<SelectableText>(find.byType(SelectableText)).data, text);
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();
    expect(copied, text);
  });
}
