part of 'speech_out.dart';

// One physical dsh/speech stream per engine isolate. The lane survives an
// individual output so its pending global stop also precedes the next open.
final _ohosSpeechLane = _OhosSpeechLane();

abstract interface class _OhosPcmOwner implements SpeechOut {
  SpeechAudio get _audio;
  bool get _openAttempted;
  bool get _completed;
  Completer<void> get _physicalOpenDone;
  void _finish(SpeechOutEvent terminal, {required bool stopNative});
}

class _OhosSpeechLane {
  _OhosPcmOwner? owner;
  Future<void> _retiring = Future.value();

  Future<void> claim(_OhosPcmOwner next) {
    owner?._finish(const SpeechOutDone(), stopNative: true);
    owner = next;
    return _retiring;
  }

  Future<void> release(_OhosPcmOwner previous, {required bool stopNative}) {
    if (!identical(owner, previous)) return Future.value();
    owner = null;
    if (!stopNative || !previous._openAttempted) return _retiring;
    // Issue stop while this owner is still the last submitted native open.
    // Await late open completion too: a new owner cannot pass an old stop.
    final stopped = previous._audio.stopChecked();
    final result = Future.wait<void>([_retiring, stopped, previous._physicalOpenDone.future]);
    // Failure remains observable to the old output. A later open may retry the
    // native retained owner; the native lease decides whether creation is safe.
    _retiring = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result.then<void>((_) {});
  }
}

/// OH uses one active synthesis response and one serial writer. The queued
/// PCM at a write boundary is at most 144000 + 65536 bytes. A response can be
/// arbitrarily long; capacity, cancellation and EOF control its consumption.
class _OhosDeepSeekOut implements _OhosPcmOwner {
  _OhosDeepSeekOut(
    this._resolve,
    this._audio, {
    this.voice = 'stella',
    this.call = false,
    this.levels = false,
    DeepSeekSpeechFailure Function()? gap,
  }) : _gap = gap ?? DeepSeekOut._noCredential {
    _sub = _audio.events.listen(_heard, onDone: () {
      if (!_ended) _finish(const SpeechOutFailed('audio channel closed'), stopNative: true);
    });
  }

  final DeepSeekSpeechResolver _resolve;
  @override
  final SpeechAudio _audio;
  final String voice;
  final bool call, levels;
  final DeepSeekSpeechFailure Function() _gap;
  final String id = 'ds${++_streams}';
  final _chunker = SpeechChunker();
  final _pieces = Queue<String>();
  final _events = StreamController<SpeechOutEvent>.broadcast();
  @override
  final _physicalOpenDone = Completer<void>();
  final _spans = <_Span>[];
  late final StreamSubscription<SpeechAudioEvent> _sub;
  Future<DeepSeekSpeech?>? _speech;
  StreamIterator<Uint8List>? _reader;
  Timer? _capacityTimer;
  Completer<void>? _capacityWake;
  bool _busy = false, _finished = false, _ended = false;
  @override
  bool _openAttempted = false;
  bool _opened = false, _endSent = false;
  @override
  bool _completed = false;
  int _written = 0, _played = 0;
  static const _queueLimit = 144000;
  static const _writeLimit = 65536;

  bool get _current => !_ended && identical(_ohosSpeechLane.owner, this);
  @override
  bool get ended => _ended;
  @override
  Stream<SpeechOutEvent> get events => _events.stream;
  @override
  bool get canDuck => true;

  @override
  void add(String text) {
    if (_finished || _ended) return;
    _chunker.add(text);
    _pieces.addAll(_chunker.take());
    _schedule();
  }

  @override
  void finish() {
    if (_finished || _ended) return;
    _finished = true;
    _pieces.addAll(_chunker.take(final_: true));
    _schedule();
  }

  void _schedule() {
    if (_busy || _ended) return;
    if (_pieces.isEmpty) {
      if (_finished && !_openAttempted) _finish(const SpeechOutDone(), stopNative: false);
      if (!_finished || !_opened || _endSent || _ended) return;
    }
    _busy = true;
    unawaited(_drain());
  }

