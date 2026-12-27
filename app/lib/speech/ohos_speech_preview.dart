part of 'speech_out.dart';

/// The existing settings preview uses CompanionSpeaker. OH routes that
/// entry into the same preflight, streaming and physical-owner lane as 朗读.
/// Other encoded voice formats have no matching OH player in this build and
/// fail before any external synthesis request.
class OhosSpeechSpeaker implements CompanionSpeaker {
  OhosSpeechSpeaker(this._resolve, this._audio, this._phone) {
    _phoneEvents = _phone.events.listen(_heardPhone);
  }

  final DeepSeekSpeechResolver _resolve;
  final SpeechAudio _audio;
  final CompanionSpeaker _phone;
  late final StreamSubscription<CompanionVoiceEvent> _phoneEvents;
  _OhosSystemOut? _systemOut;
  bool _systemCall = false;
  bool get systemCall => _systemCall;
  Object? get systemOutput => _systemOut ?? _result;
  String? _systemPreviewId;
  final _events = StreamController<CompanionVoiceEvent>.broadcast();
  CompanionVoiceSettings _settings = const CompanionVoiceSettings();
  _OhosPcmOwner? _preview;
  StreamSubscription<SpeechOutEvent>? _sub;
  Completer<String?>? _result;
  final Queue<(String, String)> _httpQueue = Queue<(String, String)>();
  _OhosHttpWavOut? _httpActive;
  StreamSubscription<SpeechOutEvent>? _httpSub;
  bool _disposed = false;
  int _previews = 0;

  @override
  String? lastError;
  @override
  Stream<CompanionVoiceEvent> get events => _events.stream;
  @override
  Stream<void> get stops => _phone.stops;
  @override
  set settings(CompanionVoiceSettings next) {
    if (next.source != _settings.source) stop();
    _settings = next;
    _phone.settings = next;
  }
  @override
  Future<bool> ready(CompanionVoiceSettings next) async {
    settings = next;
    if (_disposed) return false;
    if (!next.usesDeepSeekSpeech && next.source == CompanionVoiceSource.system) return _phone.ready(next);
    return next.usesDeepSeekSpeech || next.configured;
  }
  @override
  Future<bool> warmPhone() async => !_disposed && await _phone.warmPhone();

  // This provider is used for Companion room speech and for settings previews.
  // DeepSeek and HTTP WAV read-aloud select _OhosDeepSeekOut / _OhosHttpWavOut directly.
  @override
  void speak(String id, String text, {bool flush = false}) {
    if (flush) stop();
    if (_disposed) return;
    if (!_settings.usesDeepSeekSpeech && _settings.source == CompanionVoiceSource.system) {
      _phone.speak(id, text, flush: flush);
      return;
    }
    if (!_settings.usesDeepSeekSpeech) {
      if (!_settings.configured) {
        lastError = 'not-set-up';
        if (!_events.isClosed) _events.add(CompanionVoiceEvent(CompanionVoiceEventType.error, id));
        return;
      }
      _httpQueue.add((id, text));
      if (_httpActive == null) _pumpHttpQueue();
      return;
    }
    lastError = 'unsupported voice format';
    if (!_events.isClosed) _events.add(CompanionVoiceEvent(CompanionVoiceEventType.error, id));
  }

  void _pumpHttpQueue() {
    if (_disposed || _httpActive != null || _httpQueue.isEmpty) return;
    final (id, text) = _httpQueue.removeFirst();
    final out = _httpActive = _OhosHttpWavOut(_settings, _audio);
    lastError = null;
    _httpSub = out.events.listen((event) {
      if (!identical(_httpActive, out)) return;
      switch (event) {
        case SpeechOutStarted():
          if (!_events.isClosed) _events.add(CompanionVoiceEvent(CompanionVoiceEventType.start, id));
        case SpeechOutFailed(:final error):
          lastError = error is CompanionVoiceError ? error.reason : '$error';
          _httpActive = null;
          unawaited(_httpSub?.cancel());
          _httpSub = null;
          if (!_events.isClosed) _events.add(CompanionVoiceEvent(CompanionVoiceEventType.error, id));
          _pumpHttpQueue();
        case SpeechOutDone():
          _httpActive = null;
          unawaited(_httpSub?.cancel());
          _httpSub = null;
          if (!_events.isClosed) {
            _events.add(CompanionVoiceEvent(
              out._completed ? CompanionVoiceEventType.done : CompanionVoiceEventType.stopped,
              id,
            ));
          }
          _pumpHttpQueue();
        case SpeechOutLevel():
          break;
      }
    });
    out..add(text)..finish();
  }

