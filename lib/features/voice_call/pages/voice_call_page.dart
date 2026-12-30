import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../../core/services/voice_call/voice_call_prompt.dart';
import '../../../core/services/voice_call/voice_call_session.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../shared/widgets/ios_form_text_field.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/ios_tile_button.dart';
import '../../../shared/widgets/snackbar.dart';

/// Trial page for GPT-Live calls on a real phone. The strings are not
/// localized because the real call screen replaces it.
class VoiceCallPage extends StatefulWidget {
  const VoiceCallPage({super.key});

  @override
  State<VoiceCallPage> createState() => _VoiceCallPageState();
}

class _VoiceCallPageState extends State<VoiceCallPage> {
  /// Kept for this run of the app only, never written to disk.
  static String _apiKey = '';

  final _keyController = TextEditingController(text: _apiKey);
  VoiceCallSession? _call;

  @override
  void dispose() {
    _call?.dispose();
    _keyController.dispose();
    unawaited(WakelockPlus.disable());
    super.dispose();
  }

  void _dial() {
    final key = _keyController.text.trim();
    if (key.isEmpty) return;
    FocusScope.of(context).unfocus();
    _apiKey = key;
    _call?.dispose();
    final call = VoiceCallSession(
      apiKey: key,
      instructions: renderVoiceCallPrompt(
        locale: Localizations.localeOf(context).toLanguageTag(),
        tools: '- None in this call.',
      ),
    );
    setState(() => _call = call);
    unawaited(WakelockPlus.enable());
    unawaited(call.start());
  }

  Future<void> _copyLog(VoiceCallSession call) async {
    await Clipboard.setData(
      ClipboardData(
        text: [
          ...call.log,
          '',
          for (final turn in call.transcript.turns)
            '[${(turn.startMs / 1000).toStringAsFixed(1)}-'
                '${(turn.endMs / 1000).toStringAsFixed(1)}] '
                '${turn.fromUser ? '我' : '助手'}：${turn.text.trim()}',
        ].join('\n'),
      ),
    );
    if (mounted) showAppSnackBar(context, message: '已复制通话记录');
  }

  @override
  Widget build(BuildContext context) {
    final call = _call;
    return Scaffold(
      appBar: AppBar(
        leading: IosIconButton(
          icon: Lucide.ArrowLeft,
          size: 22,
          minSize: 44,
          semanticLabel: '返回',
          onTap: () => Navigator.of(context).maybePop(),
        ),
        title: const Text('通话验证版'),
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: call == null
              ? _buildDialer()
              : ListenableBuilder(
                  listenable: call,
                  builder: (context, _) => _buildCall(context, call),
                ),
        ),
      ),
    );
  }

  Widget _buildDialer() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      IosFormTextField(
        label: 'OpenAI API Key',
        controller: _keyController,
        hintText: 'sk-…',
        obscureText: true,
        autocorrect: false,
        enableSuggestions: false,
      ),
      const SizedBox(height: 16),
      IosTileButton(label: '拨打', icon: Lucide.Phone, onTap: _dial),
    ],
  );

  Widget _buildCall(BuildContext context, VoiceCallSession call) {
    final cs = Theme.of(context).colorScheme;
    final ended = call.status == VoiceCallStatus.ended;
    final turns = call.transcript.turns;
    return Column(
      children: [
        Text(
          switch (call.status) {
            VoiceCallStatus.connecting => '正在接通…',
            VoiceCallStatus.live => call.muted ? '通话中（已静音）' : '通话中',
            VoiceCallStatus.ended =>
              call.error == null ? '通话已结束' : '通话中断：${call.error}',
          },
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 4),
        Text(
          call.network,
          style: TextStyle(
            fontSize: 12,
            color: cs.onSurface.withValues(alpha: 0.6),
          ),
        ),
        Expanded(
          child: ListView.builder(
            reverse: true,
            padding: const EdgeInsets.symmetric(vertical: 16),
            itemCount: turns.length,
            itemBuilder: (context, index) {
              final turn = turns[turns.length - 1 - index];
              return Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(
                  '${turn.fromUser ? '我' : '助手'}：${turn.text.trim()}',
                  style: TextStyle(
                    color: turn.fromUser ? cs.primary : cs.onSurface,
                  ),
                ),
              );
            },
          ),
        ),
        Wrap(
          alignment: WrapAlignment.center,
          spacing: 12,
          runSpacing: 12,
          children: ended
              ? [
                  IosTileButton(
                    label: '复制记录',
                    icon: Lucide.Clipboard,
                    onTap: () => unawaited(_copyLog(call)),
                  ),
                  IosTileButton(label: '重拨', icon: Lucide.Phone, onTap: _dial),
                ]
              : [
                  IosTileButton(
                    label: call.muted ? '取消静音' : '静音',
                    icon: Lucide.Mic,
                    onTap: () => call.setMuted(!call.muted),
                  ),
                  IosTileButton(
                    label: call.speaker ? '切到听筒' : '切到扬声器',
                    icon: Lucide.Volume2,
                    onTap: () => unawaited(call.setSpeaker(!call.speaker)),
                  ),
                  IosTileButton(
                    label: '挂断',
                    icon: Lucide.X,
                    foregroundColor: cs.error,
                    onTap: () => unawaited(call.hangUp()),
                  ),
                ],
        ),
      ],
    );
  }
}
