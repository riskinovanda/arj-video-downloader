import 'dart:async';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new_min/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min/return_code.dart';

/// Lossless stream-copy remuxer/muxer powered by FFmpegKit.
/// Uses executeWithArgumentsAsync so large 1-2 GB MP4 remux operations never
/// block the Flutter UI thread on iOS.
class MediaMuxer {
  String? lastErrorLog;

  Future<bool> _run(List<String> args, String outputPath) async {
    final completer = Completer<bool>();

    await FFmpegKit.executeWithArgumentsAsync(
      args,
      (session) async {
        try {
          final returnCode = await session.getReturnCode();
          if (ReturnCode.isSuccess(returnCode)) {
            final outFile = File(outputPath);
            if (outFile.existsSync() && outFile.lengthSync() > 0) {
              lastErrorLog = null;
              if (!completer.isCompleted) completer.complete(true);
              return;
            }
          }

          try {
            final logs = await session.getLogs();
            final tail = logs
                .map((l) => l.getMessage().trim())
                .where((m) => m.isNotEmpty)
                .toList();
            final slice =
                tail.length > 12 ? tail.sublist(tail.length - 12) : tail;
            lastErrorLog =
                'FFmpeg exit=${returnCode?.getValue()}: ${slice.join(' | ')}';
          } catch (_) {
            lastErrorLog = 'FFmpeg exit=${returnCode?.getValue()}';
          }

          if (!completer.isCompleted) completer.complete(false);
        } catch (e) {
          lastErrorLog = 'FFmpeg callback error: $e';
          if (!completer.isCompleted) completer.complete(false);
        }
      },
    );

    return completer.future;
  }

  /// Remuxes a single container (e.g., concatenated `.ts` or fMP4) into `.mp4`.
  Future<bool> remuxToMp4({
    required String inputPath,
    required String outputPath,
    bool isMpegTs = false,
  }) async {
    if (isMpegTs) {
      final okWithBsf = await _run([
        '-y',
        '-i',
        inputPath,
        '-c',
        'copy',
        '-bsf:a',
        'aac_adtstoasc',
        '-movflags',
        '+faststart',
        outputPath,
      ], outputPath);
      if (okWithBsf) return true;
    }

    return _run([
      '-y',
      '-i',
      inputPath,
      '-c',
      'copy',
      '-movflags',
      '+faststart',
      outputPath,
    ], outputPath);
  }

  /// Muxes separate video and audio files (common in modern HLS & DASH)
  /// into a single `.mp4` without re-encoding.
  Future<bool> muxVideoAndAudio({
    required String videoPath,
    required String audioPath,
    required String outputPath,
    bool isAudioMpegTs = false,
  }) async {
    final primaryArgs = <String>[
      '-y',
      '-i',
      videoPath,
      '-i',
      audioPath,
      '-map',
      '0:v:0',
      '-map',
      '1:a:0',
      '-c',
      'copy',
      if (isAudioMpegTs) ...['-bsf:a', 'aac_adtstoasc'],
      '-shortest',
      '-movflags',
      '+faststart',
      outputPath,
    ];

    if (await _run(primaryArgs, outputPath)) {
      return true;
    }

    return _run([
      '-y',
      '-i',
      videoPath,
      '-i',
      audioPath,
      '-c',
      'copy',
      '-shortest',
      '-movflags',
      '+faststart',
      outputPath,
    ], outputPath);
  }
}
