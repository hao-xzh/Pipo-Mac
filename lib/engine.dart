import 'dart:async';
import 'dart:convert';
import 'dart:developer' show Timeline;
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:onnxruntime/onnxruntime.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xml/xml.dart';

import 'apple_music.dart';
import 'bridge.dart';
import 'core.dart';

part 'engine/media.dart';
part 'engine/mixtape.dart';
part 'engine/mixtape_layers.dart';
part 'engine/recommendations.dart';
part 'engine/studio.dart';
part 'engine/stems.dart';
part 'engine/studio_edits.dart';
part 'engine/studio_metering.dart';
part 'engine/studio_spectral.dart';

abstract class PlaybackEngine extends Pipo {
  final _player = _SessionPlayer();
  final _sessionClock = ValueNotifier<int>(0);
  final _entries = <_QueueEntry>[];
  final _entryPositions = <_QueueEntry, int>{};
  final _writtenQueueRevisions = <String, int>{};
  List<int>? _restoredQueueIndices;
  List<Track>? _queueSnapshot;
  final _listeners = <StreamSubscription<dynamic>>[];
  final _random = math.Random();
  late final _recommendations = _Recommendations(this);
  late final _studio = _Studio(this);
  late final _takes = _MixtapeTakes(this);
  late final _PlaybackCache _cache;
  late final SharedPreferences _preferences;
  AudioSession? _session;
  _PipoAudioHandler? _media;
  _QueueEntry? _playingEntry;
  _Segment? _activeSegment;
  _MediaInput? _apple;
  Timer? _appleTimer;
  Timer? _idleCheck;
  Timer? _endCheck;
  int? _retriedEntry;
  bool _applePolling = false;
  bool _applePlaying = false;
  bool _initializingSource = false;
  bool _ready = false;
  bool _disposed = false;
  bool _mixing = false;
  bool _intentToPlay = false;
  bool _finished = false;
  Object? _advanceToken;
  bool _resumeAfterInterruption = false;
  bool _started = false;
  bool _staging = false;
  bool? _concurrent;
  bool? _seamless;
  String? _mode;
  String? _renderRequest;
  int _generation = 0;
  int _timelineRevision = 0;
  int? _committedRevision;
  int _nextToken = 0;
  int _selection = 0;
  int _queueRevision = DateTime.now().microsecondsSinceEpoch;
  String _playbackAccount = 'local';
  int _duration = 0;
  int _entryStartPosition = 0;
  int _lastPosition = 0;
  int _heardMs = 0;
  DateTime? _lastObservation;
  Future<void> _platformTail = Future<void>.value();
  Future<void> _saveTail = Future<void>.value();
  Future<void>? _continuation;
  Future<void>? _stageTask;
  bool _stageAgain = false;
  List<_Segment> _segments = [];

  static const _appleMusic = MethodChannel('pipo/apple_music');

  void didStart(Track track);

  String? uncachedPlaybackIssue(Track track) => null;

  void onManualSkip(Track track, double completion) {}

  void onQueueRevision(int revision) {}

  @override
  bool get externalPlayback => false;

  @override
  bool get playingDolby =>
      !externalPlayback &&
      _activeSegment?.entry == _playingEntry &&
      _activeSegment?.bridge == null &&
      _activeSegment?.input.dolby == true;

  @override
  List<Track> get queue => _localQueue;
  List<Track> get _localQueue =>
      _queueSnapshot ??= List.unmodifiable(_entries.map((e) => e.track));
  @override
  int get index => _localIndex;
  int get _localIndex => _entryPositions[_playingEntry] ?? -1;
  @override
  Track? get current => _playingEntry?.track;
  @override
  bool get playing =>
      _intentToPlay &&
      !_finished &&
      (_apple != null
          ? _applePlaying
          : _player.playing &&
                (!Platform.isMacOS ||
                    _player.processingState != ProcessingState.idle));
  @override
  bool get loading =>
      _initializingSource ||
      _idleCheck != null ||
      (_apple == null &&
          _intentToPlay &&
          _player.processingState == ProcessingState.buffering);
  @override
  ValueNotifier<int> get clock => _sessionClock;
  @override
  int get positionMs => _sessionClock.value;
  @override
  int get durationMs => _duration;

  Future<void> initEngine() async {
    if (_ready) return;
    _preferences = await SharedPreferences.getInstance();
    _cache = _PlaybackCache(await getTemporaryDirectory());
    await _cache.open();
    _playbackAccount = _playbackOwner(accounts);
    await _cache.selectAccount(_playbackAccount);
    _recommendations.load(_preferences);
    _session = await AudioSession.instance;
    _media = await AudioService.init(
      builder: () => _PipoAudioHandler(this),
      config: const AudioServiceConfig(
        androidNotificationChannelId: 'app.pipo.playback',
        androidNotificationChannelName: 'Pipo',
      ),
    );
    _listeners.addAll([
      _player.positionStream.listen((_) => _onPlayerEvent()),
      _player.playerStateStream.listen((_) => _onPlayerEvent(publish: true)),
      _player.sequenceStateStream.listen((_) => _onPlayerEvent(publish: true)),
      _player.durationStream.listen((_) => _onPlayerEvent(publish: true)),
      _player.errorStream.listen(_onPlayerError),
      _session!.becomingNoisyEventStream.listen((_) {
        if (_intentToPlay) unawaited(_setPlaying(false));
      }),
      _session!.interruptionEventStream.listen(_onInterruption),
    ]);
    _ready = true;
    addListener(_preferencesChanged);
    _preferencesChanged();
    _restorePlayback();
    _publish(queueChanged: true);
  }

