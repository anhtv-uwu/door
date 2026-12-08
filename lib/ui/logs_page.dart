import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../core/activity_log.dart';
import '../core/hex.dart';
import '../data/lock_repository.dart';
import '../data/lock_service.dart';
import 'app_state.dart';
import 'theme.dart';
import 'widgets.dart';

/// Access timeline for one lock. Raw pages are archived in the
/// encrypted vault and decoded locally whenever their layout is
/// recognized. Some firmware returns sealed log blobs: the maker's
/// own app does not decode those on the phone either — it uploads
/// each blob to its cloud, which is the only decoder, and reads the
/// timeline back from there. OurLock works offline, so for those
/// locks it archives and exports the raw pages (with the lock's
/// reported entry-id ranges) instead of inventing events.
class LogsPage extends StatefulWidget {
  const LogsPage({super.key, required this.app, required this.lockId});
  final AppState app;
  final String lockId;

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  bool _loading = false;
  String _status = 'Not loaded yet.';
  List<StoredRawLogPage> _pages = const [];
  ActivityLogDecodeResult? _result;
  String _filter = 'all';

  AppState get app => widget.app;
  LockRecord? get lock => app.repository.byId(widget.lockId);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  void _decodeStored() {
    final current = lock;
    if (current == null) return;
    _result = decodeActivityLogPages(
      _pages.map((page) => page.data),
      keys: current.keys,
      bleName: current.bleName,
      address: current.address,
    );
  }