  Future<bool> _open() async {
    if (_opened) return _current;
    await _ohosSpeechLane.claim(this);
    if (!_current) return false;
    _openAttempted = true;
    unawaited(const DiagnosticsChannel().recordVoiceStage('playback_opening', backend: 'deepseek'));
    bool available;
    try {
      available = await _audio.open(id, call: call, levels: levels);
    } finally {
      if (!_physicalOpenDone.isCompleted) _physicalOpenDone.complete();
    }
    if (!_current) return false;
    if (!available) throw const DeepSeekSpeechError(DeepSeekSpeechFailure.protocol, 'no audio output');
    _opened = true;
    return true;
  }

  Future<bool> _capacity() async {
    while (_current) {
      final queued = await _audio.waiting(id);
      if (!_current) return false;
      if (queued < 0) throw const DeepSeekSpeechError(DeepSeekSpeechFailure.protocol, 'audio output ended');
      if (queued <= _queueLimit) return true;
      final wake = _capacityWake = Completer<void>();
      _capacityTimer = Timer(const Duration(milliseconds: 150), () {
        if (!wake.isCompleted) wake.complete();
      });
      await wake.future;
      _capacityTimer?.cancel();
      _capacityTimer = null;
      if (identical(_capacityWake, wake)) _capacityWake = null;
    }
    return false;
  }

  Future<void> _drain() async {
    try {
      if (!await _open()) return;
      final speech = await (_speech ??= _resolve());
      if (!_current) return;
      if (speech == null) throw DeepSeekSpeechError(_gap());
      while (_pieces.isNotEmpty && _current) {
        final text = _pieces.removeFirst();
        final span = _Span(text, _written);
        _spans.add(span);
        if (!await _capacity()) return;
        if (!_current) return;
        // Only this checked, already-open owner may begin a billable request.
        unawaited(const DiagnosticsChannel().recordVoiceStage('synthesis_requested', backend: 'deepseek'));
        final reader = _reader = StreamIterator<Uint8List>(speech.synthesize(text, voice: voice));
        try {
          while (_current && await reader.moveNext()) {
            if (!_current) return;
            final chunk = reader.current;
            for (var offset = 0; offset < chunk.length; offset += _writeLimit) {
              if (!await _capacity()) return;
              final end = min(offset + _writeLimit, chunk.length);
              final part = Uint8List.sublistView(chunk, offset, end);
              if (!_current) return;
              final queued = await _audio.write(id, part);
              if (!_current) return;
              // The native result is total queued bytes, never an accepted
              // prefix length. Every nonnegative result accepts the whole part.
              if (queued < 0) throw const DeepSeekSpeechError(DeepSeekSpeechFailure.protocol, 'audio output ended');
              _written += part.length;
              span.end = _written;
            }
          }
          if (_current) {
            final bytes = _written - span.start;
            if (bytes == 0 || bytes.isOdd) {
              throw const DeepSeekSpeechError(DeepSeekSpeechFailure.protocol, 'incomplete PCM response');
            }
            span.closed = true;
          }
        } finally {
          await reader.cancel();
          if (identical(_reader, reader)) _reader = null;
        }
      }
      if (_finished && _pieces.isEmpty && _current && !_endSent) {
        _endSent = true;
        await _audio.endChecked(id);
      }
    } catch (error) {
      if (!_ended) _finish(SpeechOutFailed(error), stopNative: true);
    } finally {
      _busy = false;
      if (!_ended && _pieces.isNotEmpty) _schedule();
    }
  }

  @override
  void stop() => _finish(const SpeechOutDone(), stopNative: true);

  void _finish(SpeechOutEvent terminal, {required bool stopNative}) {
    if (_ended) return;
    _ended = true;
    _pieces.clear();
    _capacityTimer?.cancel();
    _capacityTimer = null;
    final wake = _capacityWake;
    if (wake != null && !wake.isCompleted) wake.complete();
    _capacityWake = null;
    // Close this speech owner before cancelling its reader. Closing a bridge
    // aborts only its exchange group; a direct owner owns its HTTP client.
    unawaited(_speech?.then<void>((speech) => speech?.close(), onError: (Object _, StackTrace _) {}));
    unawaited(_reader?.cancel().then<void>((_) {}, onError: (Object _, StackTrace _) {}));
    final retirement = _ohosSpeechLane.release(this, stopNative: stopNative);
    unawaited(retirement.then<void>((_) {
      _publish(terminal);
    }, onError: (Object _, StackTrace _) {
      _publish(const SpeechOutFailed(DeepSeekSpeechError(DeepSeekSpeechFailure.protocol, 'audio stop failed')));
    }));
  }

