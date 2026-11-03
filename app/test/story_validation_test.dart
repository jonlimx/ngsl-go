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

void main() {
  test(
    'invalid cloze is retried and only the validated story returns',
    () async {
      var requests = 0;
      final service = StoryService(
        auth: _TestStoryAuth(),
        client: MockClient((request) async {
          final story = fixture();
          if (++requests == 1) {
            story['words'][0]['exercise']['answer'] = 'wrong';
          } else {
            expect(request.body, contains('retryFeedback'));
          }
          return http.Response(
            event({
                  'type': 'response.output_text.delta',
                  'delta': jsonEncode(story),
                }) +
                event({
                  'type': 'response.completed',
                  'response': {'status': 'completed'},
                }),
            200,
            headers: {'content-type': 'text/event-stream; charset=utf-8'},
          );
        }),
      );
      final story = await service.generate(
        learner: Learner('test', 'Test', false, 5, 'mixed', 'uk'),
        targets: [target],
        model: 'test-model',
        knownWords: [],
        recentTitles: [],
      );
      expect(story['words'][0]['exercise']['answer'], 'accept');
      expect(requests, 2);
    },
  );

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
