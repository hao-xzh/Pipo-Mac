part of '../engine.dart';

// Keep the existing Windows player and its event channels. Only the eager
// session needs to arm a transition for the already preloaded next items.
class _WindowsAudioPlatform extends ja.MethodChannelJustAudio {
  @override
  Future<ja.AudioPlayerPlatform> init(ja.InitRequest request) async {
    final player = await super.init(request);
    return request.useLazyPreparation ? player : _WindowsSession(request.id);
  }
}

class _WindowsSession extends ja.MethodChannelAudioPlayer {
  _WindowsSession(super.id);

  // Source IDs cross the native boundary, Dart tags do not. Bind them when
  // serializing both the initial playlist and any later inserts.
  void _bind(ja.AudioSourceMessage message) {
    if (message is ja.ConcatenatingAudioSourceMessage) {
      message.children.forEach(_bind);
    } else if (message is ja.IndexedAudioSourceMessage &&
        message.tag is _Segment) {
      (message.tag as _Segment).windowsSource = (
        player: id,
        source: message.id,
      );
    }
  }

  @override
  Future<ja.LoadResponse> load(ja.LoadRequest request) {
    _bind(request.audioSourceMessage);
    return super.load(request);
  }

  @override
  Future<ja.ConcatenatingInsertAllResponse> concatenatingInsertAll(
    ja.ConcatenatingInsertAllRequest request,
  ) {
    request.children.forEach(_bind);
    return super.concatenatingInsertAll(request);
  }

  static Future<bool> setEnd(
    _Segment active, {
    List<_Segment>? replacement,
  }) async {
    final id = active.windowsSource;
    if (id == null) return false;
    final channel = MethodChannel(
      'com.ryanheise.just_audio.methods.${id.player}',
    );
    final result = await channel.invokeMethod<bool>('pipoSetEnd', {
      'source': id.source,
      if (replacement != null) ...{
        'cutUs': replacement.first.bridge!.cutUs,
        'bridge': replacement.first.windowsSource?.source,
        'tail': replacement.last.windowsSource?.source,
      },
    });
    return result == true;
  }
}

class _WindowsTransition {
  _WindowsTransition(this.active, this.next, this.owner, this.revision);
  final _Segment active, next;
  final int owner, revision;
  bool busy = false;
  int nextCheck = 0;
  int attempts = 0;
  _MediaInput? incoming;
  _RenderedBridge? ready;
}

extension _WindowsSeamless on PlaybackEngine {
  void _scheduleWindowsTransition(_Segment active, _Segment next) {
    if (_seamless != true ||
        _mode == 'SingleLoop' ||
        active.windowsSource == null ||
        active.bridge != null ||
        active.windowsCut != null ||
        active.input.dolby ||
        next.input.dolby ||
        active.entry.track.key == next.entry.track.key ||
        _adjacentAfter(active.entry) != next.entry ||
        _preserveAlbum(active.entry.track, next.entry.track) ||
        _player.speed != 1 ||
        next.entry.track.durationMs < 35000 ||
        _windowsTransition?.active == active) {
      return;
    }
    for (final input in [active.input, next.input]) {
      if (input.localPath == null && input.cacheFile == null) return;
    }
    _windowsTransition = _WindowsTransition(
      active,
      next,
      _generation,
      _timelineRevision,
    );
    _driveWindowsTransition();
  }

  bool _currentPair(_WindowsTransition job) =>
      _windowsTransition == job &&
      _valid(job.owner) &&
      !externalPlayback &&
      job.revision == _timelineRevision &&
      _activeSegment == job.active &&
      _playingEntry == job.active.entry &&
      _nextEntry() == job.next.entry &&
      _player.sequenceState.currentSource?.tag == job.active &&
      !_finished &&
      !_mixing &&
      _seamless == true &&
      _player.speed == 1;

  // Drive retries and the commit window from playback time. A slow cache
  // never occupies the platform queue or blocks staging a different song.
  void _driveWindowsTransition() {
    final job = _windowsTransition;
    if (job == null ||
        job.busy ||
        _staging ||
        !_intentToPlay ||
        !_player.playing ||
        _player.processingState != ProcessingState.ready ||
        !_currentPair(job)) {
      return;
    }
    final remaining = (job.ready?.cut ?? durationMs) - positionMs;
    if (remaining < 4000) {
      _cancelRender();
      return;
    }
    if (job.ready != null) {
      if (remaining > 20000) return;
    } else {
      if (positionMs < job.nextCheck ||
          durationMs < 35000 ||
          remaining < 7200) {
        return;
      }
      job.nextCheck = positionMs + 1500;
    }
    job.busy = true;
    unawaited(_runWindowsTransition(job));
  }

