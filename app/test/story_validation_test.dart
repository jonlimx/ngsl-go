import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ngsl_go/core/ai/chatgpt_plan_auth_service.dart';
import 'package:ngsl_go/core/ai/story_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ngsl_go/core/ai/response_stream.dart';
import 'package:ngsl_go/models.dart';

const target = Vocabulary(
  'accept',
  'accept',
  561,
  'verb',
  '接受',
  'agree to receive something',
  '/əkˈsept/',
  ['accept', 'accepted', 'accepting', 'accepts'],
  {},
);
Map<String, dynamic> fixture() => {
  'title': 'A small invitation',
  'paragraphs': [
    {
      'english':
          'Mia decided to accept the invitation. She had never visited the small garden behind her school before. On Saturday morning, she walked there with her brother and met a friendly teacher. They planted flowers together and shared a simple lunch under a tree. When it started to rain, everyone moved inside and drew pictures of the garden. Mia was happy that she had tried something new with her friends.',
      'chinese': '米娅决定接受邀请。她和朋友们一起度过了一天。',
    },
  ],
  'words': [
    {
      'id': 'accept',
      'surface': 'accept',
      'chinese': '接受',
      'english': 'agree to receive something',
      'ukIpa': '/əkˈsept/',
      'usIpa': '/əkˈsept/',
      'collocations': [
        {'english': 'accept an invitation', 'chinese': '接受邀请'},
        {'english': 'accept an offer', 'chinese': '接受提议'},
      ],
      'exampleEnglish': 'I accept your offer.',
      'exampleChinese': '我接受你的提议。',
      'exercise': {
        'prompt': 'Mia decided to ___ the invitation.',
        'answer': 'accept',
        'chinese': '米娅决定接受邀请。',
      },
    },
  ],
  'speakingPrompt': '说一说你会接受什么邀请。',
};
String event(Map<String, dynamic> json) => 'data: ${jsonEncode(json)}\n\n';

class _TestStoryAuth extends ChatGptPlanAuthService {
  @override
  Future<String> getValidAccessToken() async => 'test-token';
}

http.Response storyResponse(Map<String, dynamic> story) => http.Response(
  event({'type': 'response.output_text.delta', 'delta': jsonEncode(story)}) +
      event({
        'type': 'response.completed',
        'response': {'status': 'completed'},
      }),
  200,
  headers: {'content-type': 'text/event-stream; charset=utf-8'},
);