  void _publish(SpeechOutEvent terminal) {
    if (_events.isClosed) return;
    if (terminal is SpeechOutFailed) {
      unawaited(const DiagnosticsChannel().recordVoiceStage('failed', backend: 'deepseek'));
    }
    _events.add(terminal);
    unawaited(_events.close());
    unawaited(_sub.cancel());
  }

  void _heard(SpeechAudioEvent event) {
    if (!_current) return;
    switch (event) {
      case PlayEvent(id: final which, :final phase) when which == id:
        switch (phase) {
          case PlayPhase.start:
            unawaited(const DiagnosticsChannel().recordVoiceStage('playback_started', backend: 'deepseek'));
            if (!_events.isClosed) _events.add(const SpeechOutStarted());
          case PlayPhase.done:
            _completed = true;
            _played = _written;
            _finish(const SpeechOutDone(), stopNative: false);
          case PlayPhase.stopped:
            _finish(const SpeechOutDone(), stopNative: false);
          case PlayPhase.error:
            _finish(const SpeechOutFailed('playback'), stopNative: true);
        }
      case PlayLevel(id: final which, :final value) when which == id:
        _played += DeepSeekOut._tickBytes;
        if (!_events.isClosed) _events.add(SpeechOutLevel(value));
      default:
        break;
    }
  }

  @override
  void duck(bool on) {
    if (_opened && _current) unawaited(_audio.duck(id, on));
  }

  @override
  String get heard {
    final parts = <String>[];
    for (final span in _spans) {
      final count = span.heardBy(_played);
      if (count > 0) parts.add(span.text.substring(0, count));
      if (count < span.text.length) break;
    }
    return _joined(parts);
  }
}

