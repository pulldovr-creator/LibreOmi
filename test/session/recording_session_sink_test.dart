// Verifies the Phase 1 storage-first contract at the session seam: the
// sink sees a conversation's PCM before the transcriber sees the chunk
// that produced it, and the finalize hand-off reports end → started →
// finished in order.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:libreomi/audio/audio_source.dart';
import 'package:libreomi/core/clock.dart';
import 'package:libreomi/core/models.dart';
import 'package:libreomi/intelligence/llm_client.dart';
import 'package:libreomi/session/conversation_finalizer.dart';
import 'package:libreomi/session/recording_session.dart';
import 'package:libreomi/transcription/transcriber.dart';

import '../data/test_db.dart';

class _FakeTranscriber implements StreamingTranscriber {
  _FakeTranscriber({required this.onFeed});

  final void Function() onFeed;
  final _segments = StreamController<TranscriptSegment>.broadcast();
  final _errors = StreamController<String>.broadcast();

  @override
  AudioEncoding get acceptedEncoding => AudioEncoding.pcm16;

  @override
  Stream<TranscriptSegment> get segments => _segments.stream;

  @override
  Stream<String> get errors => _errors.stream;

  @override
  Future<void> start() async {}

  @override
  void feed(AudioChunk chunk) => onFeed();

  @override
  Future<void> stop() async {
    await _segments.close();
    await _errors.close();
  }

  Future<void> emit(String text) async {
    _segments.add(
      TranscriptSegment(text: text, speakerId: 0, startTime: 0, endTime: 1),
    );
    await Future<void>.delayed(Duration.zero);
  }
}

class _FakeSource implements AudioSource {
  final _controller = StreamController<AudioChunk>.broadcast();

  @override
  Stream<AudioChunk> start() => _controller.stream;

  @override
  Future<void> stop() async => _controller.close();

  void push(Uint8List bytes) {
    _controller.add(AudioChunk(
      bytes: bytes,
      encoding: AudioEncoding.pcm16,
      at: DateTime(2026, 9, 6),
    ));
  }
}

class _FakeLlmClient implements LlmClient {
  @override
  Future<String> chat(String user, {String? context}) async => '';

  @override
  Future<ConversationInsights> summarize(
    String transcript, {
    DateTime? now,
  }) async =>
      throw UnimplementedError();
}

class _RecordingSink implements ConversationAudioSink {
  final List<String> calls = [];
  final List<Uint8List> audio = [];

  @override
  void captureStarted(String conversationId, DateTime startedAt) =>
      calls.add('started:$conversationId');

  @override
  void captureAudio(String conversationId, Uint8List pcm) {
    calls.add('audio:$conversationId');
    audio.add(pcm);
  }

  @override
  void captureEnded(String conversationId) => calls.add('ended:$conversationId');

  @override
  void captureDiscarded(String conversationId) =>
      calls.add('discarded:$conversationId');

  @override
  void transcriptionStarted(String conversationId) =>
      calls.add('transcribing:$conversationId');

  @override
  void transcriptionFinished(String conversationId) =>
      calls.add('finished:$conversationId');

  @override
  void transcriptionFailed(String conversationId, String error) =>
      calls.add('failed:$conversationId');
}

void main() {
  useFfiDatabaseFactory();

  test('audio reaches the sink before the transcriber, and the finalize '
      'hand-off is reported in order', () async {
    final order = <String>[];
    final sink = _RecordingSink();
    final transcriber = _FakeTranscriber(onFeed: () => order.add('fed'));
    final source = _FakeSource();
    final db = await openTestDb();

    final session = RecordingSession(
      transcriberFactory: ({required bool useOpusEncoding}) async =>
          transcriber,
      finalizer: ConversationFinalizer(
        database: () async => db,
        enqueue: (_) async {},
        scheduleReminder: ({
          required int id,
          required String title,
          required DateTime dueDate,
        }) async {},
      ),
      llmClientFactory: () => _FakeLlmClient(),
      opusDecoderFactory: () async => null,
      audioSink: _OrderSink(sink, order),
      clock: FixedClock(DateTime(2026, 9, 6)),
    );
    addTearDown(session.dispose);

    await session.start(source: source, useOpusEncoding: false);
    final conversationId = session.currentConversation!.id;
    expect(sink.calls, ['started:$conversationId']);

    source.push(Uint8List.fromList([1, 2, 3, 4]));
    await Future<void>.delayed(Duration.zero);
    expect(order, ['stored', 'fed']);
    expect(sink.audio.single, [1, 2, 3, 4]);

    await transcriber.emit('hello');
    await session.saveNow();

    expect(
      sink.calls,
      [
        'started:$conversationId',
        'audio:$conversationId',
        'ended:$conversationId',
        'transcribing:$conversationId',
        // The next conversation opens as part of the same hand-off,
        // before the finalizer's work completes.
        startsWith('started:'),
        'finished:$conversationId',
      ],
    );
  });

  test('stopping with nothing recorded discards the capture', () async {
    final sink = _RecordingSink();
    final transcriber = _FakeTranscriber(onFeed: () {});
    final source = _FakeSource();
    final db = await openTestDb();

    final session = RecordingSession(
      transcriberFactory: ({required bool useOpusEncoding}) async =>
          transcriber,
      finalizer: ConversationFinalizer(
        database: () async => db,
        enqueue: (_) async {},
        scheduleReminder: ({
          required int id,
          required String title,
          required DateTime dueDate,
        }) async {},
      ),
      llmClientFactory: () => _FakeLlmClient(),
      opusDecoderFactory: () async => null,
      audioSink: sink,
      clock: FixedClock(DateTime(2026, 9, 6)),
    );
    addTearDown(session.dispose);

    await session.start(source: source, useOpusEncoding: false);
    final conversationId = session.currentConversation!.id;
    await session.stop();

    expect(
      sink.calls,
      ['started:$conversationId', 'discarded:$conversationId'],
    );
  });
}

/// Wraps [_RecordingSink] and records the store-vs-feed order.
class _OrderSink implements ConversationAudioSink {
  _OrderSink(this._inner, this._order);

  final _RecordingSink _inner;
  final List<String> _order;

  @override
  void captureStarted(String conversationId, DateTime startedAt) =>
      _inner.captureStarted(conversationId, startedAt);

  @override
  void captureAudio(String conversationId, Uint8List pcm) {
    _order.add('stored');
    _inner.captureAudio(conversationId, pcm);
  }

  @override
  void captureEnded(String conversationId) => _inner.captureEnded(conversationId);

  @override
  void captureDiscarded(String conversationId) =>
      _inner.captureDiscarded(conversationId);

  @override
  void transcriptionStarted(String conversationId) =>
      _inner.transcriptionStarted(conversationId);

  @override
  void transcriptionFinished(String conversationId) =>
      _inner.transcriptionFinished(conversationId);

  @override
  void transcriptionFailed(String conversationId, String error) =>
      _inner.transcriptionFailed(conversationId, error);
}