  String get _queueKey =>
      'pipo.playback.${_accountStorageKey(_playbackAccount)}';

  void _restorePlayback() {
    if (_entries.isNotEmpty) return;
    final key = _queueKey;
    final snapshot = _readEngineJson(_preferences.getString('$key.queue'));
    final revision = snapshot['revision'];
    final modern = revision is int && snapshot['tracks'] is List;
    final position = _readEngineJson(_preferences.getString('$key.position'));
    var legacy = modern
        ? <String, dynamic>{}
        : _readEngineJson(_preferences.getString(key));
    if (!modern && legacy.isEmpty && _playbackAccount == 'local') {
      final previous = _readEngineJson(_preferences.getString('pipo.playback'));
      final tracks = previous['queue'];
      if (tracks is List &&
          tracks.every(
            (track) => track is Json && track['provider'] == 'local',
          )) {
        legacy = previous;
      }
    }
    final saved = modern
        ? (position['revision'] == revision ? position : <String, dynamic>{})
        : legacy;
    final savedTracks = modern ? snapshot['tracks'] : legacy['queue'];
    if (savedTracks is List) {
      final restored = savedTracks
          .whereType<Map<String, dynamic>>()
          .map(Track.fromJson)
          .toList();
      final indices = <int>[
        for (final (index, track) in restored.indexed)
          if (AppleMusic.supportsProvider(track.provider)) index,
      ];
      _entries.addAll(indices.map((index) => _newEntry(restored[index])));
      _queueDataChanged(revision: modern ? revision : null);
      if (modern) {
        _writtenQueueRevisions[key] = revision;
        // Keep the stored queue intact until its playable contents change.
        if (indices.length != restored.length) _restoredQueueIndices = indices;
      }
      if (indices.isNotEmpty) {
        final savedIndex = _integer(
          saved['index'],
        ).clamp(0, restored.length - 1);
        final following = indices.indexWhere((index) => index >= savedIndex);
        final at = following < 0 ? indices.length - 1 : following;
        _mixing = saved['mix'] == true;
        _playingEntry = _entries[at];
        _duration = _playingEntry?.track.durationMs ?? 0;
        _setPosition(
          indices[at] == savedIndex ? _integer(saved['positionMs']) : 0,
        );
      }
    }
  }

  Future<void> resetPlaybackForAccount() async {
    if (!_ready || _disposed) return;
    final account = _playbackOwner(accounts);
    if (account == _playbackAccount) return;
    _cancelPlaybackChecks();
    _persistPlayback();
    final owner = ++_generation;
    ++_timelineRevision;
    _cancelRender();
    _continuation = null;
    _advanceToken = null;
    _playingEntry = null;
    _entries.clear();
    _queueDataChanged();
    _mixing = false;
    _finished = false;
    _intentToPlay = false;
    _initializingSource = false;
    _resumeAfterInterruption = false;
    _started = false;
    _lastObservation = null;
    _heardMs = 0;
    _duration = 0;
    _entryStartPosition = 0;
    _setPosition(0);
    _playbackAccount = account;
    final cache = _cache.selectAccount(account);
    _publish(queueChanged: true);
    await _withPlatform(() async {
      if (_valid(owner)) await _stopPlatform();
    });
    await cache;
    await _saveTail;
    if (!_valid(owner)) return;
    _restorePlayback();
    _publish(queueChanged: true);
  }

  void _preferencesChanged() {
    if (!_ready || _disposed) return;
    final concurrent = pref('allowConcurrentPlayback', false);
    if (_concurrent != concurrent) {
      _concurrent = concurrent;
      unawaited(
        _session!.configure(
          const AudioSessionConfiguration.music().copyWith(
            avAudioSessionCategoryOptions: concurrent
                ? AVAudioSessionCategoryOptions.mixWithOthers
                : AVAudioSessionCategoryOptions.none,
          ),
        ),
      );
    }
    final seamless = pref('smartSeamlessPlayback', true);
    final mode = pref('playbackMode', 'PlaylistLoop');
    if (_mode != mode || _seamless != seamless) {
      final shuffle = _mode != null && mode == 'ShufflePlay' && _mode != mode;
      _seamless = seamless;
      _mode = mode;
      if (shuffle && _localIndex >= 0 && !_mixing) {
        final tail = _entries.sublist(_localIndex + 1)..shuffle(_random);
        _entries.replaceRange(_localIndex + 1, _entries.length, tail);
        _queueDataChanged();
        _media?.publishQueue();
      }
      _invalidateStage();
    }
    final cacheMb = pref('cacheMaxMb', 0);
    if (_cache.maxMb != cacheMb) {
      _cache.maxMb = cacheMb;
      _trimCache();
    }
  }

