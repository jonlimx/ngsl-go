import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'models.dart';

class ExampleWordIndex {
  ExampleWordIndex(Iterable<Vocabulary> words) {
    for (final word in words) {
      _headwords[_normalize(word.word)] = word;
      for (final form in word.teachingForms) {
        final token = _normalize(form);
        if (!_forms.containsKey(token)) {
          _forms[token] = word;
        } else if (_forms[token]?.id != word.id) {
          _forms[token] = null;
        }
      }
    }
  }

  final _headwords = <String, Vocabulary>{};
  final _forms = <String, Vocabulary?>{};

  static String _normalize(String word) =>
      word.toLowerCase().replaceAll('’', "'");

  Vocabulary? lookup(String token) {
    final normalized = _normalize(token);
    return _headwords[normalized] ?? _forms[normalized];
  }
}

typedef ExampleWordLinks = ({
  ExampleWordIndex index,
  ValueChanged<Vocabulary> open,
});

class LinkedExample extends StatefulWidget {
  const LinkedExample({
    super.key,
    required this.sentence,
    required this.style,
    this.currentWordId,
    this.linkStyle,
    required this.links,
  });

  final String sentence;
  final String? currentWordId;
  final TextStyle style;
  final TextStyle? linkStyle;
  final ExampleWordLinks links;

  @override
  State<LinkedExample> createState() => _LinkedExampleState();
}

class _LinkedExampleState extends State<LinkedExample> {
  static final _token = RegExp(r"[A-Za-z]+(?:[-'’][A-Za-z]+)*");
  final _recognizers = <Vocabulary, TapGestureRecognizer>{};

  @override
  void didUpdateWidget(LinkedExample oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sentence != widget.sentence ||
        oldWidget.currentWordId != widget.currentWordId ||
        oldWidget.links.index != widget.links.index) {
      _disposeRecognizers();
    }
  }

  void _disposeRecognizers() {
    for (final recognizer in _recognizers.values) {
      recognizer.dispose();
    }
    _recognizers.clear();
  }

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final linkStyle = TextStyle(
      color: Theme.of(context).colorScheme.primary,
      decoration: TextDecoration.underline,
    ).merge(widget.linkStyle);
    final spans = <TextSpan>[];

    void addToken(String token, Vocabulary? word) {
      if (word == null || word.id == widget.currentWordId) {
        spans.add(TextSpan(text: token));
        return;
      }
      spans.add(
        TextSpan(
          text: token,
          style: linkStyle,
          recognizer: _recognizers.putIfAbsent(
            word,
            () => TapGestureRecognizer()..onTap = () => widget.links.open(word),
          ),
        ),
      );
    }

    final sentence = widget.sentence;
    var offset = 0;
    for (final match in _token.allMatches(sentence)) {
      if (match.start > offset) {
        spans.add(TextSpan(text: sentence.substring(offset, match.start)));
      }
      final token = match[0]!;
      final word = widget.links.index.lookup(token);
      if (word == null && token.contains('-')) {
        final parts = token.split('-');
        addToken(parts.first, widget.links.index.lookup(parts.first));
        for (final part in parts.skip(1)) {
          spans.add(const TextSpan(text: '-'));
          addToken(part, widget.links.index.lookup(part));
        }
      } else {
        addToken(token, word);
      }
      offset = match.end;
    }
    if (offset < sentence.length) {
      spans.add(TextSpan(text: sentence.substring(offset)));
    }
    return Text.rich(TextSpan(children: spans), style: widget.style);
  }
}
