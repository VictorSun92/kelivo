import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/models/message_part.dart';
import 'package:Kelivo/core/services/api/providers/claude/claude_history.dart';
import 'package:Kelivo/core/services/api/providers/claude/claude_thinking_recovery.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk_handler.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/utils/multimodal_input_utils.dart';
import 'package:Kelivo/features/home/services/message_builder_service.dart';

import '../../../support/claude_test_api.dart';

class _Context implements BuildContext {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _thinking = {
  'type': 'thinking',
  // Omitted display still carries a signature that must survive storage.
  'thinking': '',
  'signature': 'opaque-state',
};
const _text = {'type': 'text', 'text': 'Answer.'};
const _tools = [
  {
    'type': 'function',
    'function': {
      'name': 'lookup',
      'parameters': {'type': 'object', 'properties': <String, dynamic>{}},
    },
  },
];

ToolCallPart _card(
  String id,
  String content,
  String? result, [
  Map<String, dynamic>? metadata,
]) => ToolCallPart(
  jsonEncode({
    'id': id,
    'name': 'create_memory',
    'arguments': {'content': content},
    'content': result,
    'metadata': ?metadata,
  }),
);

String _round() => sseRound('m1', [
  {
    'type': 'content_block_start',
    'index': 0,
    'content_block': {'type': 'thinking', 'thinking': '', 'signature': ''},
  },
  {
    'type': 'content_block_delta',
    'index': 0,
    'delta': {'type': 'signature_delta', 'signature': 'opaque-state'},
  },
  {'type': 'content_block_stop', 'index': 0},
  {
    'type': 'content_block_start',
    'index': 1,
    'content_block': {'type': 'text', 'text': ''},
  },
  {
    'type': 'content_block_delta',
    'index': 1,
    'delta': {'type': 'text_delta', 'text': 'Answer.'},
  },
  {'type': 'content_block_stop', 'index': 1},
  {
    'type': 'message_delta',
    'delta': {'stop_reason': 'end_turn'},
  },
  {'type': 'message_stop'},
]);

void main() {
  for (final backend in ['claude', 'deepseek', 'vertex']) {
    final deepseek = backend == 'deepseek';
    final vertex = backend == 'vertex';
    for (final stream in [false, true]) {
      for (final toolsAvailable in [false, true]) {
        test(
          'no-tool thinking survives SQLite reload: backend=$backend, stream=$stream, tools=$toolsAvailable',
          () async {
            final config = vertex
                ? vertexClaudeConfig()
                : deepseek
                ? deepSeekClaudeConfig()
                : claudeConfig();
            final modelId = vertex
                ? 'claude-sonnet-4-6@20260217'
                : deepseek
                ? 'deepseek-flash'
                : 'claude-sonnet-4-6';
            final exchange = await captureClaudeExchange(
              config: config,
              modelId: modelId,
              stream: stream,
              tools: toolsAvailable ? _tools : null,
              replies: const [
                {
                  'content': [_thinking, _text],
                  'stop_reason': 'end_turn',
                },
              ],
              sseRounds: stream ? [_round()] : null,
            );
            final root = await Directory.systemTemp.createTemp(
              'claude_history_',
            );
            final dbFile = File('${root.path}/chat.sqlite');
            var repository = ChatDatabaseRepository.open(file: dbFile);
            addTearDown(() async {
              await repository.close();
              await root.delete(recursive: true);
            });
            await repository.ensureReady();
            final conversation = Conversation(id: 'c', title: 'Thinking');
            await repository.putConversation(conversation);
            final assistant = ChatMessage(
              id: 'a1',
              role: 'assistant',
              conversationId: 'c',
              providerId: config.id,
              modelId: modelId,
              parts: StreamChunkHandler.collect(exchange.chunks).parts,
            );
            await repository.putMessage(assistant);
            for (final artifact
                in exchange.chunks.whereType<ProviderArtifact>()) {
              await repository.setProviderArtifact(
                assistant.id,
                artifact.kind,
                artifact.payload,
              );
            }
            await repository.close();
            repository = ChatDatabaseRepository.open(file: dbFile);
            await repository.ensureReady();
            final restored = (await repository.getMessage('a1'))!;
            final artifacts = await repository.getProviderArtifactsForMessages([
              'a1',
            ], claudeTurnArtifactKind);
            final builder = MessageBuilderService(
              chatService: ChatService(),
              contextProvider: _Context(),
              providerArtifactLookup: (message, kind) =>
                  kind == claudeTurnArtifactKind ? artifacts[message.id] : null,
            );
            final history = builder.buildApiMessages(
              messages: [
                ChatMessage(
                  role: 'user',
                  content: 'hello',
                  conversationId: 'c',
                ),
                restored,
                ChatMessage(
                  role: 'user',
                  content: 'Continue.',
                  conversationId: 'c',
                ),
              ],
              versionSelections: const {},
              currentConversation: conversation,
              includeToolMessages: true,
              claudeSource: (providerId: config.id, modelId: modelId),
            );
            final body = await captureClaudeRequestBody(
              config: config,
              modelId: modelId,
              messages: history,
              tools: toolsAvailable ? _tools : null,
            );
            expect(body['messages'], [
              {'role': 'user', 'content': 'hello'},
              {
                'role': 'assistant',
                'content': [_thinking, _text],
              },
              {'role': 'user', 'content': 'Continue.'},
            ]);
          },
        );
      }
    }
  }

  test('an empty visible reply still carries its original thinking', () async {
    final config = claudeConfig();
    const modelId = 'claude-sonnet-4-6';
    final assistant = ChatMessage(
      role: 'assistant',
      conversationId: 'c',
      providerId: config.id,
      modelId: modelId,
      content: '',
    );
    final builder = MessageBuilderService(
      chatService: ChatService(),
      contextProvider: _Context(),
      providerArtifactLookup: (message, kind) => kind == claudeTurnArtifactKind
          ? encodeClaudeTurn([
              [_thinking],
            ])
          : null,
    );
    List<Map<String, dynamic>> build(String provider, String model) =>
        builder.buildApiMessages(
          messages: [
            ChatMessage(role: 'user', content: 'hello', conversationId: 'c'),
            assistant,
            ChatMessage(
              role: 'user',
              content: 'Continue.',
              conversationId: 'c',
            ),
          ],
          versionSelections: const {},
          currentConversation: null,
          includeToolMessages: true,
          claudeSource: (providerId: provider, modelId: model),
        );
    final body = await captureClaudeRequestBody(
      config: config,
      modelId: modelId,
      messages: build(config.id, modelId),
    );
    expect((body['messages'] as List)[1], {
      'role': 'assistant',
      'content': [_thinking],
    });
    for (final source in [
      (providerId: 'another-provider', modelId: modelId),
      (providerId: config.id, modelId: 'another-model'),
    ]) {
      expect(
        build(source.providerId, source.modelId).any(
          (message) => message.containsKey(multimodalInternalClaudeTurnKey),
        ),
        isFalse,
      );
    }
  });

  test(
    'prefix recovery survives SQLite reload without dropping fresh thinking',
    () async {
      final config = claudeConfig();
      const modelId = 'claude-fable-5-1';
      final oldTurn = encodeClaudeTurn([
        [
          {..._thinking, 'signature': 'stale-state'},
          _text,
        ],
      ]);
      final exchange = await captureClaudeExchange(
        config: config,
        modelId: modelId,
        messages: [
          {'role': 'user', 'content': 'Edited question'},
          {
            'role': 'assistant',
            'content': 'Answer.',
            multimodalInternalClaudeTurnKey: oldTurn,
          },
          {'role': 'user', 'content': 'Continue'},
        ],
        statusCodes: const [400, 200],
        replies: const [
          {
            'type': 'error',
            'error': {
              'type': 'invalid_request_error',
              'message':
                  'messages.1.content.0: Invalid `signature` in `thinking` block. '
                  'The block is bound to a different conversation. Remove the block.',
            },
          },
          {
            'content': [_thinking, _text],
            'stop_reason': 'end_turn',
          },
        ],
      );
      expect(exchange.bodies, hasLength(2));
      final root = await Directory.systemTemp.createTemp('claude_recovery_');
      final file = File('${root.path}/chat.sqlite');
      var repository = ChatDatabaseRepository.open(file: file);
      addTearDown(() async {
        await repository.close();
        await root.delete(recursive: true);
      });
      await repository.ensureReady();
      final conversation = Conversation(id: 'c', title: 'Edited history');
      await repository.putConversation(conversation);
      for (final id in ['old', 'fresh']) {
        await repository.putMessage(
          ChatMessage(
            id: id,
            role: 'assistant',
            conversationId: 'c',
            providerId: config.id,
            modelId: modelId,
            content: 'Answer.',
          ),
        );
      }
      await repository.setProviderArtifact(
        'old',
        claudeTurnArtifactKind,
        oldTurn,
      );
      for (final artifact in exchange.chunks.whereType<ProviderArtifact>()) {
        await repository.setProviderArtifact(
          'fresh',
          artifact.kind,
          artifact.payload,
        );
      }
      await repository.close();
      repository = ChatDatabaseRepository.open(file: file);
      await repository.ensureReady();
      final artifacts = <String, Map<String, String>>{};
      for (final kind in [
        claudeTurnArtifactKind,
        claudeThinkingRecoveryArtifactKind,
      ]) {
        artifacts[kind] = await repository.getProviderArtifactsForMessages([
          'old',
          'fresh',
        ], kind);
      }
      final builder = MessageBuilderService(
        chatService: ChatService(),
        contextProvider: _Context(),
        providerArtifactLookup: (message, kind) => artifacts[kind]?[message.id],
      );
      final history = builder.buildApiMessages(
        messages: [
          ChatMessage(
            role: 'user',
            content: 'Edited question',
            conversationId: 'c',
          ),
          (await repository.getMessage('old'))!,
          ChatMessage(role: 'user', content: 'Continue', conversationId: 'c'),
          (await repository.getMessage('fresh'))!,
          ChatMessage(role: 'user', content: 'Next', conversationId: 'c'),
        ],
        versionSelections: const {},
        currentConversation: conversation,
        includeToolMessages: true,
        claudeSource: (providerId: config.id, modelId: modelId),
      );
      final resumed = await captureClaudeExchange(
        config: config,
        modelId: modelId,
        messages: history,
      );
      expect(resumed.bodies, hasLength(1));
      final messages = resumed.bodies.single['messages'] as List;
      expect(messages[1]['content'], [_text]);
      expect(messages[3]['content'], [_thinking, _text]);
      expect(
        resumed.chunks
            .whereType<ProviderArtifact>()
            .lastWhere(
              (artifact) => artifact.kind == claudeThinkingRecoveryArtifactKind,
            )
            .payload,
        artifacts[claudeThinkingRecoveryArtifactKind]!['fresh'],
      );
      expect(
        await repository.getProviderArtifactsForMessages([
          'old',
        ], claudeTurnArtifactKind),
        {'old': oldTurn},
      );
      final fresh = (await repository.getMessage('fresh'))!;
      for (final edit in ['unchanged', 'text', 'remove-parts']) {
        final text = edit == 'text' ? 'Edited answer' : fresh.content;
        final version = (await repository.appendMessageVersion(
          messageId: fresh.id,
          content: text,
          parts: edit == 'remove-parts' ? [TextPart(text)] : null,
        ))!.message;
        for (final kind in artifacts.keys) {
          artifacts[kind]!.addAll(
            await repository.getProviderArtifactsForMessages([
              version.id,
            ], kind),
          );
        }
        final editedHistory = builder.buildApiMessages(
          messages: [
            ChatMessage(
              role: 'user',
              content: 'Edited question',
              conversationId: 'c',
            ),
            (await repository.getMessage('old'))!,
            ChatMessage(role: 'user', content: 'Continue', conversationId: 'c'),
            version,
            ChatMessage(role: 'user', content: 'Next', conversationId: 'c'),
          ],
          versionSelections: const {},
          currentConversation: conversation,
          includeToolMessages: true,
          claudeSource: (providerId: config.id, modelId: modelId),
        );
        final body = await captureClaudeRequestBody(
          config: config,
          modelId: modelId,
          messages: editedHistory,
        );
        final sent = body['messages'] as List;
        expect(sent[1]['content'], [_text], reason: edit);
        expect(
          sent[3]['content'],
          edit == 'remove-parts'
              ? text
              : [
                  _thinking,
                  {'type': 'text', 'text': text},
                ],
          reason: edit,
        );
      }
    },
  );

  for (final edited in ['Edited answer', '']) {
    test('editing a tool reply preserves its tool pair: "$edited"', () async {
      final config = claudeConfig();
      const modelId = 'claude-sonnet-4-6';
      final assistant = ChatMessage(
        role: 'assistant',
        conversationId: 'c',
        providerId: config.id,
        modelId: modelId,
        parts: [_card('call1', 'remember', 'saved'), TextPart(edited)],
      );
      final builder = MessageBuilderService(
        chatService: ChatService(),
        contextProvider: _Context(),
        providerArtifactLookup: (_, kind) => kind == claudeTurnArtifactKind
            ? encodeClaudeTurn([
                [_thinking, _text, clientCall('call1', 'remember')],
                [
                  {'type': 'text', 'text': 'Final answer'},
                ],
              ])
            : null,
      );
      final history = builder.buildApiMessages(
        messages: [
          ChatMessage(role: 'user', content: 'Question', conversationId: 'c'),
          assistant,
          ChatMessage(role: 'user', content: 'Next', conversationId: 'c'),
        ],
        versionSelections: const {},
        currentConversation: null,
        includeToolMessages: true,
        claudeSource: (providerId: config.id, modelId: modelId),
      );
      final body = await captureClaudeRequestBody(
        config: config,
        modelId: modelId,
        messages: history,
      );
      expect(body['messages'], [
        {'role': 'user', 'content': 'Question'},
        {
          'role': 'assistant',
          'content': [
            _thinking,
            if (edited.isNotEmpty) {'type': 'text', 'text': edited},
            clientCall('call1', 'remember'),
          ],
        },
        {
          'role': 'user',
          'content': [
            {'type': 'tool_result', 'tool_use_id': 'call1', 'content': 'saved'},
          ],
        },
        {'role': 'user', 'content': 'Next'},
      ]);
    });
  }

  test('unfinished tools do not leak through the ordinary artifact path', () {
    final builder = MessageBuilderService(
      chatService: ChatService(),
      contextProvider: _Context(),
      providerArtifactLookup: (message, kind) => kind == claudeTurnArtifactKind
          ? encodeClaudeTurn([
              [_thinking, clientCall('call1', 'remember')],
            ])
          : null,
    );
    final history = builder.buildApiMessages(
      messages: [
        ChatMessage(
          role: 'assistant',
          conversationId: 'c',
          providerId: 'p',
          modelId: 'm',
          parts: [const TextPart('Waiting.'), _card('call1', 'remember', null)],
        ),
      ],
      versionSelections: const {},
      currentConversation: null,
      includeToolMessages: true,
      claudeSource: (providerId: 'p', modelId: 'm'),
    );
    expect(history.single['content'], 'Waiting.');
    expect(
      history.single.containsKey(multimodalInternalClaudeTurnKey),
      isFalse,
    );
    expect(history.single.containsKey('tool_calls'), isFalse);
  });

  group('a reply keeps its tool rounds', () {
    const modelId = 'claude-sonnet-4-6';
    final config = claudeConfig(baseUrl: officialBaseUrl);

    /// The history blocks Claude receives after [reply].
    Future<List<Object?>> sent(
      ChatMessage reply, {
      Map<String, String> artifacts = const {},
    }) async {
      final builder = MessageBuilderService(
        chatService: ChatService(),
        contextProvider: _Context(),
        providerArtifactLookup: (_, kind) => artifacts[kind],
      );
      final body = await captureClaudeRequestBody(
        config: config,
        modelId: modelId,
        messages: builder.buildApiMessages(
          messages: [
            ChatMessage(role: 'user', content: 'hello', conversationId: 'c'),
            reply,
            ChatMessage(
              role: 'user',
              content: 'Continue.',
              conversationId: 'c',
            ),
          ],
          versionSelections: const {},
          currentConversation: null,
          includeToolMessages: true,
          claudeSource: (providerId: config.id, modelId: modelId),
        ),
      );
      final messages = body['messages'] as List;
      expect(messages.first, {'role': 'user', 'content': 'hello'});
      expect(messages.last, {'role': 'user', 'content': 'Continue.'});
      return messages.sublist(1, messages.length - 1);
    }

    ChatMessage reply(
      List<MessagePart> parts, {
      String providerId = 'other-provider',
      String modelId = 'other-model',
    }) => ChatMessage(
      role: 'assistant',
      conversationId: 'c',
      providerId: providerId,
      modelId: modelId,
      parts: parts,
    );

    ToolCallPart call(
      String id,
      String? result, [
      Map<String, dynamic>? metadata,
    ]) => _card(id, id, result, metadata);

    Map<String, dynamic> assistant(String text, String id) => {
      'role': 'assistant',
      'content': [
        {'type': 'text', 'text': text},
        clientCall(id, id),
      ],
    };

    Map<String, dynamic> result(String id, String content) => {
      'role': 'user',
      'content': [
        {'type': 'tool_result', 'tool_use_id': id, 'content': content},
      ],
    };

    for (final source in [
      (providerId: 'other-provider', modelId: modelId),
      (providerId: config.id, modelId: 'claude-opus-4-6'),
    ]) {
      test('recorded by Claude under another source, $source', () async {
        final exchange = await captureClaudeExchange(
          config: config,
          modelId: source.modelId,
          tools: _tools,
          onToolCall: (name, args, {toolCallId}) async => 'saved $toolCallId',
          replies: [
            {
              'content': [
                _thinking,
                {'type': 'text', 'text': 'Reading.'},
                hostedCall('srvtoolu_1', 'https://example.com'),
                hostedResult('srvtoolu_1', 'https://example.com'),
                clientCall('a', 'a'),
              ],
              'stop_reason': 'tool_use',
            },
            {
              'content': [
                {'type': 'text', 'text': 'Now b.'},
                clientCall('b', 'b'),
              ],
              'stop_reason': 'tool_use',
            },
            {
              'content': [_text],
              'stop_reason': 'end_turn',
            },
          ],
        );
        final history = await sent(
          reply(
            StreamChunkHandler.collect(exchange.chunks).parts,
            providerId: source.providerId,
            modelId: source.modelId,
          ),
          artifacts: {
            for (final artifact
                in exchange.chunks.whereType<ProviderArtifact>())
              artifact.kind: artifact.payload,
          },
        );
        // The other source's thinking and hosted blocks are opaque here, so the
        // hosted call replays as an ordinary one.
        final [first, firstResults, ...rest] = history.cast<Map>();
        expect(first['content'], [
          {'type': 'text', 'text': 'Reading.'},
          {
            ...hostedCall('srvtoolu_1', 'https://example.com'),
            'type': 'tool_use',
          },
          clientCall('a', 'a'),
        ]);
        expect((firstResults['content'] as List).map((b) => b['tool_use_id']), [
          'srvtoolu_1',
          'a',
        ]);
        expect(rest, [
          assistant('Now b.', 'b'),
          result('b', 'saved b'),
          {'role': 'assistant', 'content': 'Answer.'},
        ]);
      });
    }

    for (final source in [
      (providerId: 'other-provider', modelId: 'other-model'),
      // The model's chat protocol was switched to Anthropic afterwards.
      (providerId: config.id, modelId: modelId),
    ]) {
      test('recorded over another protocol by $source', () async {
        for (final finished in [true, false]) {
          expect(
            await sent(
              reply(
                [
                  const TextPart('First a.'),
                  call('a', 'found a'),
                  const AssistantRoundEndPart(),
                  const TextPart('Now b.'),
                  call('b', finished ? 'found b' : null),
                  if (finished) ...[
                    const AssistantRoundEndPart(),
                    const TextPart('Done.'),
                  ],
                ],
                providerId: source.providerId,
                modelId: source.modelId,
              ),
            ),
            [
              assistant('First a.', 'a'),
              result('a', 'found a'),
              if (finished) ...[
                assistant('Now b.', 'b'),
                result('b', 'found b'),
                {'role': 'assistant', 'content': 'Done.'},
              ] else
                {'role': 'assistant', 'content': 'Now b.'},
            ],
            reason: 'finished: $finished',
          );
        }
      });
    }

    List<Map<String, dynamic>> response(String text, String id) => [
      _thinking,
      {'type': 'text', 'text': text},
      clientCall(id, id),
    ];

    test('natively up to a call that never finished', () async {
      final first = response('First a.', 'a');
      expect(
        await sent(
          reply(
            [
              const TextPart('First a.'),
              call('a', 'found a'),
              const AssistantRoundEndPart(),
              const TextPart('Now b.'),
              call('b', null),
            ],
            providerId: config.id,
            modelId: modelId,
          ),
          artifacts: {
            claudeTurnArtifactKind: encodeClaudeTurn([
              first,
              response('Now b.', 'b'),
            ]),
          },
        ),
        [
          {'role': 'assistant', 'content': first},
          result('a', 'found a'),
          {'role': 'assistant', 'content': 'Now b.'},
        ],
      );
    });

    test('natively from the responses its own older cards carry', () async {
      final first = response('First a.', 'a');
      final second = response('Now b.', 'b');
      Map<String, dynamic> recorded(List<Object> responses) => {
        'anthropic': {'responses': responses},
      };
      expect(
        await sent(
          reply(
            [
              const TextPart('First a.'),
              call('a', 'found a', recorded([first])),
              const TextPart('Now b.'),
              call('b', 'found b', recorded([first, second])),
              const TextPart('Done.'),
            ],
            providerId: config.id,
            modelId: modelId,
          ),
        ),
        [
          {'role': 'assistant', 'content': first},
          result('a', 'found a'),
          {'role': 'assistant', 'content': second},
          result('b', 'found b'),
          {'role': 'assistant', 'content': 'Done.'},
        ],
      );
    });

    test('without the responses older cards of another source carry', () async {
      Map<String, dynamic> recorded(String id) => {
        'anthropic': {
          'responses': [
            [_thinking, clientCall(id, id)],
          ],
        },
      };
      expect(
        await sent(
          reply([
            const TextPart('First a.'),
            call('a', 'found a', recorded('a')),
            const TextPart('Now b.'),
            call('b', 'found b', recorded('b')),
            const TextPart('Done.'),
          ]),
        ),
        [
          assistant('First a.', 'a'),
          result('a', 'found a'),
          assistant('Now b.', 'b'),
          result('b', 'found b'),
          {'role': 'assistant', 'content': 'Done.'},
        ],
      );
    });
  });
}