  Future<void> _runWindowsTransition(_WindowsTransition job) async {
    try {
      if (job.ready == null) {
        final outgoing = await _localForSplice(job.active.input);
        if (!_currentPair(job) || outgoing == null) return;
        final incoming = await _localForSplice(job.next.input);
        if (!_currentPair(job)) return;
        if (incoming == null) {
          // Reuse the player's single writer even when it has not
          // requested the following item's first bytes yet.
          final source = job.next.audio;
          if (source is _DesktopCachingSource) source.warm();
          return;
        }
        // The analysis identity includes the exact recording. Playback and
        // error recovery retain the original account across successive seams.
        job.incoming = _MediaInput(
          incoming.track,
          incoming.uri,
          cacheFile: incoming.cacheFile,
          account: job.next.input.account,
        );
        final request = 'pipo-normal-${DateTime.now().microsecondsSinceEpoch}';
        _renderRequest = request;
        try {
          final tracks = await Future.wait([
            _normalTrack(outgoing, durationMs, request, 'a'),
            _normalTrack(incoming, incoming.track.durationMs, request, 'b'),
          ]);
          if (!_currentPair(job)) return;
          final plan = _planNormal(
            tracks.first,
            tracks.last,
            position: positionMs,
            playedFrom: _entryStartPosition,
          );
          if (plan == null) {
            _windowsTransition = null;
            return;
          }
          Timeline.instantSync(
            'Pipo.audio.seam.plan',
            arguments: {
              'structured': plan.structured,
              'cut': plan.cut,
              'cue': plan.cue,
              'overlap': plan.overlap,
            },
          );
          final bridge = await _renderBridge(
            job.active,
            incoming,
            request,
            normal: plan,
            localOutgoing: outgoing,
          );
          if (bridge == null) {
            if (_currentPair(job)) _windowsTransition = null;
            return;
          }
          if (!_currentPair(job)) {
            await bridge.discard();
            return;
          }
          job.ready = bridge;
        } finally {
          if (_renderRequest == request) _renderRequest = null;
        }
      }
      final bridge = job.ready!;
      if (bridge.cut - positionMs > 20000 ||
          !_intentToPlay ||
          _player.processingState != ProcessingState.ready) {
        return;
      }
      job.ready = null;
      await _commitWindowsTransition(job, bridge);
    } catch (error) {
      if (!_currentPair(job)) return;
      Timeline.instantSync(
        'Pipo.audio.seam.skipped',
        arguments: {'reason': error.runtimeType.toString()},
      );
      // Unsupported codecs are permanent. Retry transient file errors only.
      if (error is FileSystemException && ++job.attempts < 3) {
        job.nextCheck = positionMs + 2000 * job.attempts;
      } else {
        _cancelRender();
      }
    } finally {
      job.busy = false;
      _onPlayerEvent();
    }
  }

  Future<_MediaInput?> _localForSplice(_MediaInput input) async {
    final file = input.cacheFile ?? File(input.localPath!);
    if (!await _cache.complete(file)) return null;
    final stat = await file.stat();
    if (stat.size <= 0) return null;
    // Keep variants separate, matching the lyric recording's structure key.
    final variant = input.cacheFile == null
        ? stat.modified.microsecondsSinceEpoch
        : 'cache-${input.dolby}';
    return _MediaInput(
      input.track,
      Uri.file(file.path),
      cacheFile: input.cacheFile,
      account: '${input.account}|${stat.size}|$variant',
    );
  }

  Future<_NormalTrack> _normalTrack(
    _MediaInput input,
    int duration,
    String request,
    String side,
  ) async {
    Future<Json?> structure() async {
      try {
        final result = await Bridge.call('audio_get_structure', {
          ...input.deck(0, gapless: true),
          'requestId': '$request-$side-structure',
          'maxWorkMs': 12000,
        });
        if (result is Json) return result;
      } on BridgeException {
        // Coarse analysis or a short natural fade still works without bars.
      }
      return null;
    }

    // Bound simultaneous full-file decodes to one per track. Unknown lyrics
    // cannot pass the structured planner, but the short fade is still valid.
    final (features, words) = await (
      _audioFeatures(input, '$request-$side'),
      lyrics(input.track)
          .timeout(const Duration(seconds: 3))
          .catchError((Object _) => <String, dynamic>{}),
    ).wait;
    final timing = _mixtapeTimedLyrics(words);
    final needsBars =
        (timing.instrumental || timing.spans.isNotEmpty) &&
        _renderRequest == request &&
        durationMs - positionMs > 12000;
    return _NormalTrack(
      duration: duration,
      features: features,
      structure: needsBars ? await structure() : null,
      vocals: timing.spans,
      instrumental: timing.instrumental,
    );
  }

  Future<void> _commitWindowsTransition(
    _WindowsTransition job,
    _RenderedBridge bridge,
  ) async {
    final active = job.active;
    bool canCommit() =>
        _currentPair(job) &&
        _intentToPlay &&
        _player.processingState == ProcessingState.ready &&
        _segments.firstOrNull == active &&
        bridge.cut - positionMs >= 4000;
    try {
      await _withPlatform(() async {
        if (!canCommit() || _segments.elementAtOrNull(1) != job.next) return;
        final replacement = await _bridgeSegments(
          job.next.entry,
          job.incoming!,
          bridge,
        );
        if (!canCommit()) return;
        // Keep the uncut current item and the original next item recoverable
        // until the native queue confirms both new sources and the real cut.
        await _insertSegments(1, replacement);
        var armed = false;
        try {
          if (canCommit()) {
            armed = await _WindowsSession.setEnd(
              active,
              replacement: replacement,
            );
          }
          if (!armed || !canCommit()) {
            if (armed) await _WindowsSession.setEnd(active);
            return;
          }
          active.windowsCut = bridge.cut;
          _committedRevision = job.revision;
          await _removeSegments(1 + replacement.length, _segments.length);
          Timeline.instantSync('Pipo.audio.seam.committed');
        } finally {
          if (active.windowsCut == null) {
            await _removeSegments(1, 1 + replacement.length);
          }
        }
      });
    } finally {
      if (_windowsTransition == job) _windowsTransition = null;
      if (!_segments.any((part) => part.bridge == bridge)) {
        await bridge.discard();
      }
    }
  }
}