  @override
  Future<String?> preview(CompanionVoiceSettings next, String text) {
    stop();
    settings = next;
    if (_disposed) return Future.value('audio output closed');
    if (!next.usesDeepSeekSpeech && next.source == CompanionVoiceSource.system) return _previewPhone(next, text);
    if (!next.usesDeepSeekSpeech && !next.configured) return Future.value('not-set-up');
    if (text.trim().isEmpty) return Future.value(next.usesDeepSeekSpeech ? 'deepseek rejected' : 'empty reply');
    final result = _result = Completer<String?>();
    final id = 'preview-${++_previews}';
    final _OhosPcmOwner out = _preview = next.usesDeepSeekSpeech
        ? _OhosDeepSeekOut(_resolve, _audio, voice: next.deepseekVoice)
        : _OhosHttpWavOut(next, _audio);
    lastError = null;
    _sub = out.events.listen((event) {
      if (!identical(_preview, out)) return;
      switch (event) {
        case SpeechOutStarted():
          if (!_events.isClosed) _events.add(CompanionVoiceEvent(CompanionVoiceEventType.start, id));
        case SpeechOutFailed(:final error):
          final reason = switch (error) {
            DeepSeekSpeechError() => 'deepseek ${error.failure.name}',
            CompanionVoiceError() => error.reason,
            _ => 'audio output failed',
          };
          lastError = reason;
          _complete(out, reason, CompanionVoiceEvent(CompanionVoiceEventType.error, id));
        case SpeechOutDone():
          // A stopped/evicted preview is not a successful voice sample. Wait
          // for natural playback completion so a late stream failure remains
          // visible through the existing preview Future<String?> contract.
          _complete(out, out._completed ? null : 'cancelled',
            CompanionVoiceEvent(out._completed ? CompanionVoiceEventType.done : CompanionVoiceEventType.stopped, id));
        case SpeechOutLevel():
          break;
      }
    });
    out..add(text)..finish();
    return result.future;
  }


  void _heardPhone(CompanionVoiceEvent event) {
    if (_disposed || _settings.usesDeepSeekSpeech || _settings.source != CompanionVoiceSource.system) return;
    if (event.type == CompanionVoiceEventType.error) lastError = 'no-phone-voice';
    if (!_events.isClosed) _events.add(event);
    if (event.id != _systemPreviewId) return;
    final reason = switch (event.type) {
      CompanionVoiceEventType.done => null,
      CompanionVoiceEventType.stopped => 'cancelled',
      CompanionVoiceEventType.error => 'no-phone-voice',
      _ => 'pending',
    };
    if (reason == 'pending') return;
    _systemPreviewId = null;
    final result = _result;
    _result = null;
    if (result != null && !result.isCompleted) result.complete(reason);
  }

  Future<String?> _previewPhone(CompanionVoiceSettings next, String text) async {
    final result = _result = Completer<String?>();
    final id = _systemPreviewId = 'system-preview-${++_previews}';
    lastError = null;
    final ready = await _phone.ready(next);
    if (!identical(_result, result)) return result.future;
    if (ready) {
      _phone.speak(id, text);
    } else {
      _heardPhone(CompanionVoiceEvent(CompanionVoiceEventType.error, id));
    }
    return result.future;
  }

  void _attachSystemOut(_OhosSystemOut out, {required bool call}) {
    if (_systemOut != null || _systemPreviewId != null || _preview != null || _result != null) stop();
    _systemOut = out;
    _systemCall = call;
  }

  void _complete(_OhosPcmOwner out, String? reason, CompanionVoiceEvent event) {
    if (!identical(_preview, out)) return;
    _preview = null;
    final result = _result;
    _result = null;
    if (result != null && !result.isCompleted) result.complete(reason);
    if (!_events.isClosed) _events.add(event);
    unawaited(_sub?.cancel());
    _sub = null;
  }

  @override
  void stop() {
    final systemOut = _systemOut;
    _systemOut = null;
    _systemCall = false;
    systemOut?._retire();
    _systemPreviewId = null;
    _phone.stop();
    _httpQueue.clear();
    final httpActive = _httpActive;
    _httpActive = null;
    unawaited(_httpSub?.cancel());
    _httpSub = null;
    httpActive?.stop();
    final out = _preview;
    _preview = null;
    final result = _result;
    _result = null;
    if (result != null && !result.isCompleted) result.complete('cancelled');
    unawaited(_sub?.cancel());
    _sub = null;
    out?.stop();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    stop();
    _phone.dispose();
    unawaited(_phoneEvents.cancel());
    unawaited(_events.close());
  }
}

// A system stop cancels the whole OH read-aloud. The shared Android
// SpeakerOut advances on each stopped line, which would otherwise resubmit
// its held sentences after PCM or a new preview has taken playback.
class _OhosSystemOut extends SpeakerOut {
  _OhosSystemOut(super.speaker, {super.onPlaying});

  void _retire() {
    if (_ended) return;
    _open.clear();
    _held.clear();
    onPlaying?.call(false);
    _close(const SpeechOutDone());
  }

  @override
  void _heard(CompanionVoiceEvent event) {
    if (_open.contains(event.id) && event.type == CompanionVoiceEventType.stopped) {
      _retire();
      return;
    }
    super._heard(event);
  }

  @override
  void _close(SpeechOutEvent last) {
    final speaker = _speaker;
    if (speaker is OhosSpeechSpeaker && identical(speaker._systemOut, this)) {
      speaker._systemOut = null;
      speaker._systemCall = false;
    }
    super._close(last);
  }
}

class _OhosUnavailableOut implements SpeechOut {
  final _events = StreamController<SpeechOutEvent>.broadcast();
  bool _ended = false;
  @override
  bool get ended => _ended;
  @override
  bool get canDuck => false;
  @override
  String get heard => '';
  @override
  Stream<SpeechOutEvent> get events => _events.stream;
  @override
  void add(String text) => finish();
  @override
  void finish() => _close(const SpeechOutFailed(DeepSeekSpeechError(DeepSeekSpeechFailure.protocol, 'unsupported voice format')));
  @override
  void stop() => _close(const SpeechOutDone());
  @override
  void duck(bool on) {}
  void _close(SpeechOutEvent event) {
    if (_ended) return;
    _ended = true;
    _events.add(event);
    unawaited(_events.close());
  }
}
