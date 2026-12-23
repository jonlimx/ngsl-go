import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import '../../models.dart';
import '../../network_policy.dart';
import 'response_stream.dart';
import 'chatgpt_plan_auth_service.dart';

List<String> completedNewStoryTargets(Map<String, dynamic>? plan) {
  if (plan == null) return [];
  final done = (plan['done'] as List? ?? []).toSet();
  return (plan['newIds'] as List? ?? [])
      .cast<String>()
      .where(done.contains)
      .toSet()
      .toList();
}

class StoryService {
  StoryService({http.Client? client, ChatGptPlanAuthService? auth})
    : client = OfflineAwareClient(client: client),
      auth = auth ?? ChatGptPlanAuthService.instance;
  final http.Client client;
  final ChatGptPlanAuthService auth;
  bool _cancelled = false;
  void cancel() {
    _cancelled = true;
    client.close();
  }

  Future<Map<String, dynamic>> generate({
    required Learner learner,
    required List<Vocabulary> targets,
    required String model,
    required Iterable<String> knownWords,
    required Iterable<String> recentTitles,
  }) async {
    final revision = NetworkPolicy.revision;
    String? feedback;
    try {
      for (var attempt = 0; ; attempt++) {
        NetworkPolicy.requireOnline(revision);
        if (_cancelled) throw const ContentException('已取消故事生成。');
        try {
          return await _generateOnce(
            learner: learner,
            targets: targets,
            model: model,
            knownWords: knownWords,
            recentTitles: recentTitles,
            feedback: feedback,
          );
        } on _StoryRejected {
          rethrow;
        } on ContentException catch (error) {
          NetworkPolicy.requireOnline(revision);
          if (_cancelled || attempt >= 2) rethrow;
          feedback = error.message;
          await Future<void>.delayed(Duration(seconds: 2 * (attempt + 1)));
        }
      }
    } finally {
      client.close();
    }
  }