  void _onInterruption(AudioInterruptionEvent event) {
    if (event.begin) {
      _resumeAfterInterruption =
          _intentToPlay && event.type != AudioInterruptionType.unknown;
      if (_intentToPlay) unawaited(_setPlaying(false));
    } else if (_resumeAfterInterruption) {
      _resumeAfterInterruption = false;
      if (event.type != AudioInterruptionType.unknown) {
        unawaited(_setPlaying(true));
      }
    }
  }

  _QueueEntry _newEntry(Track track) => _QueueEntry(++_nextToken, track);

  void _queueDataChanged({int? revision}) {
    _queueSnapshot = null;
    _restoredQueueIndices = null;
    _queueRevision =
        revision ??
        math.max(_queueRevision + 1, DateTime.now().microsecondsSinceEpoch);
    _entryPositions
      ..clear()
      ..addEntries(
        _entries.indexed.map((entry) => MapEntry(entry.$2, entry.$1)),
      );
    onQueueRevision(_queueRevision);
  }

  @override
  Future<void> play(List<Track> tracks, {int start = 0}) =>
      _replaceQueue(tracks, start: start, mix: false);

  @override
  Future<void> mix(List<Track> tracks) =>
      _replaceQueue(tracks, start: 0, mix: true);

  Future<void> _replaceQueue(
    List<Track> tracks, {
    required int start,
    required bool mix,
    bool confirmed = false,
  }) async {
    if (tracks.isEmpty) return;
    final requested = start.clamp(0, tracks.length - 1);
    if (!AppleMusic.supportsProvider(tracks[requested].provider)) return;
    final selection = ++_selection;
    final song = tracks[requested];
    // A protected login can leave its catalogue available offline. Never
    // replace a working queue with a song we already know cannot resolve.
    if (uncachedPlaybackIssue(song) case final message?) {
      final owner = _generation;
      final revision = _queueRevision;
      final hit = await _cache.lookup(song, account: _playbackAccount);
      if (!_valid(owner) ||
          revision != _queueRevision ||
          selection != _selection ||
          externalPlayback) {
        return;
      }
      if (hit == null && uncachedPlaybackIssue(song) != null) {
        report(message);
        return;
      }
    }
    final target = AppleMusic.available
        ? requested
        : tracks
              .take(requested)
              .where((track) => AppleMusic.supportsProvider(track.provider))
              .length;
    _recordListening();
    _mixing = mix;
    _entries
      ..clear()
      ..addAll(
        tracks
            .where((track) => AppleMusic.supportsProvider(track.provider))
            .map(
              (track) => _newEntry(confirmed ? track : _withoutMixtape(track)),
            ),
      );
    final initial = _entries[target];
    if (!mix && _mode == 'ShufflePlay') {
      _entries
        ..removeAt(target)
        ..shuffle(_random)
        ..insert(0, initial);
    }
    _queueDataChanged();
    await _load(
      initial,
      autoplay: true,
      queueChanged: true,
      requireTake: confirmed,
    );
  }

  @override
  Future<void> jump(int index) async {
    if (index < 0 || index >= _entries.length) return;
    _recordListening();
    await _load(_entries[index], autoplay: true);
  }

  @override
  Future<void> toggle() async {
    if (_intentToPlay && !_finished) {
      _resumeAfterInterruption = false;
      await _setPlaying(false);
    } else if (_playingEntry case final entry?) {
      if (_initializingSource) {
        _intentToPlay = true;
        _publish();
      } else if (_finished || (_activeSegment == null && _apple == null)) {
        await _load(
          entry,
          autoplay: true,
          position: _finished ? 0 : positionMs,
        );
      } else {
        await _setPlaying(true);
      }
    } else if (_entries.isNotEmpty) {
      await jump(0);
    }
  }

  @override
  Future<void> next() => _advance(manual: true);

  Future<void> pauseLocal() => _setPlaying(false);

  @override
  Future<void> previous() async {
    if (_playingEntry == null) return;
    if (positionMs - _entryStartPosition >= 3000 || index <= 0) {
      await seek(0);
    } else {
      await jump(index - 1);
    }
  }

  _QueueEntry? _nextEntry({bool manual = false}) {
    final at = _localIndex;
    if (at < 0) return null;
    if (_mode == 'SingleLoop' && !_mixing && !manual) return _playingEntry;
    if (at + 1 < _entries.length) return _entries[at + 1];
    if (!_mixing && (_mode == 'PlaylistLoop' || _mode == 'ShufflePlay')) {
      return _entries.firstOrNull;
    }
    return null;
  }

