part of '../engine.dart';

/// Only inspect the exact recording the player has already opened. In
/// particular, do not resolve a second URL or decode an incomplete .part.
class _LocalLyricRecording implements LyricRecording {
  _LocalLyricRecording(_Segment segment, this.cache, this.owner)
    : input = segment.input,
      progressStream = switch (segment.audio) {
        // ignore: experimental_member_use
        LockCachingAudioSource source => source.downloadProgressStream,
        _ => null,
      };

  final _MediaInput input;
  final _PlaybackCache cache;
  final String owner;
  final Stream<double>? progressStream;
  List<int>? _lastStarts;
  int _lastShift = 0;

  @override
  Stream<int> alignOnsets(List<int> starts) {
    if (listEquals(starts, _lastStarts)) return Stream.value(_lastShift);
    final path = input.cacheFile?.path ?? input.localPath;
    if (path == null || starts.length < 24 || input.track.durationMs > 900000) {
      return const Stream.empty();
    }
    final file = File(path);
    final request = 'lyric-align-${DateTime.now().microsecondsSinceEpoch}';
    final output = StreamController<int>();
    StreamSubscription<double>? progress;
    var analysing = false;
    var cancelled = false;

    Future<void> measure() async {
      try {
        final stat = await file.stat();
        if (cancelled ||
            stat.type != FileSystemEntityType.file ||
            stat.size <= 0) {
          return;
        }
        // The playback cache touches mtime for eviction on every hit. For a
        // user file follow the same identity as the local Mixtape analyser.
        final variant = input.cacheFile == null
            ? stat.modified.microsecondsSinceEpoch
            : 'cache-${input.dolby}';
        // A staged handoff may already carry the variant in input.account.
        final account = '$owner|${stat.size}|$variant';
        analysing = true;
        final facts = await Bridge.call('audio_get_structure', {
          'trackId': _rustTrackId(input.track, account),
          'path': file.path,
          'requestId': request,
          'maxWorkMs': 12000,
        });
        analysing = false;
        if (cancelled || facts is! Json) return;
        final shift = await _measureLyricShift(facts, starts);
        if (!cancelled) {
          _lastStarts = starts;
          _lastShift = shift;
          output.add(shift);
        }
      } on Exception {
        // Missing, unsupported or evicted audio leaves the source timing intact.
      } finally {
        analysing = false;
        unawaited(output.close());
      }
    }

    Future<void> begin() async {
      if (await cache.complete(file)) {
        if (!cancelled) await measure();
        return;
      }
      if (cancelled) return;
      final stream = progressStream;
      if (stream == null) {
        unawaited(output.close());
        return;
      }
      // just_audio announces 100% just before renaming the partial file.
      progress = stream.where((p) => p >= 1).take(1).listen((_) async {
        for (final delay in [80, 250, 750]) {
          await Future<void>.delayed(Duration(milliseconds: delay));
          if (cancelled) return;
          if (await cache.complete(file)) {
            if (!cancelled) await measure();
            return;
          }
        }
        unawaited(output.close());
      }, onError: (Object _) => output.close());
    }

    output.onListen = () => unawaited(begin());
    output.onCancel = () async {
      cancelled = true;
      await progress?.cancel();
      if (analysing) {
        try {
          await Bridge.call('audio_cancel_features', {'requestId': request});
        } on Exception {
          // The native analysis may already have finished.
        }
      }
    };
    return output.stream;
  }
}

// Keep scoring and the decoded onset envelope off the rendering isolate.
Future<int> _measureLyricShift(Json facts, List<int> starts) =>
    Isolate.run(() => _scoreLyricShift(facts, starts));

int _scoreLyricShift(Json facts, List<int> starts) {
  final encoded = facts['vocalOnset'];
  final fps = facts['vocalOnsetFps'];
  final first = facts['firstSoundS'], last = facts['lastSoundS'];
  final peaks = switch (encoded) {
    Uint8List bytes => bytes,
    String value => base64Decode(value),
    _ => null,
  };
  if (peaks == null ||
      peaks.isEmpty ||
      fps is! num ||
      fps <= 0 ||
      first is! num ||
      last is! num ||
      last <= first) {
    return 0;
  }
  final times = starts
      .where((t) => t >= first * 1000 - 200 && t <= last * 1000)
      .toList(growable: false);
  if (times.length < 24 || times.last - times.first < 10000) return 0;

  // Same human-voice band, units (1/32 sigma) and +/-2 frame tolerance as
  // Android LyricAudioAlignment. Require agreement across separate passages.
  final local = Uint8List(peaks.length);
  for (var i = 0; i < peaks.length; i++) {
    var peak = peaks[i];
    for (
      var j = math.max(0, i - 2);
      j <= math.min(peaks.length - 1, i + 2);
      j++
    ) {
      peak = math.max(peak, peaks[j]);
    }
    local[i] = peak;
  }
  final split = times.length ~/ 2;
  double score(int shift, int from, int to) {
    var sum = 0, count = 0;
    for (var i = from; i < to; i++) {
      final frame = ((times[i] + shift) * fps / 1000).round();
      if (frame < 0 || frame >= local.length) continue;
      sum += local[frame];
      count++;
    }
    return count == 0 ? 0 : sum / (32 * count);
  }

  final scores = <int, double>{};
  var best = 0;
  for (var shift = -600; shift <= 600; shift += 10) {
    final value = score(shift, 0, times.length);
    scores[shift] = value;
    if (value > (scores[best] ?? 0)) best = shift;
  }
  final gain = scores[best]!;
  // A rhythmic backing can produce multiple credible peaks. Prefer the
  // published timestamps whenever their accuracy is ambiguous.
  if (best.abs() < 150 || gain - scores[0]! < .25) return 0;
  for (final candidate in scores.entries) {
    if ((candidate.key - best).abs() >= 100 && gain - candidate.value < .08) {
      return 0;
    }
  }
  for (final (from, to) in [(0, split), (split, times.length)]) {
    if (score(best, from, to) - score(0, from, to) < .12) return 0;
  }
  return best;
}