/// Decodes a RIFF/WAVE payload into 24 kHz mono 16-bit signed PCM matching
/// HarmonyOS's native `OhosPcmStream` renderer contract.
Uint8List _decodeWavTo24kMonoPcm16(Uint8List wav) {
  if (wav.length < 44) throw const CompanionVoiceError('invalid wav header');
  final data = ByteData.sublistView(wav);
  // 'RIFF' and 'WAVE'
  if (data.getUint32(0, Endian.big) != 0x52494646 || data.getUint32(8, Endian.big) != 0x57415645) {
    throw const CompanionVoiceError('invalid wav header');
  }
  int? audioFormat;
  int? channels;
  int? sampleRate;
  int? bitsPerSample;
  int? dataOffset;
  int? dataSize;
  var pos = 12;
  while (pos + 8 <= wav.length) {
    final id = data.getUint32(pos, Endian.big);
    final size = data.getUint32(pos + 4, Endian.little);
    final payloadStart = pos + 8;
    if (payloadStart > wav.length) break;
    final available = wav.length - payloadStart;
    final chunkLen = size > available ? available : size;
    if (id == 0x666D7420 && chunkLen >= 16) {
      // 'fmt '
      audioFormat = data.getUint16(payloadStart, Endian.little);
      channels = data.getUint16(payloadStart + 2, Endian.little);
      sampleRate = data.getUint32(payloadStart + 4, Endian.little);
      bitsPerSample = data.getUint16(payloadStart + 14, Endian.little);
      if (audioFormat == 0xFFFE && chunkLen >= 40) {
        // WAVE_FORMAT_EXTENSIBLE: subFormat first 2 bytes give actual PCM/float tag.
        audioFormat = data.getUint16(payloadStart + 24, Endian.little);
      }
    } else if (id == 0x64617461) {
      // 'data'
      dataOffset = payloadStart;
      dataSize = chunkLen;
      break;
    }
    final step = size + (size.isOdd ? 1 : 0);
    if (step < 0 || payloadStart + step <= pos) break;
    pos = payloadStart + step;
  }
  if (audioFormat == null ||
      channels == null ||
      sampleRate == null ||
      bitsPerSample == null ||
      dataOffset == null ||
      dataSize == null ||
      channels <= 0 ||
      sampleRate <= 0 ||
      dataSize <= 0) {
    throw const CompanionVoiceError('incomplete wav');
  }
  if (audioFormat != 1 && audioFormat != 3) {
    throw CompanionVoiceError('unsupported wav format ($audioFormat)');
  }
  // Zero-copy fast path: already 24 kHz mono PCM16LE (Qwen3-TTS / MiMo / OpenAI WAV).
  if (audioFormat == 1 && channels == 1 && sampleRate == 24000 && bitsPerSample == 16) {
    final evenLen = dataSize & ~1;
    if (evenLen <= 0) throw const CompanionVoiceError('empty wav');
    return Uint8List.sublistView(wav, dataOffset, dataOffset + evenLen);
  }
  final bytesPerSample = bitsPerSample ~/ 8;
  final frameStride = bytesPerSample * channels;
  if (bytesPerSample <= 0 || frameStride <= 0) {
    throw const CompanionVoiceError('unsupported wav bit depth');
  }
  final frameCount = dataSize ~/ frameStride;
  if (frameCount <= 0) throw const CompanionVoiceError('empty wav');

  // Decode & downmix to normalized mono [-1.0, 1.0].
  final mono = Float32List(frameCount);
  for (var f = 0; f < frameCount; f++) {
    var sum = 0.0;
    final base = dataOffset + f * frameStride;
    for (var ch = 0; ch < channels; ch++) {
      final at = base + ch * bytesPerSample;
      double s;
      if (audioFormat == 3 && bitsPerSample == 32) {
        s = data.getFloat32(at, Endian.little);
      } else if (audioFormat == 1 && bitsPerSample == 16) {
        s = data.getInt16(at, Endian.little) / 32768.0;
      } else if (audioFormat == 1 && bitsPerSample == 8) {
        s = (wav[at] - 128) / 128.0;
      } else if (audioFormat == 1 && bitsPerSample == 24) {
        var v = wav[at] | (wav[at + 1] << 8) | (wav[at + 2] << 16);
        if ((v & 0x800000) != 0) v |= ~0xFFFFFF;
        s = v / 8388608.0;
      } else if (audioFormat == 1 && bitsPerSample == 32) {
        s = data.getInt32(at, Endian.little) / 2147483648.0;
      } else {
        throw CompanionVoiceError('unsupported wav depth ($bitsPerSample)');
      }
      sum += s;
    }
    mono[f] = sum / channels;
  }

  // Linear resample to 24 kHz mono PCM16LE.
  const targetRate = 24000;
  final outFrames = sampleRate == targetRate ? frameCount : max(1, (frameCount * targetRate / sampleRate).round());
  final out = Uint8List(outFrames * 2);
  final outView = ByteData.sublistView(out);
  if (sampleRate == targetRate) {
    for (var i = 0; i < outFrames; i++) {
      final sample = (mono[i].clamp(-1.0, 1.0) * 32767.0).round();
      outView.setInt16(i * 2, sample, Endian.little);
    }
  } else {
    final ratio = sampleRate / targetRate;
    for (var i = 0; i < outFrames; i++) {
      final srcPos = i * ratio;
      final idx = srcPos.floor();
      final frac = srcPos - idx;
      final a = mono[idx.clamp(0, frameCount - 1)];
      final b = mono[(idx + 1).clamp(0, frameCount - 1)];
      final v = a + (b - a) * frac;
      final sample = (v.clamp(-1.0, 1.0) * 32767.0).round();
      outView.setInt16(i * 2, sample, Endian.little);
    }
  }
  return out;
}