  Future<void> _advance({required bool manual}) async {
    if (externalPlayback || _advanceToken != null || _playingEntry == null) {
      return;
    }
    final advance = Object();
    _advanceToken = advance;
    final owner = _generation;
    try {
      var next = _nextEntry(manual: manual);
      if (next == null && _mode == 'AiRadio' && !_mixing) {
        await _extendRadio(force: true);
        if (_disposed || owner != _generation) return;
        next = _nextEntry(manual: manual);
      }
      if (next == null) {
        if (!manual) {
          _recordListening(completed: true);
          _intentToPlay = false;
          _finished = true;
          _publish();
        }
        return;
      }
      if (manual &&
          _duration > 0 &&
          _playingEntry != null &&
          next != _playingEntry) {
        onManualSkip(
          _playingEntry!.track,
          (_heardMs / _duration).clamp(0.0, 1.0),
        );
      }
      _recordListening(completed: !manual, skipped: manual);
      await _load(next, autoplay: manual || _intentToPlay);
    } finally {
      if (identical(_advanceToken, advance)) _advanceToken = null;
    }
  }

  @override
  Future<void> seek(int milliseconds) async {
    final entry = _playingEntry;
    if (entry == null) return;
    _cancelEndCheck();
    final target = milliseconds.clamp(0, durationMs > 0 ? durationMs : 1 << 31);
    _lastObservation = null;
    if (_initializingSource) {
      await _load(entry, autoplay: _intentToPlay, position: target);
      return;
    }
    if (_apple != null) {
      await _applyApple('seek', {'positionMs': target});
      return;
    }
    final owner = _generation;
    var reload = false;
    await _withPlatform(() async {
      if (!_valid(owner) || _playingEntry != entry) return;
      final at = _segments.indexWhere(
        (segment) => segment.entry == entry && segment.covers(target),
      );
      if (at < 0 || _finished) {
        reload = true;
        return;
      }
      _player.resetHandoff();
      await _player.seek(
        Duration(milliseconds: _segments[at].itemPosition(target)),
        index: at,
      );
    });
    if (!_valid(owner) || _playingEntry != entry) return;
    if (reload) {
      await _load(
        entry,
        autoplay: _intentToPlay,
        position: target,
        preserveListen: true,
      );
      return;
    }
    _onPlayerEvent();
    _setPosition(target);
    _persistPlayback();
  }

  @override
  void enqueue(List<Track> tracks, {bool next = false}) {
    final supported = AppleMusic.available
        ? tracks
        : tracks
              .where((track) => AppleMusic.supportsProvider(track.provider))
              .toList();
    if (supported.isEmpty) return;
    final start = next && index >= 0 ? index + 1 : _entries.length;
    _entries.insertAll(
      start,
      supported.map((track) => _newEntry(_withoutMixtape(track))),
    );
    _queueChanged();
  }

  @override
  void removeAt(int at) {
    if (at < 0 || at >= _entries.length) return;
    final removed = _entries[at];
    downrank(removed.track);
    final wasCurrent = removed == _playingEntry;
    if (wasCurrent) _recordListening();
    _entries.removeAt(at);
    _queueDataChanged();
    if (wasCurrent && _entries.isNotEmpty) {
      unawaited(
        _load(
          _entries[math.min(at, _entries.length - 1)],
          autoplay: _intentToPlay,
          queueChanged: true,
        ),
      );
    } else if (wasCurrent) {
      unawaited(_stopPlayback());
    } else {
      _queueChanged();
    }
  }

  @override
  void reorder(int oldIndex, int newIndex) {
    if (oldIndex < 0 || oldIndex >= _entries.length) return;
    final target = (oldIndex < newIndex ? newIndex - 1 : newIndex).clamp(
      0,
      _entries.length - 1,
    );
    if (oldIndex == target) return;
    _entries.insert(target, _entries.removeAt(oldIndex));
    _queueChanged();
  }

  @override
  void clearQueue() {
    final active = _playingEntry;
    final removed = _entries
        .where((e) => e != active)
        .map((e) => e.track)
        .toList();
    for (final track in removed) {
      _recommendations.downrank(track);
    }
    if (removed.isNotEmpty) _recommendations.save();
    _entries.retainWhere((e) => e == active);
    _queueChanged();
  }

  List<Track> rankHome(List<Track> candidates) =>
      _recommendations.rank(candidates);

  void downrank(Track track) {
    _recommendations.downrank(track);
    _recommendations.save();
  }

  void undoDownrank(Track track) => _recommendations.undoDownrank(track);

  @override
  Future<void> recommend() async {
    final owner = _generation;
    final tracks = await _recommendations.continuation([
      ?current,
      ...history.take(4),
    ], excluded: _entries.map((entry) => entry.track.key).toSet());
    if (!_valid(owner)) return;
    if (tracks.isEmpty) {
      report('暂时没有可补充的推荐歌曲。');
    } else if (_playingEntry == null) {
      await play(tracks);
    } else {
      enqueue(tracks);
    }
  }

  @override
  Future<Json> studio(Json args) => _studio.run(args);

