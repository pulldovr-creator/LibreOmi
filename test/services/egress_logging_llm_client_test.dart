import 'package:flutter_test/flutter_test.dart';
import 'package:libreomi/data/egress_repo.dart';
import 'package:libreomi/intelligence/llm_client.dart';
import 'package:libreomi/services/egress_logging_llm_client.dart';
import 'package:sqflite/sqflite.dart';

import '../data/test_db.dart';

class _InnerClient implements LlmClient {
  final List<String> calls = [];

  @override
  Future<ConversationInsights> summarize(
    String transcript, {
    DateTime? now,
  }) async {
    calls.add('summarize');
    return ConversationInsights(
      title: 'T',
      summary: 'S',
      memories: const [],
      tasks: const [],
    );
  }

  @override
  Future<String> chat(String user, {String? context}) async {
    calls.add('chat');
    return 'reply';
  }
}

void main() {
  useFfiDatabaseFactory();

  late Database db;
  late _InnerClient inner;
  late EgressLoggingLlmClient client;

  setUp(() async {
    db = await openTestDb();
    inner = _InnerClient();
    client = EgressLoggingLlmClient(
      inner: inner,
      egressRepo: () async => EgressRepo(db),
      now: () => DateTime(2026, 9, 1, 10),
    );
  });

  tearDown(() => db.close());

  test('summarize writes the egress row before delegating', () async {
    final insights = await client.summarize('hello transcript');
    expect(insights.title, 'T');
    expect(inner.calls, ['summarize']);

    final rows = await EgressRepo(db).recent();
    expect(rows, hasLength(1));
    expect(rows.single.destination, 'llm');
    expect(rows.single.kind, 'transcript');
    expect(rows.single.byteCount, 'hello transcript'.length);
    expect(rows.single.note, 'summarize');
  });

  test('chat logs the prompt and its context bytes', () async {
    await client.chat('question', context: 'ctx');
    final rows = await EgressRepo(db).recent();
    expect(rows.single.kind, 'prompt');
    expect(rows.single.byteCount, 'question'.length + 'ctx'.length);
  });

  test('a failed log write blocks the send as retryable', () async {
    final broken = EgressLoggingLlmClient(
      inner: inner,
      egressRepo: () async => throw StateError('db gone'),
    );
    await expectLater(
      broken.summarize('transcript'),
      throwsA(isA<LlmRetryableException>()),
    );
    expect(inner.calls, isEmpty);
  });
}
