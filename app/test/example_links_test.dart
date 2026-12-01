import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ngsl_go/audio.dart';
import 'package:ngsl_go/example_links.dart';
import 'package:ngsl_go/main.dart';
import 'package:ngsl_go/models.dart';
import 'package:ngsl_go/store.dart';

void main() {
  testWidgets('tapping an example inflection opens the base word and returns', (
    tester,
  ) async {
    const sentence = 'She ran past Mars.';
    const words = [
      Vocabulary('walk', 'walk', 1, 'verb', '走', 'move on foot', '', [], {
        'exampleEnglish': sentence,
        'exampleChinese': '她跑过了火星。',
      }),
      Vocabulary('run', 'run', 2, 'verb', '跑', 'move fast', '', ['ran'], {}),
    ];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(Speech.channel, (_) async => null);
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(Speech.channel, null),
    );
    late Directory directory;
    late StudyStore store;
    late String learnerId;
    await tester.runAsync(() async {
      directory = await Directory.systemTemp.createTemp('ngsl_example_ui_');
      store = StudyStore(directory);
      learnerId = await store.createLearner('学习者', true);
      await store.ensurePlan(learnerId, words);
    });
    addTearDown(() async {
      store.dispose();
      await directory.delete(recursive: true);
    });

    await tester.pumpWidget(VocabularyApp(store: store, words: words));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('查词'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'walk');
    await tester.pumpAndSettle();
    final searchResult = find.descendant(
      of: find.byType(ListTile),
      matching: find.text('walk'),
    );
    await tester.tap(searchResult);
    await tester.pumpAndSettle();

    final example = find.byType(LinkedExample);
    await tester.ensureVisible(example);
    await tester.pumpAndSettle();
    final paragraph = tester.renderObject<RenderParagraph>(
      find.descendant(of: example, matching: find.byType(RichText)),
    );
    expect(paragraph.text.toPlainText(), sentence);
    final linked = <String?>[];
    paragraph.text.visitChildren((span) {
      if (span is TextSpan && span.recognizer != null) linked.add(span.text);
      return true;
    });
    expect(linked, ['ran']);

    final bounds = paragraph.getBoxesForSelection(
      const TextSelection(baseOffset: 4, extentOffset: 7),
    );
    await tester.tapAt(paragraph.localToGlobal(bounds.single.toRect().center));
    await tester.pumpAndSettle();
    expect(tester.widget<WordCard>(find.byType(WordCard).last).word.id, 'run');
    await tester.tap(find.byIcon(Icons.close).last);
    await tester.pumpAndSettle();
    expect(tester.widget<WordCard>(find.byType(WordCard)).word.id, 'walk');
    expect(example, findsOneWidget);
    expect(store.practiceLog(learnerId), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });
}