/// Plays OpenAI-compatible, Custom HTTP, or Preset WAV responses on HarmonyOS
/// through the native 24 kHz PCM16 `dsh/speech` stream. Requests strictly one
/// sentence at a time (fixing single-GPU local TTS concurrency overload #3701)
/// with one retry on transient transport failures.
class _OhosHttpWavOut implements _OhosPcmOwner {
  _OhosHttpWavOut(
    this._settings,
    this._audio, {
    this.call = false,
    this.levels = false,
  }) : _client = http.Client() {
    _sub = _audio.events.listen(_heard, onDone: () {
      if (!_ended) _finish(const SpeechOutFailed('audio channel closed'), stopNative: true);
    });
  }

  final CompanionVoiceSettings _settings;
  @override
  final SpeechAudio _audio;
  final bool call, levels;
  final http.Client _client;
  final String id = 'hw${++_streams}';
  final _chunker = SpeechChunker(first: 10, target: 60, max: 180);
  final _pieces = Queue<String>();
  final _events = StreamController<SpeechOutEvent>.broadcast();
  @override
  final _physicalOpenDone = Completer<void>();
  final _spans = <_Span>[];
  late final StreamSubscription<SpeechAudioEvent> _sub;
  Timer? _capacityTimer;
  Completer<void>? _capacityWake;
  bool _busy = false, _finished = false, _ended = false;
  @override
  bool _openAttempted = false;
  bool _opened = false, _endSent = false;
  @override
  bool _completed = false;
  int _written = 0, _played = 0;
  static const _queueLimit = 144000;
  static const _writeLimit = 65536;

  bool get _current => !_ended && identical(_ohosSpeechLane.owner, this);
  @override
  bool get ended => _ended;
  @override
  Stream<SpeechOutEvent> get events => _events.stream;
  @override
  bool get canDuck => true;

  @override
  void add(String text) {
    if (_finished || _ended) return;
    _chunker.add(text);
    _pieces.addAll(_chunker.take());
    _schedule();
  }

  @override
  void finish() {
    if (_finished || _ended) return;
    _finished = true;
    _pieces.addAll(_chunker.take(final_: true));
    _schedule();
  }

  void _schedule() {
    if (_busy || _ended) return;
    if (_pieces.isEmpty) {
      if (_finished && !_openAttempted) _finish(const SpeechOutDone(), stopNative: false);
      if (!_finished || !_opened || _endSent || _ended) return;
    }
    _busy = true;
    unawaited(_drain());
  }

  Future<bool> _open() async {
    if (_opened) return _current;
    await _ohosSpeechLane.claim(this);
    if (!_current) return false;
    _openAttempted = true;
    unawaited(const DiagnosticsChannel().recordVoiceStage('playback_opening', backend: 'http-wav'));
    bool available;
    try {
      available = await _audio.open(id, rate: 24000, call: call, levels: levels);
    } finally {
      if (!_physicalOpenDone.isCompleted) _physicalOpenDone.complete();
    }
    if (!_current) return false;
    if (!available) throw const CompanionVoiceError('no audio output');
    _opened = true;
    return true;
  }

  Future<bool> _capacity() async {
    while (_current) {
      final queued = await _audio.waiting(id);
      if (!_current) return false;
      if (queued < 0) throw const CompanionVoiceError('audio output ended');
      if (queued <= _queueLimit) return true;
      final wake = _capacityWake = Completer<void>();
      _capacityTimer = Timer(const Duration(milliseconds: 150), () {
        if (!wake.isCompleted) wake.complete();
      });
      await wake.future;
      _capacityTimer?.cancel();
      _capacityTimer = null;
      if (identical(_capacityWake, wake)) _capacityWake = null;
    }
    return false;
  }

  static bool _isRetryable(CompanionVoiceError error) {
    final r = error.reason;
    return r == 'timeout' || r.startsWith('HTTP 5') || r.startsWith('HTTP 429') || r.contains('SocketException');
  }