  Future<void> _load({bool download = true}) async {
    final current = lock;
    if (current == null || _loading) return;
    setState(() {
      _loading = true;
      _status = download ? 'Loading archived logs…' : 'Reading archive…';
    });

    Object? lastError;
    try {
      _pages = await app.repository.loadRawLogPages(current.id);
      _decodeStored();
      if (mounted && download) {
        setState(() => _status = 'Downloading logs from the lock…');
      }

      if (download) {
        for (var attempt = 0; attempt < 3; attempt++) {
          try {
            final downloaded = await app.locks.readAllLogs(current);
            if (downloaded.isNotEmpty) {
              _pages = await app.repository.appendDownloadedLogPages(
                current.id,
                downloaded.map(
                  (page) => (
                    data: page.data,
                    removeIdStart: page.removeIdStart,
                    removeIdEnd: page.removeIdEnd,
                  ),
                ),
              );
              _decodeStored();
            }
            lastError = null;
            break;
          } catch (e) {
            lastError = e;
            if (attempt < 2) {
              await Future<void>.delayed(const Duration(seconds: 1));
            }
          }
        }
      }
    } catch (e) {
      lastError = e;
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
          _status = _statusText(lastError);
        });
      }
    }

    if (lastError != null && _pages.isEmpty && mounted) {
      await showErrorSheet(context, lastError);
    }
  }

  String _statusText(Object? downloadError) {
    final result = _result;
    if (downloadError != null && _pages.isNotEmpty) {
      final (title, _) = describeError(downloadError);
      return 'Could not download new logs ($title). Showing the archive.';
    }
    if (result == null || _pages.isEmpty) {
      return downloadError == null
          ? 'No activity logs have been downloaded yet.'
          : 'Download failed.';
    }
    final bytes = result.diagnostics.byteLength;
    return switch (result.status) {
      ActivityLogDecodeStatus.decoded =>
        'Decoded ${result.events.length} event(s) from '
            '${_pages.length} archived page(s), $bytes bytes.',
      ActivityLogDecodeStatus.decryptedUnparsed =>
        'Decryption succeeded, but the record layout is not '
            'recognized yet.',
      ActivityLogDecodeStatus.unrecognized =>
        'Archived ${_pages.length} sealed log page(s), '
            '$bytes bytes total.',
      ActivityLogDecodeStatus.empty => 'The lock returned no log bytes.',
    };
  }

  Future<void> _pasteHex() async {
    final current = lock;
    if (current == null || _loading) return;
    final text = await promptText(
      context,
      title: 'Inspect log hex',
      hint: 'Paste one raw activity-log page as hex',
      helper:
          'It will be archived in the encrypted vault and decoded '
          'with this lock\'s saved keys.',
      maxLines: 8,
      action: 'Inspect',
      validate: (value) {
        try {
          return hexDecodeLenient(value).isEmpty
              ? 'Paste at least one byte of hex'
              : null;
        } on FormatException {
          return 'Enter valid, even-length hex';
        }
      },
    );
    if (text == null || !mounted) return;

    setState(() => _loading = true);
    try {
      _pages = await app.repository.appendRawLogPages(current.id, [
        hexDecodeLenient(text),
      ], source: 'pasted');
      _decodeStored();
      if (mounted) {
        setState(() => _status = _statusText(null));
        showToast(context, 'Log page archived and inspected', success: true);
      }
    } catch (e) {
      if (mounted) await showErrorSheet(context, e);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _clearArchive() async {
    final current = lock;
    if (current == null || _pages.isEmpty || _loading) return;
    final ok = await confirmDialog(
      context,
      title: 'Clear archived raw logs?',
      message:
          'This deletes downloaded raw log pages from this device\'s '
          'encrypted vault. It does not change the physical lock.',
      action: 'Clear archive',
      destructive: true,
    );
    if (!ok || !mounted) return;
    await app.repository.clearRawLogPages(current.id);
    if (mounted) {
      setState(() {
        _pages = const [];
        _result = null;
        _status = 'Archive cleared.';
      });
    }
  }

  List<ActivityLogEvent> get _visibleEvents {
    final events = _result?.events ?? const <ActivityLogEvent>[];
    if (_filter == 'all') return events;
    return events.where((e) => e.category == _filter).toList();
  }

  Future<void> _copyCurrent() async {
    final result = _result;
    final String text;
    if (result != null && result.events.isNotEmpty) {
      text = const JsonEncoder.withIndent('  ').convert([
        for (final event in result.events)
          {
            'title': event.title,
            'category': event.category,
            'typeCode': event.typeCode,
            'occurredAt': event.occurredAt?.toIso8601String(),
            'operationId': event.operationId,
            'keyId': event.keyId,
            'fields': event.fields,
          },
      ]);
    } else {
      text = [
        for (var i = 0; i < _pages.length; i++)
          '# Page ${i + 1} (${_pages[i].source}, '
              '${_pages[i].data.length} bytes'
              '${_rangeSuffix(_pages[i])})\n'
              '${_groupHex(_pages[i].data)}\n'
              'base64: ${base64Encode(_pages[i].data)}',
      ].join('\n\n');
    }
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) showToast(context, 'Copied', success: true);
  }

  static String _rangeSuffix(StoredRawLogPage page) {
    final start = page.removeIdStart;
    final end = page.removeIdEnd;
    if (start == null && end == null) return '';
    return ', entries ${start ?? '?'}–${end ?? '?'}';
  }

  static String _groupHex(Uint8List data) {
    final hex = hexEncode(data);
    final out = StringBuffer();
    for (var i = 0; i < hex.length; i += 2) {
      if (i > 0) out.write(i % 64 == 0 ? '\n' : ' ');
      out.write(hex.substring(i, i + 2));
    }
    return out.toString();
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final events = _visibleEvents;
    return ListenableBuilder(
      listenable: app.repository,
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          title: const Text('Activity logs'),
          actions: [
            IconButton(
              tooltip: 'Download latest logs',
              onPressed: _loading ? null : () => _load(),
              icon: const Icon(Icons.refresh),
            ),
            IconButton(
              tooltip: 'Paste log hex',
              onPressed: _loading ? null : _pasteHex,
              icon: const Icon(Icons.content_paste_go_outlined),
            ),
            IconButton(
              tooltip: 'Copy events or raw hex',
              onPressed: _pages.isEmpty ? null : _copyCurrent,
              icon: const Icon(Icons.copy_outlined),
            ),
            IconButton(
              tooltip: 'Clear archived raw logs',
              onPressed: _pages.isEmpty || _loading ? null : _clearArchive,
              icon: const Icon(Icons.delete_outline),
            ),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
          children: [
            Text(
              'Downloads are archived first, then decoded locally. '
              'Some locks return sealed log blobs that only the '
              'maker\'s cloud can decode (its own app uploads the '
              'blob and reads events back from the server). OurLock '
              'has no account and no cloud, so those pages stay '
              'archived below with their entry ranges, ready to '
              'export as hex or Base64.',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 14),
            if (_loading) const LinearProgressIndicator(),
            const SizedBox(height: 10),
            Text(_status, style: Theme.of(context).textTheme.titleSmall),
            if (result != null) ...[
              const SizedBox(height: 12),
              _diagnosticsCard(context, result),
            ],
            if (result != null && result.events.isNotEmpty) ...[
              const SizedBox(height: 18),
              _filterChips(context, result.events),
              const SizedBox(height: 10),
              if (events.isEmpty)
                const Card(
                  child: Padding(
                    padding: EdgeInsets.all(18),
                    child: Text('No events in this category.'),
                  ),
                ),
              for (final (index, event) in events.indexed)
                FadeSlideIn(
                  index: index < 8 ? index : 8,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: _eventCard(context, event),
                  ),
                ),
            ],
            if (_pages.isNotEmpty) ...[
              const SizedBox(height: 18),
              Text(
                'RAW ARCHIVE',
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  letterSpacing: 1.1,
                ),
              ),
              const SizedBox(height: 10),
              for (final (index, page) in _pages.indexed)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _rawPageCard(context, index, page),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _diagnosticsCard(
    BuildContext context,
    ActivityLogDecodeResult result,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final (icon, title, detail) = switch (result.status) {
      ActivityLogDecodeStatus.decoded => (
        Icons.verified_outlined,
        'Decoded locally',
        result.method ?? 'Recognized log format',
      ),
      ActivityLogDecodeStatus.decryptedUnparsed => (
        Icons.lock_open_outlined,
        'Decrypted, layout not recognized yet',
        result.method ?? 'Authenticated plaintext recovered',
      ),
      ActivityLogDecodeStatus.unrecognized => (
        Icons.enhanced_encryption_outlined,
        'Sealed log blob (cloud-decoded format)',
        'This lock stores its history as a sealed blob. The '
            'maker\'s app uploads the blob to its cloud for '
            'decoding; it cannot be opened offline with the keys '
            'on this device. Pages stay archived and exportable '
            'below instead of being guessed.',
      ),
      ActivityLogDecodeStatus.empty => (
        Icons.inbox_outlined,
        'No logs',
        'The lock returned no bytes.',
      ),
    };
    final d = result.diagnostics;
    return Card(
      color: result.isDecoded
          ? scheme.tertiaryContainer
          : scheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    title,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(detail),
            const SizedBox(height: 8),
            Text(
              '${d.byteLength} bytes · entropy '
              '${d.entropyBitsPerByte.toStringAsFixed(2)} bits/byte\n'
              'SHA-256 ${d.sha256Hex.substring(0, 16)}…',
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _filterChips(BuildContext context, List<ActivityLogEvent> events) {
    final categories = <String>{
      'all',
      for (final event in events) event.category,
    }.toList()..sort();
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final category in categories) ...[
            ChoiceChip(
              label: Text(category == 'all' ? 'All' : _capitalize(category)),
              selected: _filter == category,
              onSelected: (_) => setState(() => _filter = category),
            ),
            const SizedBox(width: 8),
          ],
        ],
      ),
    );
  }

  Widget _eventCard(BuildContext context, ActivityLogEvent event) {
    final scheme = Theme.of(context).colorScheme;
    final when = event.occurredAt == null
        ? 'Time not present in record'
        : DateFormat('dd/MM/yyyy HH:mm:ss').format(event.occurredAt!);
    final meta = [
      when,
      if (event.typeCode != null) 'type ${event.typeCode}',
      if (event.operationId != null) 'op ${event.operationId}',
      if (event.keyId != null) 'key ${event.keyId}',
    ].join(' · ');
    final content = ListTile(
      leading: CircleAvatar(
        backgroundColor: scheme.primaryContainer,
        child: Icon(_iconFor(event), color: scheme.onPrimaryContainer),
      ),
      title: Text(
        event.title,
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),
      subtitle: Text(meta),
    );
    if (event.fields.isEmpty) return Card(child: content);
    return Card(
      child: ExpansionTile(
        shape: const Border(),
        collapsedShape: const Border(),
        leading: CircleAvatar(
          backgroundColor: scheme.primaryContainer,
          child: Icon(_iconFor(event), color: scheme.onPrimaryContainer),
        ),
        title: Text(
          event.title,
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        subtitle: Text(meta),
        children: [
          for (final entry in event.fields.entries)
            ListTile(
              dense: true,
              title: Text(entry.key),
              subtitle: SelectableText(
                entry.value,
                style: const TextStyle(fontFamily: 'monospace'),
              ),
            ),
        ],
      ),
    );
  }

  Widget _rawPageCard(BuildContext context, int index, StoredRawLogPage page) {
    final stamp = DateFormat(
      'dd/MM/yyyy HH:mm',
    ).format(page.downloadedAt.toLocal());
    return Card(
      child: ExpansionTile(
        shape: const Border(),
        collapsedShape: const Border(),
        leading: const Icon(Icons.data_object_outlined),
        title: Text(
          'Page ${index + 1} · ${page.data.length} bytes'
          '${_rangeSuffix(page)}',
        ),
        subtitle: Text('${page.source} · archived $stamp'),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: SelectableText(
              _groupHex(page.data),
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }

  static IconData _iconFor(ActivityLogEvent event) {
    final title = event.title.toLowerCase();
    if (event.category == 'security') return Icons.warning_amber_outlined;
    if (title.contains('fingerprint')) return Icons.fingerprint;
    if (title.contains('card')) return Icons.contactless_outlined;
    if (title.contains('unlock')) return Icons.lock_open_outlined;
    if (title.contains('lock')) return Icons.lock_outline;
    if (event.category == 'settings') return Icons.settings_outlined;
    return Icons.history;
  }

  static String _capitalize(String value) =>
      value.isEmpty ? value : '${value[0].toUpperCase()}${value.substring(1)}';
}