  @override
  Future<Json> cacheStats() async {
    final stats = await _cache.stats();
    final native = await Bridge.call('audio_cache_stats');
    return {
      'count':
          _integer(stats['count']) +
          (native is Json ? _integer(native['count']) : 0),
      'totalBytes':
          _integer(stats['totalBytes']) +
          (native is Json ? _integer(native['totalBytes']) : 0),
      'maxBytes': _cache.limitBytes,
    };
  }

  @override
  Future<void> clearAudioCache() async {
    await _cache.clear(_cachePins);
    await Bridge.call('audio_cache_clear');
  }

  Future<void> trimAudioCache() {
    _cache.maxMb = pref('cacheMaxMb', 0);
    return _cache.trim(_cachePins);
  }

  void _queueChanged() {
    _queueDataChanged();
    _invalidateStage();
    _persistPlayback();
    _publish(queueChanged: true);
  }

  Future<_MediaInput> _source(Track track, {bool cache = true}) async {
    if (!AppleMusic.supportsProvider(track.provider)) {
      throw StateError('当前音源暂不可用');
    }
    if (_isAppleTrack(track)) return _MediaInput.apple(track);
    final account = _playbackAccount;
    final preferDolby =
        track.provider == 'netease' && pref('dolbyAtmos', false);
    if (cache) {
      final hit = await _cache.lookup(
        track,
        account: account,
        dolby: preferDolby,
      );
      if (hit != null) {
        return _MediaInput(
          track,
          Uri.file(hit.path),
          cacheFile: hit,
          account: account,
          dolby: preferDolby,
        );
      }
    }
    final media = await resolve(track);
    final stream = media.url;
    final uri = stream.startsWith('/')
        ? Uri.file(stream)
        : Uri.tryParse(stream);
    if (uri == null || !{'file', 'https', 'http'}.contains(uri.scheme)) {
      throw StateError('这首歌暂无可播放音源。');
    }
    final cacheTarget = cache
        ? _cache.target(track, uri, account: account, dolby: media.dolby)
        : null;
    // The service may have returned a lossless file in place of Atmos.
    // Use an existing full file only after resolving the actual variant.
    final reuse =
        Platform.isMacOS &&
        cacheTarget != null &&
        media.dolby != preferDolby &&
        await _cache.complete(cacheTarget);
    return _MediaInput(
      track,
      reuse ? Uri.file(cacheTarget.path) : uri,
      cacheFile: cacheTarget,
      account: account,
      dolby: media.dolby,
    );
  }

  Future<void> _load(
    _QueueEntry entry, {
    required bool autoplay,
    int position = 0,
    bool queueChanged = false,
    bool preserveListen = false,
    bool requireTake = false,
    _MediaInput? retryFrom,
  }) async {
    _cancelPlaybackChecks();
    _retriedEntry = retryFrom == null ? null : entry.token;
    final owner = ++_generation;
    ++_timelineRevision;
    _cancelRender();
    _playingEntry = entry;
    _intentToPlay = autoplay;
    _finished = false;
    _initializingSource = true;
    _started = preserveListen && _started;
    _lastObservation = null;
    if (!preserveListen) _heardMs = 0;
    _duration = entry.track.durationMs;
    _entryStartPosition = 0;
    _setPosition(position);
    report(null);
    _publish(queueChanged: queueChanged);
    _MediaInput? attempted;
    try {
      await _withPlatform(() async {
        if (!_valid(owner)) return;
        await _stopPlatform();
      });
      if (!_valid(owner)) return;
      final source = retryFrom == null
          ? await _source(entry.track)
          : await _resumeSource(retryFrom);
      attempted = source;
      if (!_valid(owner)) return;
      final pairRevision = _timelineRevision;
      final selected = source.isApple
          ? <_Segment>[]
          : await _initialParts(
              entry,
              source,
              position: position,
              requireTake: requireTake,
            );
      await _withPlatform(() async {
        if (!_valid(owner)) return;
        if (source.isApple) {
          // ApplicationMusicPlayer requires an initial play to select its item.
          _apple = source;
          await _applyApple('play', {
            'id': entry.track.id,
            'positionMs': position,
          });
          if (!_valid(owner)) return;
          if (!_intentToPlay) await _applyApple('pause');
          _beginApplePolling(owner);
        } else {
          final parts = pairRevision == _timelineRevision
              ? selected
              : [_Segment(entry, source)];
          _segments = parts;
          final at = parts
              .indexWhere(
                (part) => part.entry == entry && part.covers(position),
              )
              .clamp(0, parts.length - 1);
          await _player.setAudioSources(
            parts.map((part) => part.audio).toList(),
            initialIndex: at,
            initialPosition: Duration(
              milliseconds: parts[at].itemPosition(position),
            ),
          );
          if (!_valid(owner)) return;
          _activeSegment = parts[at];
          if (_intentToPlay) _playAudio(owner);
        }
      });
    } catch (error) {
      if (!_valid(owner)) return;
      if (attempted != null &&
          error is PlayerException &&
          (error.index == null ||
              _player.currentIndex == null ||
              error.index == _player.currentIndex) &&
          _mayRecover(entry, attempted)) {
        await _load(
          entry,
          autoplay: _intentToPlay,
          position: position,
          preserveListen: true,
          requireTake: requireTake,
          retryFrom: attempted,
        );
        return;
      }
      _intentToPlay = false;
      _finished = true;
      await _withPlatform(() async {
        if (_valid(owner)) await _stopPlatform();
      });
      if (!_valid(owner)) return;
      report(error is StateError ? error.message : '无法播放这首歌。');
    } finally {
      if (_valid(owner)) {
        _initializingSource = false;
        _onPlayerEvent();
        _publish();
        _persistPlayback();
        _requestStage();
        _trimCache();
      }
    }
  }

