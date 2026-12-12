import 'dart:io';

import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:share_plus/share_plus.dart';

import '../core/theme.dart';
import '../core/ui.dart';
import '../services/download_manager.dart';
import '../services/link_tools.dart';

enum _QueueFilter { all, active, done, failed }

/// Live view of the download queue — active tasks with progress, finished ones
/// with open / share / retry, and cancel for anything still running.
class QueueScreen extends StatefulWidget {
  const QueueScreen({super.key, required this.manager});
  final DownloadManager manager;

  @override
  State<QueueScreen> createState() => _QueueScreenState();
}

class _QueueScreenState extends State<QueueScreen> {
  DownloadManager get manager => widget.manager;
  _QueueFilter _filter = _QueueFilter.all;

  List<DownloadTask> _visible(List<DownloadTask> tasks) => switch (_filter) {
        _QueueFilter.all => tasks,
        _QueueFilter.active => tasks.where((t) => t.isActive).toList(),
        _QueueFilter.done => tasks.where((t) => t.status == TaskStatus.done).toList(),
        _QueueFilter.failed => tasks
            .where((t) =>
                t.status == TaskStatus.error || t.status == TaskStatus.canceled)
            .toList(),
      };

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      body: DotBackground(
        child: SafeArea(
          child: Column(
            children: [
              NeoHeader(
                title: 'Unduhan',
                actions: [
                  IconSquare(icon: Icons.close, onTap: () => Navigator.of(context).pop()),
                ],
              ),
              Expanded(
                child: ListenableBuilder(
                  listenable: manager,
                  builder: (context, _) {
                    final tasks = _visible(manager.tasks);
                    if (manager.tasks.isEmpty) return _empty(dark);
                    return ListView(
                      padding: const EdgeInsets.fromLTRB(16, 20, 16, 40),
                      children: [
                        _summary(dark),
                        const SizedBox(height: 10),
                        _filters(dark),
                        const SizedBox(height: 14),
                        if (tasks.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 24),
                            child: Center(
                              child: Text('Tidak ada task di filter ini',
                                  style: TextStyle(
                                      fontFamily: 'DMMono',
                                      fontSize: 10.5,
                                      color: dark
                                          ? const Color(0xFFB4B4B8)
                                          : ZavColors.mutedFg)),
                            ),
                          ),
                        for (final task in tasks)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: _taskCard(context, task),
                          ),
                      ],
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _summary(bool dark) {
    final queued = manager.queuedCount;
    final running = manager.runningCount;
    final done = manager.doneCount;
    final failed = manager.failedCount;
    final canceled = manager.canceledCount;
    final known = manager.knownBytes;
    final line = dark ? ZavColors.darkInk : ZavColors.ink;
    var remaining = 0;
    var speed = 0;
    for (final t in manager.tasks) {
      if (t.status != TaskStatus.downloading) continue;
      final p = t.progress;
      if (p == null) continue;
      final left = p.total - p.received;
      if (left > 0) remaining += left;
      if (p.speed > 0) speed += p.speed;
    }
    final eta = speed > 0 && remaining > 0 ? '±${(remaining / speed).ceil()} dtk' : null;
    const action = TextStyle(
        fontFamily: 'DMMono',
        fontSize: 10.5,
        fontWeight: FontWeight.w500,
        color: ZavColors.accent);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              manager.tasks.isEmpty
                  ? 'ANTRIAN KOSONG'
                  : running > 0
                      ? '$running SEDANG JALAN'
                      : (manager.isPaused ? 'ANTRIAN DIJEDA' : 'MENUNGGU'),
              style: TextStyle(
                  fontFamily: 'Anton', fontSize: 16, letterSpacing: 0.5, color: line),
            ),
            const Spacer(),
            Text(
              [
                '$queued antri',
                if (done > 0) '$done selesai',
                if (failed > 0) '$failed gagal',
                if (eta != null) 'sisa $eta',
                if (known > 0) '±${humanBytes(known)}',
              ].join(' · '),
              style: TextStyle(
                  fontFamily: 'DMMono',
                  fontSize: 9.5,
                  color: dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg),
            ),
          ],
        ),
        if (manager.tasks.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 14,
            runSpacing: 6,
            children: [
              if (running > 0)
                GestureDetector(
                  onTap: manager.isPaused ? manager.resumeAll : manager.pauseAll,
                  child: Text(manager.isPaused ? 'LANJUT' : 'JEDA', style: action),
                ),
              if (failed > 0)
                GestureDetector(
                  onTap: manager.retryAllFailed,
                  child: Text('ULANGI GAGAL ($failed)', style: action),
                ),
              if (queued > 0)
                GestureDetector(
                  onTap: manager.cancelQueued,
                  child: Text('BATALKAN ANTRI ($queued)', style: action),
                ),
              if (failed > 0 || canceled > 0)
                GestureDetector(
                  onTap: manager.clearFailed,
                  child: Text(
                      'HAPUS GAGAL ($failed${canceled > 0 ? ' · $canceled batal' : ''})',
                      style: action),
                ),
              if (done > 0)
                GestureDetector(
                  onTap: manager.clearFinished,
                  child: const Text('BERSIHKAN SELESAI', style: action),
                ),
            ],
          ),
        ],
      ],
    );
  }

