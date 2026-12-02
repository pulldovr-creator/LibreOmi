/// An [LlmClient] decorator that writes the egress log before every
/// send (Phase 2).
///
/// After this phase, nothing leaves the phone unlogged — and the LLM
/// calls are sends too: a conversation's transcript goes to the model
/// for summarization, and chat prompts go with their context. The
/// decorator wraps the real client wherever one is built, logs
/// (destination, kind, byte count), and only then delegates.
///
/// If the log write fails, the send does not happen: the failure is
/// surfaced as an [LlmRetryableException], so the finalization queue
/// retries the conversation later rather than holding it — the log
/// being briefly unwritable is transient, and quietly sending anyway
/// would break the rule the log exists to keep.
///
/// The egress repo arrives as a provider, mirroring how the rest of
/// the session layer reaches the database: the decorator is built
/// before the database future resolves, and each call opens the repo
/// over the shared instance.
library;

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../core/ids.dart';
import '../data/egress_repo.dart';
import '../intelligence/llm_client.dart';

/// Opens the egress repo over the app's database.
typedef EgressRepoProvider = Future<EgressRepo> Function();

/// Builds an [EgressRepoProvider] over a lazily opened database, the
/// shape every session-layer consumer of a repo already uses.
EgressRepoProvider egressRepoProviderOver(
  Future<Database> Function() database,
) {
  return () async => EgressRepo(await database());
}

class EgressLoggingLlmClient implements LlmClient {
  EgressLoggingLlmClient({
    required LlmClient inner,
    required EgressRepoProvider egressRepo,
    IdGenerator? ids,
    DateTime Function() now = DateTime.now,
  })  : _inner = inner,
        _egressRepo = egressRepo,
        _ids = ids ?? UuidIdGenerator(),
        _now = now;

  final LlmClient _inner;
  final EgressRepoProvider _egressRepo;
  final IdGenerator _ids;
  final DateTime Function() _now;

  @override
  Future<ConversationInsights> summarize(
    String transcript, {
    DateTime? now,
  }) async {
    await _logSend(
      kind: 'transcript',
      byteCount: utf8.encode(transcript).length,
      note: 'summarize',
    );
    return _inner.summarize(transcript, now: now);
  }

  @override
  Future<String> chat(String user, {String? context}) async {
    final bytes = utf8.encode(user).length +
        (context == null ? 0 : utf8.encode(context).length);
    await _logSend(kind: 'prompt', byteCount: bytes, note: 'chat');
    return _inner.chat(user, context: context);
  }

  Future<void> _logSend({
    required String kind,
    required int byteCount,
    required String note,
  }) async {
    try {
      final repo = await _egressRepo();
      await repo.insert(EgressEntry(
        id: _ids.newId(),
        occurredAt: _now(),
        destination: 'llm',
        kind: kind,
        byteCount: byteCount,
        note: note,
      ));
    } catch (e) {
      throw LlmRetryableException('egress log write failed: $e');
    }
  }
}
