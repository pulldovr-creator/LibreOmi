/// The egress log page (Phase 1, design principle 2): every send the app
/// has made from this phone, written to the log before the send happened.
///
/// In Phase 1 the pipeline sends nothing — stored recordings are
/// transcribed from files on the device, and the router that will write
/// rows here arrives in Phase 2 — so the expected content of this page
/// today is the empty state, and that emptiness is the point: it is the
/// proof the Privacy screen promises.
library;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../data/db.dart';
import '../data/egress_repo.dart';
import '../l10n/l10n.dart';

class EgressLogPage extends StatefulWidget {
  const EgressLogPage({super.key, this.entriesOverride});

  /// Injected for widget tests so they never touch the database.
  /// Defaults to reading the real `egress_log` table.
  final Future<List<EgressEntry>> Function()? entriesOverride;

  @override
  State<EgressLogPage> createState() => _EgressLogPageState();
}

class _EgressLogPageState extends State<EgressLogPage> {
  late final Future<List<EgressEntry>> _entries =
      widget.entriesOverride?.call() ?? _load();

  Future<List<EgressEntry>> _load() async {
    final db = await AppDatabase.instance();
    return EgressRepo(db).recent();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(l10n.egress_title)),
      body: FutureBuilder<List<EgressEntry>>(
        future: _entries,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          final entries = snapshot.data ?? const [];
          if (entries.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(
                      Icons.shield_outlined,
                      size: 64,
                      color: Colors.grey,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      l10n.egress_emptyTitle,
                      style: const TextStyle(color: Colors.grey, fontSize: 18),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      l10n.egress_emptySubtitle,
                      style: const TextStyle(color: Colors.grey),
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            );
          }
          return ListView.builder(
            itemCount: entries.length,
            itemBuilder: (context, index) {
              final entry = entries[index];
              return ListTile(
                leading: const Icon(Icons.north_east_outlined),
                title: Text('${entry.destination} • ${entry.kind}'),
                subtitle: Text(
                  '${_formatBytes(entry.byteCount)} • '
                  '${DateFormat.yMd(l10n.localeName).add_Hm().format(entry.occurredAt)}'
                  '${entry.note != null ? '\n${entry.note}' : ''}',
                ),
              );
            },
          );
        },
      ),
    );
  }

  /// The same B / KB / MB shape `SyncedAudioFile.sizeFormatted` uses.
  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}