  /// Filter cepat: semua / aktif / selesai / gagal.
  Widget _filters(bool dark) {
    final items = <(_QueueFilter, String, int)>[
      (_QueueFilter.all, 'Semua', manager.tasks.length),
      (_QueueFilter.active, 'Aktif', manager.activeCount),
      (_QueueFilter.done, 'Selesai', manager.doneCount),
      (_QueueFilter.failed, 'Gagal', manager.failedCount + manager.canceledCount),
    ];
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final (value, label, count) in items) ...[
            GestureDetector(
              onTap: () => setState(() => _filter = value),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                decoration: BoxDecoration(
                  color: _filter == value
                      ? ZavColors.accent
                      : Colors.transparent,
                  border: Border.all(
                      color: _filter == value
                          ? ZavColors.accent
                          : (dark ? ZavColors.darkInk : ZavColors.ink),
                      width: 1.5),
                ),
                child: Text('$label · $count',
                    style: TextStyle(
                        fontFamily: 'DMMono',
                        fontSize: 9.5,
                        fontWeight: FontWeight.w500,
                        color: _filter == value ? Colors.white : null)),
              ),
            ),
            const SizedBox(width: 6),
          ],
        ],
      ),
    );
  }

  /// "12 mnt lagi" / "2 jam lagi" untuk task terjadwal.
  String _countdown(DateTime at) {
    final diff = at.difference(DateTime.now());
    if (diff.isNegative) return 'sebentar';
    if (diff.inMinutes < 1) return '${diff.inSeconds} dtk lagi';
    if (diff.inMinutes < 60) return '${diff.inMinutes} mnt lagi';
    return '${diff.inHours} jam lagi';
  }

  Widget _empty(bool dark) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.download_done_rounded, size: 42, color: ZavColors.accent),
          const SizedBox(height: 12),
          Text('Belum ada unduhan',
              style: TextStyle(
                  fontFamily: 'DMMono',
                  fontSize: 12,
                  color: dark ? const Color(0xFFB4B4B8) : ZavColors.mutedFg)),
        ],
      ),
    );
  }

  Widget _taskCard(BuildContext context, DownloadTask task) {
    final p = task.progress;
    final icon = task.option.isAudio
        ? Icons.music_note
        : task.option.isImage
            ? Icons.image_outlined
            : task.option.isFile
                ? Icons.insert_drive_file_outlined
                : Icons.videocam_outlined;

    final at = task.scheduledAt;
    final countdown = at == null ? '' : _countdown(at);
    final (String label, Color color) = task.isScheduled
        ? (
            'DIJADWALKAN '
                '${at!.hour.toString().padLeft(2, '0')}:'
                '${at.minute.toString().padLeft(2, '0')}'
                '${countdown.isEmpty ? '' : ' · $countdown'}',
            ZavColors.accent
          )
        : switch (task.status) {
            TaskStatus.queued => ('MENUNGGU', ZavColors.mutedFg),
            // "Mengunduh audio" / "Menggabung suara" for a YouTube HD download.
            TaskStatus.downloading =>
              ((task.stage ?? 'Mengunduh').toUpperCase(), ZavColors.accent),
            TaskStatus.done => ('SELESAI', ZavColors.ok),
            TaskStatus.error => ('GAGAL', ZavColors.warn),
            TaskStatus.canceled => ('DIBATALKAN', ZavColors.mutedFg),
          };

    return NeoCard(
      padding: const EdgeInsets.all(12),
      offset: ZavTheme.shadowBtn,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: ZavColors.accent),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(task.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 13, fontWeight: FontWeight.w700, height: 1.3)),
                    const SizedBox(height: 3),
                    Text('${task.result.platform} · ${task.option.label} · $label',
                        style: TextStyle(
                            fontFamily: 'DMMono',
                            fontSize: 10.5,
                            fontWeight: FontWeight.w500,
                            color: color)),
                  ],
                ),
              ),
              if (task.status == TaskStatus.queued) ...[
                GestureDetector(
                  onTap: () => manager.shiftQueued(task.id, earlier: true),
                  behavior: HitTestBehavior.opaque,
                  child: const Padding(
                    padding: EdgeInsets.all(6),
                    child: Icon(Icons.keyboard_arrow_up,
                        size: 20, color: ZavColors.accent),
                  ),
                ),
                GestureDetector(
                  onTap: () => manager.shiftQueued(task.id, earlier: false),
                  behavior: HitTestBehavior.opaque,
                  child: const Padding(
                    padding: EdgeInsets.all(6),
                    child: Icon(Icons.keyboard_arrow_down,
                        size: 20, color: ZavColors.accent),
                  ),
                ),
              ],
              if (task.status == TaskStatus.error)
                NeoButton(label: 'Ulangi', small: true, onTap: () => manager.retry(task.id))
              else if (task.status == TaskStatus.done && task.path != null)
                NeoButton(
                  label: 'Buka',
                  icon: Icons.open_in_new,
                  filled: true,
                  small: true,
                  onTap: () => OpenFilex.open(task.path!),
                )
              else if (task.isActive)
                NeoButton(label: 'Batal', small: true, onTap: () => manager.cancel(task.id)),
            ],
          ),
          if (task.status == TaskStatus.downloading) ...[
            const SizedBox(height: 10),
            LinearProgressIndicator(
              value: p?.fraction,
              minHeight: 8,
              backgroundColor: ZavColors.accent.withValues(alpha: 0.15),
              valueColor: const AlwaysStoppedAnimation(ZavColors.accent),
            ),
            const SizedBox(height: 4),
            Text(
                '${p?.detailLine ?? '0 B'}'
                '${task.stage == null ? '' : ' · ${task.stage}'}',
                style: const TextStyle(fontFamily: 'DMMono', fontSize: 10)),
          ],
          if (task.status == TaskStatus.error && task.error != null) ...[
            const SizedBox(height: 8),
            Text(task.error!,
                style: const TextStyle(
                    fontFamily: 'DMMono', fontSize: 10.5, color: ZavColors.warn, height: 1.4)),
          ],
          if (task.status == TaskStatus.done && task.path != null) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                NeoButton(
                  label: 'Bagikan',
                  icon: Icons.share,
                  small: true,
                  onTap: () => Share.shareXFiles([XFile(task.path!)]),
                ),
                const SizedBox(width: 8),
                NeoButton(
                  label: 'Folder',
                  icon: Icons.folder,
                  small: true,
                  onTap: () => OpenFilex.open(Directory(task.path!).parent.path),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
