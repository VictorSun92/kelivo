import 'package:Kelivo/core/services/voice_call/voice_call_transcript.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late VoiceCallTranscript transcript;

  setUp(() => transcript = VoiceCallTranscript());

  void add(bool fromUser, int startMs, String text) => transcript.add(
    fromUser: fromUser,
    startMs: startMs,
    endMs: startMs + 200,
    text: text,
  );

  List<String> lines() => [
    for (final turn in transcript.turns)
      '${turn.fromUser ? 'user' : 'assistant'}: ${turn.text}',
  ];

  test('keeps overlapping speech in one turn per speaker', () {
    add(true, 0, '平时都能帮我');
    add(false, 200, '我是');
    add(true, 400, '做点什么');
    add(false, 600, '你的助手');

    expect(lines(), ['user: 平时都能帮我做点什么', 'assistant: 我是你的助手']);
  });

  test('starts a new turn when a speaker returns after the other side', () {
    add(true, 0, '你好');
    add(false, 1000, '你好，请说');
    add(true, 5000, '讲个故事');

    expect(lines(), ['user: 你好', 'assistant: 你好，请说', 'user: 讲个故事']);
  });

  test('a pause without a reply does not split the turn', () {
    add(true, 0, '我想想');
    add(true, 9000, '还是算了');

    expect(lines(), ['user: 我想想还是算了']);
  });
}