  bool _valid(int owner) =>
      !_disposed &&
      owner == _generation &&
      _playbackOwner(accounts) == _playbackAccount;

  Future<void> _withPlatform(Future<void> Function() action) {
    final next = _platformTail.then((_) async {
      _staging = true;
      try {
        await action();
      } finally {
        _staging = false;
      }
    });
    _platformTail = next.then((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  void _playAudio(int owner) {
    unawaited(
      _player.play().catchError((Object error, StackTrace _) {
        if (_valid(owner) && error is! PlayerInterruptedException) {
          _recoverOrStop();
        }
      }),
    );
  }

  Future<void> _setPlaying(bool value) async {
    _intentToPlay = value;
    if (!value) _cancelPlaybackChecks();
    _lastObservation = null;
    if (!_initializingSource) {
      try {
        if (_apple != null) {
          await _applyApple(value ? 'resume' : 'pause');
        } else if (value) {
          _playAudio(_generation);
        } else {
          await _player.pause();
        }
      } catch (_) {
        _playbackFailed();
      }
    }
    _persistPlayback();
    _publish();
  }

  Future<void> _stopPlayback() async {
    _cancelPlaybackChecks();
    final owner = ++_generation;
    ++_timelineRevision;
    _cancelRender();
    _playingEntry = null;
    _intentToPlay = false;
    _finished = false;
    _initializingSource = false;
    _duration = 0;
    _setPosition(0);
    await _withPlatform(() async {
      if (_valid(owner)) await _stopPlatform();
    });
    if (_valid(owner)) {
      _publish(queueChanged: true);
      _persistPlayback();
      _trimCache();
    }
  }

  Future<void> _stopPlatform() async {
    _appleTimer?.cancel();
    if (_apple != null) {
      _apple = null;
      _applePlaying = false;
      try {
        await _appleMusic.invokeMethod<void>('stop');
      } on PlatformException catch (_) {
        // Continue resetting the file player after a MusicKit item expires.
      } on MissingPluginException catch (_) {
        // The previous MusicKit load could fail before creating an item.
      }
    }
    await _player.stop();
    _player.resetHandoff();
    final old = _segments;
    _activeSegment = null;
    _segments = [];
    for (final segment in old) {
      if (segment.bridge case final bridge? when bridge.disposable) {
        await bridge.file.delete().catchError((Object _) => bridge.file);
      }
    }
  }

  void _onPlayerEvent({bool publish = false}) {
    if (_disposed ||
        externalPlayback ||
        _staging ||
        _initializingSource ||
        _apple != null) {
      return;
    }
    // AVQueuePlayer can drop the current item while inserting the next.
    // just_audio keeps its play intent even when there is no source tag.
    // Do not overwrite the last valid position with the idle clock's zero.
    if (Platform.isMacOS &&
        _player.processingState == ProcessingState.idle &&
        _activeSegment != null &&
        _intentToPlay &&
        !_finished) {
      _checkIdle();
      return;
    }
    if (_idleCheck != null) {
      _cancelPlaybackChecks();
      publish = true;
    }
    final segment = _player.sequenceState.currentSource?.tag;
    if (segment is! _Segment || !_segments.contains(segment)) return;
    final leaving = _playingEntry;
    if (segment.bridge case final bridge?
        when bridge.takeId != null &&
            leaving != null &&
            segment.entry != leaving) {
      if (!_publishedTrack(leaving) ||
          _adjacentAfter(leaving) != segment.entry) {
        unawaited(
          _load(
            leaving,
            autoplay: _intentToPlay,
            position: bridge.cut,
            preserveListen: true,
          ),
        );
        return;
      }
    }
    final was = _activeSegment;
    if (segment != was) {
      _cancelEndCheck();
      _activeSegment = segment;
      if (segment.entry != _playingEntry) {
        _retriedEntry = null;
        _recordListening(completed: true);
        _playingEntry = segment.entry;
        _player.beginHandoff();
        _duration = segment.entry.track.durationMs;
        _entryStartPosition = segment.bridge?.incomingStart ?? 0;
        _lastPosition = _entryStartPosition;
        _setPosition(_entryStartPosition);
        _started = false;
        _heardMs = 0;
        _lastObservation = null;
      }
      publish = true;
    }
    final state = _player.processingState;
    final position = _player.position;
    _observe(
      segment.sourcePosition(position.inMilliseconds),
      playingAudio: _player.playing && state == ProcessingState.ready,
    );
    final measured = segment.reportedDuration(_player.duration?.inMilliseconds);
    if (measured > 0 && measured != _duration) {
      _duration = measured;
      publish = true;
    }
    if (segment != was) {
      if (segment.entry != was?.entry) _persistPlayback();
      // Rebuilding AVQueuePlayer precisely as its short fallback clip starts
      // can detach the already prepared next song. Retire both clips together
      // once that song is actually current.
      final keepingTail =
          Platform.isMacOS &&
          segment.fallbackTail &&
          segment.entry == was?.entry &&
          _segments.last.entry == _nextEntry();
      if (!keepingTail) _requestStage();
    }
    if (state == ProcessingState.completed && !_finished) {
      unawaited(_advance(manual: false));
    } else if (Platform.isMacOS) {
      _watchTrackEnd(segment, position);
    }
    if (publish) _publish();
  }

  void _onPlayerError(PlayerException error) {
    if (_staging || _initializingSource || _disposed || _apple != null) return;
    if (error.index != null && error.index != _player.currentIndex) {
      _invalidateStage();
    } else {
      _recoverOrStop();
    }
  }

  void _cancelPlaybackChecks() {
    _cancelEndCheck();
    _idleCheck?.cancel();
    _idleCheck = null;
  }

  void _cancelEndCheck() {
    _endCheck?.cancel();
    _endCheck = null;
  }

  // A stalled Darwin item can stay ready/playing at its exact native end.
  // The distinct position stream then stops, so check just that boundary
  // once. Never use a shorter catalogue duration or an intermediate cut.
  void _watchTrackEnd(_Segment segment, Duration position) {
    final duration = _player.duration;
    if (duration == null ||
        duration <= Duration.zero ||
        position < duration ||
        segment.end != null ||
        segment.bridge != null ||
        !_intentToPlay ||
        _finished ||
        !_player.playing ||
        _player.processingState != ProcessingState.ready) {
      if (_endCheck != null) _cancelEndCheck();
      return;
    }
    if (_endCheck != null) return;
    final owner = _generation;
    _endCheck = Timer(const Duration(milliseconds: 650), () {
      _endCheck = null;
      if (!_valid(owner) ||
          _activeSegment != segment ||
          _playingEntry != segment.entry ||
          _initializingSource ||
          _staging ||
          _finished ||
          externalPlayback ||
          !_intentToPlay ||
          !_player.playing ||
          _player.processingState != ProcessingState.ready ||
          _player.sequenceState.currentSource?.tag != segment ||
          _player.duration != duration ||
          _player.position < duration) {
        return;
      }
      Timeline.instantSync('Pipo.audio.end.recovered');
      unawaited(_advance(manual: false));
    });
  }

  void _checkIdle() {
    if (_idleCheck != null) return;
    final owner = _generation;
    final entry = _playingEntry;
    _idleCheck = Timer(const Duration(milliseconds: 220), () {
      _idleCheck = null;
      if (!_valid(owner) ||
          entry != _playingEntry ||
          !_intentToPlay ||
          _finished ||
          _initializingSource ||
          _apple != null ||
          externalPlayback) {
        return;
      }
      if (_player.processingState != ProcessingState.idle) {
        _onPlayerEvent(publish: true);
      } else if (_staging) {
        _checkIdle();
      } else {
        _recoverOrStop();
      }
    });
    _publish();
  }

  bool _mayRecover(_QueueEntry entry, _MediaInput source) =>
      Platform.isMacOS &&
      !_disposed &&
      !externalPlayback &&
      !_finished &&
      _intentToPlay &&
      _retriedEntry != entry.token &&
      _playingEntry == entry &&
      !_publishedTrack(entry) &&
      !source.isApple &&
      source.cacheFile != null &&
      source.account == _playbackAccount;

  Future<_MediaInput> _resumeSource(_MediaInput previous) async {
    // A failed first request can have finished caching by the time Darwin
    // reports it. Reuse that exact quality, even after a Dolby fallback.
    if (previous.localPath == null) {
      final file = previous.cacheFile!;
      final complete = await _cache.complete(file);
      Timeline.instantSync(
        complete ? 'Pipo.audio.resume.file' : 'Pipo.audio.resume.origin',
      );
      return _MediaInput(
        previous.track,
        complete ? Uri.file(file.path) : previous.uri,
        cacheFile: complete ? file : null,
        account: previous.account,
        dolby: previous.dolby,
      );
    }
    Timeline.instantSync('Pipo.audio.resume.resolve');
    return _source(previous.track, cache: false);
  }

  void _recoverOrStop() {
    if (!Platform.isMacOS) {
      _playbackFailed();
      return;
    }
    if (_disposed || externalPlayback || !_intentToPlay || _finished) return;
    final active = _activeSegment;
    if (active != null &&
        active.bridge == null &&
        _mayRecover(active.entry, active.input)) {
      unawaited(
        _load(
          active.entry,
          autoplay: true,
          position: positionMs,
          preserveListen: true,
          retryFrom: active.input,
        ),
      );
    } else {
      _playbackFailed();
    }
  }

  void _playbackFailed() {
    if (_disposed) return;
    _cancelPlaybackChecks();
    _intentToPlay = false;
    _finished = true;
    unawaited(_player.pause());
    report('播放中断，请重试。');
    _publish();
  }

  Future<void> _applyApple(String method, [Json args = const {}]) async {
    final owner = _generation;
    final state = await _appleMusic.invokeMapMethod<String, dynamic>(
      method,
      args,
    );
    if (_valid(owner) && _apple != null && state != null) {
      _acceptAppleState(state);
    }
  }

  void _beginApplePolling(int owner) {
    _appleTimer = Timer.periodic(const Duration(milliseconds: 240), (_) async {
      if (_applePolling || !_valid(owner) || _apple == null) return;
      _applePolling = true;
      try {
        await _applyApple('state');
      } catch (_) {
        if (_valid(owner)) {
          _appleTimer?.cancel();
          _playbackFailed();
        }
      } finally {
        _applePolling = false;
      }
    });
  }

  void _acceptAppleState(Json state) {
    final duration = _integer(state['durationMs']);
    final flag = state['playing'] == true;
    final wasPlaying = _applePlaying;
    _applePlaying = flag;
    final oldDuration = _duration;
    if (duration > 0) _duration = duration;
    if (externalPlayback) return;
    _observe(
      _integer(state['positionMs']),
      playingAudio: flag && _intentToPlay,
    );
    if (state['completed'] == true && !_finished) {
      unawaited(_advance(manual: false));
    }
    if (oldDuration != _duration || wasPlaying != flag) _publish();
  }

  void _observe(int position, {required bool playingAudio}) {
    final now = DateTime.now();
    final previous = _lastObservation;
    final progress = position - _lastPosition;
    if (playingAudio && previous != null && progress > 0) {
      final elapsed = now.difference(previous).inMilliseconds;
      // A seek or a timeline cut doesn't count as time heard.
      if (elapsed < 2500 && progress < elapsed + 350) {
        _heardMs += math.min(elapsed, progress);
      }
    }
    _lastObservation = playingAudio ? now : null;
    _lastPosition = position;
    _setPosition(position);
    if (current case final track? when playingAudio && !_started) {
      _started = true;
      didStart(track);
      _persistPlayback();
      unawaited(_extendRadio());
    }
    if (playingAudio &&
        previous != null &&
        position ~/ 5000 != (position - progress) ~/ 5000) {
      _persistPlayback();
    }
  }

  void _setPosition(int position) {
    final next = position < 0 ? 0 : position;
    if (_sessionClock.value != next) _sessionClock.value = next;
  }

  void _recordListening({bool completed = false, bool skipped = false}) {
    final track = _playingEntry?.track;
    if (track == null || !_started || _duration <= 0) return;
    final fraction = (_heardMs / _duration).clamp(0.0, 1.0);
    final weight = switch ((completed, skipped)) {
      (true, _) when fraction >= .8 => fraction * 1.15,
      (_, _) when fraction >= .8 => .28,
      (_, true) when _heardMs >= 1500 && fraction < .5 =>
        -1.15 * (1 - fraction),
      _ => 0.0,
    };
    if (weight != 0) _recommendations.record(track, weight);
  }

  void _publish({bool queueChanged = false}) {
    if (_disposed) return;
    if (queueChanged) _media?.publishQueue();
    _media?.publish();
    notifyListeners();
  }

  void _persistPlayback() {
    if (!_ready || _disposed) return;
    final restoredIndices = _restoredQueueIndices;
    final index = _localIndex;
    if (restoredIndices != null && index < 0) return;
    final key = _queueKey;
    final revision = _queueRevision;
    final tracks = _localQueue;
    final position = jsonEncode({
      'revision': revision,
      'index': restoredIndices == null ? index : restoredIndices[index],
      'positionMs': _sessionClock.value,
      'mix': _mixing,
    });
    _saveTail = _saveTail
        .then((_) async {
          if (_writtenQueueRevisions[key] != revision) {
            final snapshot = jsonEncode({
              'revision': revision,
              'tracks': tracks.map((track) => track.toJson()).toList(),
            });
            if (!await _preferences.setString('$key.queue', snapshot)) return;
            _writtenQueueRevisions[key] = revision;
          }
          await _preferences.setString('$key.position', position);
        })
        .catchError((Object _, StackTrace _) {});
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelPlaybackChecks();
    _cancelRender();
    _appleTimer?.cancel();
    for (final listener in _listeners) {
      unawaited(listener.cancel());
    }
    if (_apple != null) unawaited(_appleMusic.invokeMethod<void>('stop'));
    unawaited(_player.dispose());
    _sessionClock.dispose();
    super.dispose();
  }
}
