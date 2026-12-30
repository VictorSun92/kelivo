import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;

import 'voice_call_transcript.dart';

enum VoiceCallStatus { connecting, live, ended }

/// One GPT-Live call over WebRTC, from dialling to hang-up.
class VoiceCallSession extends ChangeNotifier {
  VoiceCallSession({required this.apiKey, required this.instructions});

  static const model = 'gpt-live-1.2';
  static const voice = 'marin';
  static final _endpoint = Uri.parse('https://api.openai.com/v1/live/sessions');

  final String apiKey;
  final String instructions;

  final transcript = VoiceCallTranscript();
  final log = <String>[];
  final _clock = Stopwatch()..start();

  VoiceCallStatus status = VoiceCallStatus.connecting;
  String? error;
  bool muted = false;
  bool speaker = true;
  String network = '';

  RTCPeerConnection? _peer;
  RTCDataChannel? _events;
  MediaStream? _microphone;
  Timer? _statsTimer;
  final _closed = Completer<void>();
  bool _disposed = false;

  bool get _over => _disposed || status == VoiceCallStatus.ended;

  Future<void> start() async {
    try {
      await _connect();
    } catch (e) {
      await _end(error: '$e');
    }
  }

  Future<void> _connect() async {
    // The iOS voice-processing unit, and with it echo cancellation, depends on
    // this session mode, so set it before the microphone opens.
    await Helper.setAppleAudioConfiguration(
      AppleAudioConfiguration(
        appleAudioCategory: AppleAudioCategory.playAndRecord,
        appleAudioCategoryOptions: {
          AppleAudioCategoryOption.defaultToSpeaker,
          AppleAudioCategoryOption.allowBluetooth,
          AppleAudioCategoryOption.allowBluetoothA2DP,
        },
        appleAudioMode: AppleAudioMode.voiceChat,
      ),
    );
    final microphone = await navigator.mediaDevices.getUserMedia({
      'audio': {
        'echoCancellation': true,
        'noiseSuppression': true,
        'autoGainControl': true,
      },
      'video': false,
    });
    _microphone = microphone;
    if (_over) return _release();
    _note('microphone ready');

    final peer = await createPeerConnection({'sdpSemantics': 'unified-plan'});
    _peer = peer;
    if (_over) return _release();
    final gathered = Completer<void>();
    peer.onIceGatheringState = (state) {
      if (state == RTCIceGatheringState.RTCIceGatheringStateComplete &&
          !gathered.isCompleted) {
        gathered.complete();
      }
    };
    peer.onConnectionState = (state) {
      _note(state.name);
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        unawaited(_end(error: 'Connection lost'));
      }
    };
    for (final track in microphone.getAudioTracks()) {
      await peer.addTrack(track, microphone);
    }
    final events = await peer.createDataChannel(
      'oai-events',
      RTCDataChannelInit(),
    );
    _events = events;
    events.onMessage = (message) =>
        _handle(jsonDecode(message.text) as Map<String, dynamic>);

    await peer.setLocalDescription(await peer.createOffer());
    await gathered.future.timeout(const Duration(seconds: 10));
    final offer = await peer.getLocalDescription();
    _note('offer ready');
    if (_over) return _release();