  Future<Map<String, dynamic>> _generateOnce({
    required Learner learner,
    required List<Vocabulary> targets,
    required String model,
    required Iterable<String> knownWords,
    required Iterable<String> recentTitles,
    String? feedback,
  }) async {
    try {
      NetworkPolicy.requireOnline();
      final minimumWords = targets.length * (learner.child ? 12 : 14);
      final storyMinimum = minimumWords > (learner.child ? 100 : 130)
          ? minimumWords
          : (learner.child ? 100 : 130);
      final storyMaximum = storyMinimum + (learner.child ? 50 : 70);
      final token = await auth.getValidAccessToken();
      final request =
          http.Request('POST', Uri.parse('https://api.openai.com/v1/responses'))
            ..headers.addAll({
              'Authorization': 'Bearer $token',
              'Content-Type': 'application/json',
              'Accept': 'text/event-stream',
            })
            ..body = jsonEncode({
              'model': model,
              'store': false,
              'stream': true,
              'instructions':
                  '''Create original vocabulary-learning material for a Chinese-speaking ${learner.child ? 'school-age child. Use safe, warm everyday situations, no adult themes or frightening violence' : 'adult learning everyday and workplace English'}. Write a coherent, interesting $storyMinimum–$storyMaximum word English story. These are ALL new words completed today: include EVERY supplied target in this one story, with no omissions or sampling. Extend the story if needed for complete, natural coverage. Include a small problem and a satisfying outcome; do not force unrelated words together. Naturally use every supplied target in its supplied meaning; select its exact surface form from supplied forms. Prefer simple known/background vocabulary and avoid unnecessary extra unknown words. The known-word list is self-reported, not proof of every meaning. Include natural repetition when helpful, not mechanical repetition. Explain only the target sense with short Chinese and simple English. Give two or three genuinely common collocations per word with Chinese meanings; each must contain the target or an allowed form. Give an original natural bilingual example. UK and US IPA must match the target part of speech and meaning, including stress; verify homographs such as record and present. Return each paragraph as a sequence of complete English sentences with a faithful Chinese translation for each sentence. For each target, prefer a sentence with one occurrence of its declared surface form in the supplied meaning so the app can make a recall question. Do not add blanks to the story. Include one brief Chinese speaking task that asks the learner to use one or two targets in a NEW situation. Internally review grammar, collocations, meaning, translations, and all target occurrences before returning JSON. Avoid topics/titles used recently. No markdown in fields. Do not claim the text is a real news event or a dictionary quotation.''',
              'input': [
                {
                  'role': 'user',
                  'content': jsonEncode({
                    'topic': learner.topic,
                    if (feedback != null)
                      'retryFeedback':
                          'Previous attempt failed: $feedback. Generate a new story with complete bilingual paragraphs and a speaking task.',
                    'targets': [
                      for (final w in targets)
                        {
                          'id': w.id,
                          'word': w.word,
                          'partOfSpeech': w.pos,
                          'chinese': w.chinese,
                          'english': w.english,
                          'forms': w.teachingForms.toList(),
                          'referenceIpa': w.referenceIpa,
                          'inflections': w.content['inflections'] ?? [],
                          'wordFamily': w.content['wordFamily'] ?? [],
                          'usageNotes': w.content['usageNotes'] ?? [],
                        },
                    ],
                    'knownWords': knownWords.take(2809).toList(),
                    'recentTitles': recentTitles.take(12).toList(),
                  }),
                },
              ],
              'text': {
                'format': {
                  'type': 'json_schema',
                  'name': 'ngsl_daily_story',
                  'strict': true,
                  'schema': schema(targets.map((w) => w.id).toList()),
                },
              },
            });
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 40));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        // Retain only a machine-readable error code, never request credentials
        // or a server message that could echo submitted learning material.
        final errorBody = StringBuffer();
        var size = 0;
        await for (final chunk in response.stream.timeout(
          const Duration(seconds: 15),
        )) {
          size += chunk.length;
          if (size > 16384) break;
          errorBody.write(utf8.decode(chunk, allowMalformed: true));
        }
        String? code;
        try {
          final body = jsonDecode(errorBody.toString());
          final candidate = body is Map && body['error'] is Map
              ? body['error']['code']
              : null;
          if (candidate is String &&
              RegExp(r'^[a-zA-Z0-9_.-]{1,80}$').hasMatch(candidate)) {
            code = candidate;
          }
        } on FormatException {
          // A proxy may return HTML rather than an API error object.
        }
        final message = switch (response.statusCode) {
          401 => 'ChatGPT 连接已过期，请在设置中重新连接。',
          403 => '当前账号暂时不能使用这个模型，请在设置中更换模型或重新连接。',
          429 => 'ChatGPT 使用额度或请求频率已达到限制，请稍后再试。',
          _ => 'ChatGPT 暂时无法生成故事，请稍后重试。',
        };
        final detail =
            '$message（HTTP ${response.statusCode}${code == null ? '' : '，$code'}）';
        if (response.statusCode == 408 ||
            response.statusCode == 429 ||
            response.statusCode >= 500) {
          throw ContentException(detail);
        }
        throw _StoryRejected(detail);
      }
      final raw =
          await readResponseStream(
            response.stream,
            idleTimeout: const Duration(minutes: 3),
          ).timeout(
            Duration(
              minutes: targets.length <= 10
                  ? 2
                  : 2 + (targets.length / 10).ceil(),
            ),
          );
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        throw const ContentException('故事格式不完整，请重试。');
      }
      return validateStory(
        _withRecallExercises(decoded, targets),
        targets,
        sampleWords: true,
      );
    } on ChatGptPlanAuthException {
      rethrow;
    } on ContentException {
      rethrow;
    } on TimeoutException {
      throw const ContentException('故事生成超时，请重试。已有学习记录不受影响。');
    } on SocketException {
      throw const ContentException('暂时无法联网。可以先复习已保存的单词和故事。');
    } on http.ClientException {
      throw const ContentException('连接已中断或生成已取消，请重试。');
    } on FormatException {
      throw const ContentException('故事内容没有完整返回，请重试。');
    }
  }

  // Keep the stored paragraph/exercise format. Both the cloze and its hint
  // come from the same bilingual sentence used to render the story.
  static Map<String, dynamic> _withRecallExercises(
    Map<String, dynamic> story,
    List<Vocabulary> targets,
  ) {
    final paragraphs = story['paragraphs'];
    final words = story['words'];
    if (paragraphs is! List) {
      throw const ContentException('故事格式不完整，请重试。');
    }

    final sentences = <({String english, String chinese})>[];
    final displayParagraphs = <Map<String, String>>[];
    for (final paragraph in paragraphs) {
      final lines = paragraph is Map ? paragraph['sentences'] : null;
      if (lines is! List) continue;
      final start = sentences.length;
      for (final line in lines) {
        final english = line is Map ? line['english'] : null;
        final chinese = line is Map ? line['chinese'] : null;
        if (english is! String || english.trim().isEmpty) continue;
        sentences.add((
          english: english.trim(),
          chinese: chinese is String ? chinese.trim() : '',
        ));
      }
      if (sentences.length == start) continue;
      final paragraphSentences = sentences.skip(start);
      displayParagraphs.add({
        'english': paragraphSentences.map((line) => line.english).join(' '),
        'chinese': paragraphSentences.map((line) => line.chinese).join(),
      });
    }

    final displayWords = <Map<String, dynamic>>[];
    final remaining = {for (final target in targets) target.id: target};
    for (final word in words is List ? words : const []) {
      if (word is! Map) continue;
      final target = remaining[word['id']];
      if (target == null) continue;

      // Check field types for every card so even unreviewed cards can render.
      const textFields = [
        'english',
        'chinese',
        'ukIpa',
        'usIpa',
        'exampleEnglish',
        'exampleChinese',
      ];
      if (textFields.any((key) => !_hasText(word[key]))) continue;
      final collocations = word['collocations'];
      if (collocations is! List ||
          collocations.any(
            (c) =>
                c is! Map || !_hasText(c['english']) || !_hasText(c['chinese']),
          )) {
        continue;
      }

      final forms = {
        target.word.toLowerCase(),
        ...target.teachingForms.map((form) => form.toLowerCase()),
      };
      final declared = word['surface'];
      final preferred = declared is String ? declared.trim().toLowerCase() : '';
      final exercise = _recallExercise(sentences, [
        if (forms.remove(preferred)) preferred,
        ...forms,
      ]);
      displayWords.add({
        'id': target.id,
        'surface': exercise?['answer'] ?? target.word,
        for (final key in textFields) key: word[key],
        'collocations': collocations,
        'exercise': ?exercise,
      });
      remaining.remove(target.id);
    }
    return {
      ...story,
      'paragraphs': displayParagraphs,
      'words': displayWords,
      'targetWordIds': targets.map((word) => word.id).toList(),
    };
  }

  static bool _hasText(Object? value) =>
      value is String && value.trim().isNotEmpty;

  static Map<String, String>? _recallExercise(
    List<({String english, String chinese})> sentences,
    List<String> forms,
  ) {
    for (final form in forms) {
      final pattern = RegExp(
        '(?<![a-z])${RegExp.escape(form)}(?![a-z])',
        caseSensitive: false,
      );
      for (final line in sentences) {
        if (line.chinese.isEmpty || line.english.contains('___')) continue;
        final matches = pattern.allMatches(line.english).iterator;
        if (!matches.moveNext()) continue;
        final match = matches.current;
        if (matches.moveNext()) continue;
        return {
          'prompt': line.english.replaceRange(match.start, match.end, '___'),
          'answer': line.english.substring(match.start, match.end),
          'chinese': line.chinese,
        };
      }
    }
    return null;
  }

  static Map<String, dynamic> schema(List<String> ids) {
    Map<String, dynamic> object(Map<String, dynamic> properties) => {
      'type': 'object',
      'additionalProperties': false,
      'properties': properties,
      'required': properties.keys.toList(),
    };
    const string = {'type': 'string'};
    final bilingual = object({'english': string, 'chinese': string});
    return object({
      'title': string,
      'paragraphs': {
        'type': 'array',
        'minItems': 1,
        'maxItems': 8,
        'items': object({
          'sentences': {'type': 'array', 'minItems': 1, 'items': bilingual},
        }),
      },
      'words': {
        'type': 'array',
        'maxItems': ids.length,
        'items': object({
          'id': {'type': 'string', 'enum': ids},
          'surface': string,
          'chinese': string,
          'english': string,
          'ukIpa': string,
          'usIpa': string,
          'collocations': {
            'type': 'array',
            'minItems': 2,
            'maxItems': 3,
            'items': bilingual,
          },
          'exampleEnglish': string,
          'exampleChinese': string,
        }),
      },
      'speakingPrompt': string,
    });
  }
}

class _StoryRejected extends ContentException {
  const _StoryRejected(super.message);
}