void main() {
  test('SSE metadata does not consume the story text budget', () async {
    final payload = jsonEncode(fixture());
    final bytes = utf8.encode(
      event({'type': 'response.created', 'metadata': 'x' * 2100000}) +
          event({'type': 'response.output_text.delta', 'delta': payload}) +
          event({
            'type': 'response.completed',
            'response': {'status': 'completed'},
          }),
    );
    expect(await readResponseStream(Stream.value(bytes)), payload);
  });

  test('SSE rejects excessive text even without metadata', () async {
    await expectLater(
      readResponseStream(
        Stream.value(
          utf8.encode(
            event({
              'type': 'response.output_text.delta',
              'delta': 'x' * 2000001,
            }),
          ),
        ),
      ),
      throwsA(isA<ContentException>()),
    );
  });

  test(
    'API rejection preserves status and code without echoing messages',
    () async {
      var requests = 0;
      final service = StoryService(
        auth: _TestStoryAuth(),
        client: MockClient((_) async {
          requests++;
          return http.Response(
            jsonEncode({
              'error': {
                'code': 'unsupported_parameter',
                'message': 'private server detail',
              },
            }),
            400,
          );
        }),
      );
      await expectLater(
        service.generate(
          learner: Learner('test', 'Test', false, 5, 'mixed', 'uk'),
          targets: [target],
          model: 'test-model',
          knownWords: [],
          recentTitles: [],
        ),
        throwsA(
          isA<ContentException>().having(
            (error) => error.message,
            'diagnostic',
            allOf(
              contains('HTTP 400'),
              contains('unsupported_parameter'),
              isNot(contains('private server detail')),
            ),
          ),
        ),
      );
      expect(requests, 1);
    },
  );

  test('story targets include every completed new word without sampling', () {
    final newIds = List.generate(40, (i) => 'new$i');
    expect(
      completedNewStoryTargets({
        'newIds': [...newIds, 'unfinished'],
        'done': [...newIds, 'review'],
      }),
      newIds,
    );
    expect(completedNewStoryTargets(null), isEmpty);
    expect(completedNewStoryTargets({'newIds': newIds, 'done': []}), isEmpty);
  });

  test('recall questions and hints use the same source sentence', () async {
    var requests = 0;
    final service = StoryService(
      auth: _TestStoryAuth(),
      client: MockClient((_) async {
        final story = fixture();
        story['paragraphs'] = [
          {
            'sentences': [
              {
                'english': 'Mia said, “I can accept it if you accept it.”',
                'chinese': '米娅说：“如果你接受，我也可以接受。”',
              },
              {
                'english': '“Accept the invitation,” said her brother.',
                'chinese': '她哥哥说：“接受邀请吧。”',
              },
            ],
          },
          {
            'sentences': [
              {
                'english': story['paragraphs'][0]['english'],
                'chinese': story['paragraphs'][0]['chinese'],
              },
            ],
          },
        ];
        final word = story['words'][0] as Map;
        word.remove('exercise');
        word['surface'] = 'accepted';
        requests++;
        return storyResponse(story);
      }),
    );
    final story = await service.generate(
      learner: Learner('test', 'Test', false, 5, 'mixed', 'uk'),
      targets: [target],
      model: 'test-model',
      knownWords: [],
      recentTitles: [],
    );
    expect(story['words'][0]['exercise'], {
      'prompt': '“___ the invitation,” said her brother.',
      'answer': 'Accept',
      'chinese': '她哥哥说：“接受邀请吧。”',
    });
    expect(
      story['paragraphs'][0]['english'],
      contains('“Accept the invitation,”'),
    );
    expect(story['paragraphs'][0]['chinese'], contains('她哥哥说：“接受邀请吧。”'));
    expect(requests, 1);
  });

  for (final invalidExamples in [false, true]) {
    test(
      invalidExamples
          ? 'checks exactly five cards and keeps the story when they fail'
          : 'a 40-word story survives when atmosphere has no source sentence',
      () async {
        final verbs =
            ('accept add answer arrive ask bake call carry check clean close collect '
                    'count dance draw drink enjoy finish help join laugh learn listen look '
                    'move open paint plan play read rest return share sing smile speak start '
                    'talk visit atmosphere')
                .split(' ');
        final targets = [
          for (final verb in verbs)
            Vocabulary(verb, verb, 1, 'verb', '释义', 'definition', 'IPA', [
              verb,
            ], {}),
        ];
        final story = fixture();
        story['paragraphs'] = [
          for (final group in [verbs.take(20), verbs.skip(20)])
            {
              'sentences': [
                for (final verb in group)
                  {
                    'english': verb == 'atmosphere'
                        ? 'They all felt at home together.'
                        : 'We can $verb together tomorrow.',
                    'chinese': '提示 $verb',
                  },
              ],
            },
        ];
        story['words'] = [
          for (final verb in verbs)
            {
              'id': verb,
              'surface': verb,
              'chinese': '释义',
              'english': 'definition',
              'ukIpa': 'IPA',
              'usIpa': 'IPA',
              'collocations': [
                {'english': '$verb together', 'chinese': '搭配'},
                {'english': '$verb tomorrow', 'chinese': '搭配'},
              ],
              'exampleEnglish': invalidExamples
                  ? 'An unrelated example.'
                  : 'We can $verb today.',
              'exampleChinese': '例句',
            },
        ];
        var requests = 0;
        final result =
            await StoryService(
              auth: _TestStoryAuth(),
              client: MockClient((_) async {
                requests++;
                return storyResponse(story);
              }),
            ).generate(
              learner: Learner('test', 'Test', false, 40, 'mixed', 'uk'),
              targets: targets,
              model: 'test-model',
              knownWords: [],
              recentTitles: [],
            );

        final words = result['words'] as List;
        expect(requests, 1);
        expect(result['title'], story['title']);
        expect(result['targetWordIds'], verbs);
        expect(words, hasLength(invalidExamples ? 35 : 40));
        for (final word in words) {
          if (word['id'] == 'atmosphere') {
            expect(word['exercise'], isNull);
            continue;
          }
          expect(word['exercise'], {
            'prompt': 'We can ___ together tomorrow.',
            'answer': word['id'],
            'chinese': '提示 ${word['id']}',
          });
        }
      },
    );
  }

  test(
    'complete target-aligned story passes',
    () => expect(validateStory(fixture(), [target])['title'], isNotEmpty),
  );
  test('missing target and invented word form fail', () {
    final missing = fixture();
    missing['words'][0]['surface'] = 'accepted';
    expect(
      () => validateStory(missing, [target]),
      throwsA(isA<ContentException>()),
    );
    final invented = fixture();
    invented['words'][0]['surface'] = 'acceptation';
    expect(
      () => validateStory(invented, [target]),
      throwsA(isA<ContentException>()),
    );
  });
  test('cloze must reconstruct an actual story sentence', () {
    final wrong = fixture();
    wrong['words'][0]['exercise']['prompt'] = 'They will ___ my plan tomorrow.';
    expect(
      () => validateStory(wrong, [target]),
      throwsA(isA<ContentException>()),
    );
  });
  test('incomplete translations or collocations fail', () {
    final wrong = fixture();
    wrong['words'][0]['exampleChinese'] = '';
    expect(
      () => validateStory(wrong, [target]),
      throwsA(isA<ContentException>()),
    );
    final missing = fixture();
    missing['words'][0]['collocations'] = [];
    expect(
      () => validateStory(missing, [target]),
      throwsA(isA<ContentException>()),
    );
  });
  test(
    'SSE handles UTF-8 split across byte chunks and requires completion',
    () async {
      final text = jsonEncode(fixture());
      final bytes = utf8.encode(
        event({'type': 'response.output_text.delta', 'delta': text}) +
            event({
              'type': 'response.completed',
              'response': {'status': 'completed'},
            }),
      );
      final chunks = [
        for (var i = 0; i < bytes.length; i += 7)
          bytes.sublist(i, (i + 7).clamp(0, bytes.length)),
      ];
      expect(await readResponseStream(Stream.fromIterable(chunks)), text);
      expect(
        readResponseStream(
          Stream.value(
            utf8.encode(
              event({'type': 'response.output_text.delta', 'delta': text}),
            ),
          ),
        ),
        throwsA(isA<ContentException>()),
      );
    },
  );
  test(
    'SSE refusal/incomplete response cannot be saved as successful content',
    () async {
      expect(
        readResponseStream(
          Stream.value(utf8.encode(event({'type': 'response.incomplete'}))),
        ),
        throwsA(isA<ContentException>()),
      );
    },
  );
}
