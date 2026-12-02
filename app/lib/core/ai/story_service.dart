import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../../models.dart';
import '../../network_policy.dart';
import 'response_stream.dart';
import 'chatgpt_plan_auth_service.dart';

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
                  '''Create original vocabulary-learning material for a Chinese-speaking ${learner.child ? 'school-age child. Use safe, warm everyday situations, no adult themes or frightening violence' : 'adult learning everyday and workplace English'}. Write a coherent, interesting 130–200 word English story (children: 100–150 words). Include a small problem and a satisfying outcome; do not force unrelated words together. Naturally use every supplied target in its supplied meaning; select its exact surface form from supplied forms. Prefer simple known/background vocabulary and avoid unnecessary extra unknown words. The known-word list is self-reported, not proof of every meaning. Include natural repetition when helpful, not mechanical repetition. Explain only the target sense with short Chinese and simple English. Give two or three genuinely common collocations per word with Chinese meanings; each must contain the target or an allowed form. Give an original natural bilingual example. UK and US IPA must match the target part of speech and meaning, including stress; verify homographs such as record and present. Return each paragraph as a sequence of complete English sentences with a faithful Chinese translation for each sentence. The app uses the first sentence containing exactly one occurrence of each target's declared surface form for its recall question. Ensure that occurrence uses the supplied meaning. Do not add blanks to the story. Include one brief Chinese speaking task that asks the learner to use one or two targets in a NEW situation. Internally review grammar, collocations, meaning, translations, and all target occurrences before returning JSON. Avoid topics/titles used recently. No markdown in fields. Do not claim the text is a real news event or a dictionary quotation.''',
              'input': [
                {
                  'role': 'user',
                  'content': jsonEncode({
                    'topic': learner.topic,
                    if (feedback != null)
                      'retryFeedback':
                          'Previous attempt failed: $feedback. Generate a fresh story and verify each target has a complete sentence containing its declared surface form exactly once before returning.',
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
        await response.stream.drain<void>().timeout(
          const Duration(seconds: 15),
        );
        final message = switch (response.statusCode) {
          401 => 'ChatGPT 连接已过期，请在设置中重新连接。',
          403 => '当前账号暂时不能使用这个模型，请在设置中更换模型或重新连接。',
          429 => 'ChatGPT 使用额度或请求频率已达到限制，请稍后再试。',
          _ => 'ChatGPT 暂时无法生成故事，请稍后重试。',
        };
        if (response.statusCode == 408 ||
            response.statusCode == 429 ||
            response.statusCode >= 500) {
          throw ContentException(message);
        }
        throw _StoryRejected(message);
      }
      final raw = await readResponseStream(
        response.stream,
      ).timeout(const Duration(minutes: 2));
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        throw const ContentException('故事格式不完整，请重试。');
      }
      return validateStory(_withRecallExercises(decoded), targets);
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
  static Map<String, dynamic> _withRecallExercises(Map<String, dynamic> story) {
    final paragraphs = story['paragraphs'];
    final words = story['words'];
    if (paragraphs is! List || words is! List) {
      throw const ContentException('故事格式不完整，请重试。');
    }

    final sentences = <({String english, String chinese})>[];
    final displayParagraphs = <Map<String, String>>[];
    for (final paragraph in paragraphs) {
      final lines = paragraph is Map ? paragraph['sentences'] : null;
      if (lines is! List || lines.isEmpty) {
        throw const ContentException('故事段落不完整，请重试。');
      }
      final start = sentences.length;
      for (final line in lines) {
        final english = line is Map ? line['english'] : null;
        final chinese = line is Map ? line['chinese'] : null;
        if (english is! String ||
            english.trim().isEmpty ||
            chinese is! String ||
            chinese.trim().isEmpty) {
          throw const ContentException('故事句子或中文翻译不完整，请重试。');
        }
        sentences.add((english: english.trim(), chinese: chinese.trim()));
      }
      final paragraphSentences = sentences.skip(start);
      displayParagraphs.add({
        'english': paragraphSentences.map((line) => line.english).join(' '),
        'chinese': paragraphSentences.map((line) => line.chinese).join(),
      });
    }

    final displayWords = <Map<String, dynamic>>[];
    for (final word in words) {
      final surface = word is Map<String, dynamic> ? word['surface'] : null;
      if (word is! Map<String, dynamic> ||
          surface is! String ||
          surface.trim().isEmpty) {
        throw const ContentException('故事的目标词不完整，请重试。');
      }
      final pattern = RegExp(
        '(?<![a-z])${RegExp.escape(surface.trim())}(?![a-z])',
        caseSensitive: false,
      );
      Map<String, String>? exercise;
      for (final line in sentences) {
        final matches = pattern.allMatches(line.english).iterator;
        if (!matches.moveNext()) continue;
        final match = matches.current;
        if (matches.moveNext()) continue;
        exercise = {
          'prompt': line.english.replaceRange(match.start, match.end, '___'),
          'answer': line.english.substring(match.start, match.end),
          'chinese': line.chinese,
        };
        break;
      }
      if (exercise == null) {
        throw ContentException('故事中找不到可为 ${surface.trim()} 出题的原句，请重试。');
      }
      displayWords.add({...word, 'exercise': exercise});
    }
    return {...story, 'paragraphs': displayParagraphs, 'words': displayWords};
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
        'minItems': 2,
        'maxItems': 8,
        'items': object({
          'sentences': {'type': 'array', 'minItems': 1, 'items': bilingual},
        }),
      },
      'words': {
        'type': 'array',
        'minItems': ids.length,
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