    final response = await http
        .post(
          _endpoint,
          headers: {
            'Authorization': 'Bearer $apiKey',
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'session': {
              'model': model,
              'instructions': instructions,
              'input': [
                {
                  'type': 'message',
                  'role': 'developer',
                  'content': [
                    {
                      'type': 'input_text',
                      'text':
                          'The call has just connected. Greet the user now.',
                    },
                  ],
                },
              ],
              'audio': {
                'output': {'voice': voice},
              },
              'delegation': {'type': 'client'},
            },
            'transport': {'type': 'webrtc', 'sdp': offer!.sdp},
          }),
        )
        .timeout(const Duration(seconds: 20));
    _note('HTTP ${response.statusCode}');
    final body = jsonDecode(utf8.decode(response.bodyBytes)) as Map;
    if (response.statusCode != 201) {
      throw StateError(
        '${(body['error'] as Map?)?['message'] ?? 'HTTP ${response.statusCode}'}',
      );
    }
    if (_over) return _release();
    await peer.setRemoteDescription(
      RTCSessionDescription(
        (body['transport'] as Map)['sdp'] as String,
        'answer',
      ),
    );
    _statsTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(_readStats()),
    );
  }

  void _handle(Map<String, dynamic> event) {
    final type = event['type'] as String;
    if (type == 'session.closed' && !_closed.isCompleted) _closed.complete();
    if (_disposed) return;
    switch (type) {
      case 'session.input_transcript.delta' ||
          'session.output_transcript.delta':
        transcript.add(
          fromUser: type == 'session.input_transcript.delta',
          startMs: event['start_ms'] as int,
          endMs: event['end_ms'] as int,
          text: event['delta'] as String,
        );
        notifyListeners();
      case 'session.started':
        status = VoiceCallStatus.live;
        _note(type);
      case 'session.delegation.created':
        _note(type);
        // An unanswered delegation leaves the user waiting in silence.
        _send({
          'type': 'session.commentary.append',
          'delegation_id': (event['delegation'] as Map)['id'],
          'content':
              'No backend is connected in this test call. Answer from what you '
              'already know, or say that you cannot look it up.',
        });
      case 'session.closed':
        _note('$type ${event['reason']} ${event['usage']}');
        unawaited(_end());
      case 'error':
        _note('error ${jsonEncode(event['error'])}');
      default:
        _note(type);
    }
  }

  Future<void> _readStats() async {
    final peer = _peer;
    if (peer == null) return;
    final reports = await peer.getStats();
    if (_over) return;
    Map<dynamic, dynamic>? find(bool Function(StatsReport) test) {
      for (final report in reports) {
        if (test(report)) return report.values;
      }
      return null;
    }

    final audio = find((r) => r.type == 'inbound-rtp');
    final pair = find(
      (r) => r.type == 'candidate-pair' && r.values['nominated'] == true,
    );
    final rtt = pair?['currentRoundTripTime'];
    final jitter = audio?['jitter'];
    network = [
      if (rtt is num) 'RTT ${(rtt * 1000).round()} ms',
      if (jitter is num) 'jitter ${(jitter * 1000).round()} ms',
      if (audio != null)
        'lost ${audio['packetsLost']}/${audio['packetsReceived']}',
    ].join(' · ');
    notifyListeners();
  }

  void setMuted(bool value) {
    muted = value;
    for (final track in _microphone?.getAudioTracks() ?? const []) {
      track.enabled = !value;
    }
    _note(value ? 'muted' : 'unmuted');
  }

  Future<void> setSpeaker(bool value) async {
    speaker = value;
    _note(value ? 'speaker' : 'earpiece');
    await Helper.setSpeakerphoneOn(value);
  }

  Future<void> hangUp() async {
    if (_over) return;
    await _closeRemote();
    await _end();
  }

  /// Ends the billed session. `session.closed` carries the billed duration.
  Future<void> _closeRemote() async {
    if (status != VoiceCallStatus.live) return;
    _send({'type': 'session.close'});
    await _closed.future.timeout(
      const Duration(seconds: 3),
      onTimeout: () => _note('no session.closed'),
    );
  }

  void _send(Map<String, dynamic> event) {
    unawaited(_events?.send(RTCDataChannelMessage(jsonEncode(event))));
  }

  Future<void> _end({String? error}) async {
    if (status == VoiceCallStatus.ended) return;
    status = VoiceCallStatus.ended;
    this.error = error;
    _clock.stop();
    if (network.isNotEmpty) _note(network);
    _note(error == null ? 'ended' : 'ended: $error');
    await _release();
  }

  Future<void> _release() async {
    _statsTimer?.cancel();
    final microphone = _microphone;
    final events = _events;
    final peer = _peer;
    _microphone = null;
    _events = null;
    _peer = null;
    for (final track in microphone?.getTracks() ?? const []) {
      await track.stop();
    }
    await microphone?.dispose();
    await events?.close();
    await peer?.dispose();
  }

  void _note(String text) {
    if (_disposed) return;
    final seconds = _clock.elapsedMilliseconds / 1000;
    log.add('${seconds.toStringAsFixed(1).padLeft(6)}  $text');
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_closeRemote().whenComplete(_release));
    super.dispose();
  }
}
