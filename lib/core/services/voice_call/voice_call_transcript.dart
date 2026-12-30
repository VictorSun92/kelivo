class VoiceCallTurn {
  VoiceCallTurn({
    required this.fromUser,
    required this.startMs,
    required this.endMs,
    required this.text,
  });

  final bool fromUser;
  final int startMs;
  int endMs;
  String text;
}

/// Groups transcript deltas into turns.
///
/// Both sides can speak at once, so their deltas arrive interleaved and each
/// speaker's turn is tracked on its own.
class VoiceCallTranscript {
  /// A speaker who resumes within this time after the other side spoke is
  /// still on the same turn.
  static const _resumeWindowMs = 1500;

  final turns = <VoiceCallTurn>[];

  void add({
    required bool fromUser,
    required int startMs,
    required int endMs,
    required String text,
  }) {
    final index = turns.lastIndexWhere((turn) => turn.fromUser == fromUser);
    if (index >= 0 &&
        (index == turns.length - 1 ||
            startMs - turns[index].endMs < _resumeWindowMs)) {
      turns[index]
        ..text += text
        ..endMs = endMs;
      return;
    }
    turns.add(
      VoiceCallTurn(
        fromUser: fromUser,
        startMs: startMs,
        endMs: endMs,
        text: text,
      ),
    );
  }
}