  Future<CompanionVoiceAudio> _fetchPiece(String text) async {
    try {
      return await fetchCompanionVoice(_settings, text, _client, timeout: const Duration(seconds: 30));
    } on CompanionVoiceError catch (error) {
      if (!_current || !_isRetryable(error)) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 350));
      if (!_current) throw const CompanionVoiceError('cancelled');
      return fetchCompanionVoice(_settings, text, _client, timeout: const Duration(seconds: 30));
    }
  }

  Future<void> _drain() async {
    try {
      if (!_settings.configured) throw const CompanionVoiceError('not-set-up');
      if (!await _open()) return;
      while (_pieces.isNotEmpty && _current) {
        final text = _pieces.removeFirst();
        final span = _Span(text, _written);
        _spans.add(span);
        if (!await _capacity()) return;
        if (!_current) return;
        unawaited(const DiagnosticsChannel().recordVoiceStage('synthesis_requested', backend: 'http-wav'));
        final fetched = await _fetchPiece(text);
        if (!_current) return;
        if (fetched.ext != 'wav') {
          throw CompanionVoiceError('OHOS 暂仅支持 WAV 格式（当前返回 ${fetched.ext}）');
        }
        final pcm = _decodeWavTo24kMonoPcm16(fetched.bytes);
        for (var offset = 0; offset < pcm.length; offset += _writeLimit) {
          if (!await _capacity()) return;
          final end = min(offset + _writeLimit, pcm.length);
          final part = Uint8List.sublistView(pcm, offset, end);
          if (!_current) return;
          final queued = await _audio.write(id, part);
          if (!_current) return;
          if (queued < 0) throw const CompanionVoiceError('audio output ended');
          _written += part.length;
          span.end = _written;
        }
        if (_current) span.closed = true;
      }
      if (_finished && _pieces.isEmpty && _current && !_endSent) {
        _endSent = true;
        await _audio.endChecked(id);
      }
    } catch (error) {
      if (!_ended) _finish(SpeechOutFailed(error), stopNative: true);
    } finally {
      _busy = false;
      if (!_ended && _pieces.isNotEmpty) _schedule();
    }
  }

  @override
  void stop() => _finish(const SpeechOutDone(), stopNative: true);

  @override
  void _finish(SpeechOutEvent terminal, {required bool stopNative}) {
    if (_ended) return;
    _ended = true;
    _pieces.clear();
    _capacityTimer?.cancel();
    _capacityTimer = null;
    final wake = _capacityWake;
    if (wake != null && !wake.isCompleted) wake.complete();
    _capacityWake = null;
    _client.close();
    final retirement = _ohosSpeechLane.release(this, stopNative: stopNative);
    unawaited(retirement.then<void>((_) {
      _publish(terminal);
    }, onError: (Object _, StackTrace _) {
      _publish(const SpeechOutFailed(CompanionVoiceError('audio stop failed')));
    }));
  }

  void _publish(SpeechOutEvent terminal) {
    if (_events.isClosed) return;
    if (terminal is SpeechOutFailed) {
      unawaited(const DiagnosticsChannel().recordVoiceStage('failed', backend: 'http-wav'));
    }
    _events.add(terminal);
    unawaited(_events.close());
    unawaited(_sub.cancel());
  }

  void _heard(SpeechAudioEvent event) {
    if (!_current) return;
    switch (event) {
      case PlayEvent(id: final which, :final phase) when which == id:
        switch (phase) {
          case PlayPhase.start:
            unawaited(const DiagnosticsChannel().recordVoiceStage('playback_started', backend: 'http-wav'));
            if (!_events.isClosed) _events.add(const SpeechOutStarted());
          case PlayPhase.done:
            _completed = true;
            _played = _written;
            _finish(const SpeechOutDone(), stopNative: false);
          case PlayPhase.stopped:
            _finish(const SpeechOutDone(), stopNative: false);
          case PlayPhase.error:
            _finish(const SpeechOutFailed('playback'), stopNative: true);
        }
      case PlayLevel(id: final which, :final value) when which == id:
        _played += DeepSeekOut._tickBytes;
        if (!_events.isClosed) _events.add(SpeechOutLevel(value));
      default:
        break;
    }
  }

  @override
  void duck(bool on) {
    if (_opened && _current) unawaited(_audio.duck(id, on));
  }

  @override
  String get heard {
    final parts = <String>[];
    for (final span in _spans) {
      final count = span.heardBy(_played);
      if (count > 0) parts.add(span.text.substring(0, count));
      if (count < span.text.length) break;
    }
    return _joined(parts);
  }
}
