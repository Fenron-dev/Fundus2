import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' hide RepeatMode;
import 'package:fundus_client/fundus_client.dart';
import 'package:fundus_core/fundus_core.dart';
import 'package:fundus_design/fundus_design.dart' show FundusOrigin;

import '../app/fundus_log.dart';
import '../data/work_view.dart';
import 'media_byte_source.dart';
import 'playback_engine.dart';
import 'skippable_segments.dart';
import 'playback_preference.dart';
import 'track_preference.dart';

/// A speech segment stopped intentionally (for example from the lock screen)
/// rather than failing during synthesis or audio output.
final class SpeechPlaybackInterrupted implements Exception {
  const SpeechPlaybackInterrupted();
}

/// The one player.
///
/// Not one for local files and another for a server: the controller is handed
/// a [MediaByteSource] and does not know, or ask, where the bytes come from.
/// Streaming and offline copies join by adding an implementation of that
/// interface, not by growing a second controller.
class PlaybackController extends ChangeNotifier {
  PlaybackController({
    PlaybackEngine? engine,
    this.deviceId = 'device',
    this.deviceName = '',
  }) : _engineOrNull = engine;

  /// How this device plays — speed, skip distances, the sleep timer. Kept by
  /// the scope in the vault's device profile.
  PlaybackPreference get habits => _habits;
  set habits(PlaybackPreference value) {
    final night = value.nightMode != _habits.nightMode;
    _habits = value;
    if (night) unawaited(_engineOrNull?.setNightMode(value.nightMode));
  }

  PlaybackPreference _habits = const PlaybackPreference();
  Future<void> Function(PlaybackPreference value)? onHabitsChanged;

  Timer? _sleepTimer;
  Timer? _sleepTick;
  DateTime? _sleepEndsAt;
  bool _sleepingAtChapterEnd = false;

  /// The languages this device watches in, and the way to store a change.
  ///
  /// Kept by the scope in the vault's device profile rather than here: it is
  /// a setting that must survive a reinstall, and the vault is what survives.
  TrackPreference preference = const TrackPreference();
  Future<void> Function(TrackPreference value)? onPreferenceChanged;

  /// Set once per opened file — mpv reports its tracks more than once.
  /// Ob für diese Datei jemand von Hand gewählt hat.
  ///
  /// Nur eine Wahl von Hand hält die Wunschsprache auf; alles andere darf
  /// nachgezogen werden, sobald mpv mehr Spuren meldet.
  bool _handPicked = false;

  /// Where a track's bytes come from, by the source it belongs to.
  ///
  /// Set by the scope. The controller never asks which machine that is — it
  /// hands a track to [sourceForTrack] and opens whatever address comes back.
  /// Null for a work that lies on this disk, which is what „local" means to
  /// a player.
  FundusStreamProxy? Function(String sourceId)? proxyForSource;

  /// How often a position is written back. The design fixes this per media
  /// type — thirty seconds for audio and video, two minutes for text.
  static const _fallbackSaveInterval = Duration(seconds: 30);

  /// Built on first use. Creating the real engine spins up libmpv, and a
  /// library that is only browsed should not pay for that — nor should a
  /// widget test need it installed.
  PlaybackEngine? _engineOrNull;
  PlaybackEngine get _engine => _engineOrNull ??= _newEngine();

  PlaybackEngine _newEngine() {
    final engine = MediaKitEngine();
    if (_habits.nightMode) unawaited(engine.setNightMode(true));
    return engine;
  }

  final String deviceId;
  String deviceName;

  void updateDeviceName(String value) {
    final name = value.trim();
    if (name.isNotEmpty) deviceName = name;
  }

  final List<StreamSubscription<Object?>> _subscriptions = [];
  Timer? _saveTimer;

  FundusLibrary? _library;
  WorkView? _work;
  List<MediaByteSource> _sources = const [];

  /// Wem die laufende Datei gehört.
  ///
  /// Bei einem Werk ist das für jede Datei dasselbe. Bei einer Liste wechselt
  /// es mitten im Abspielen — und mit ihm das, wohin der Stand geschrieben
  /// wird, welche Kapitel gelten und was in der Leiste steht.
  List<WorkView> _owners = const [];

  /// Der Name der Liste, die läuft, oder null bei einem einzelnen Werk.
  String? _queueName;
  bool _linear = false;
  Timer? _scheduleSwitch;
  void scheduleChannelStart(
    DateTime when,
    Future<void> Function() switchProgramme,
  ) {
    _scheduleSwitch?.cancel();
    if (!_linear || _disposed) return;
    _scheduleSwitch = Timer(when.difference(DateTime.now()), () {
      if (!_disposed && _linear && _playing) unawaited(switchProgramme());
    });
  }

  bool Function(WorkView)? mayPlay;
  bool get isLinear => _linear;

  /// Wo jede einzelne Datei dieses Werks steht — nur dort geführt, wo eine
  /// Datei für sich steht.
  Map<String, ({double position, double? total, DateTime updatedAt})> _perFile =
      const {};
  List<bool> _resume = const [];
  List<LibraryPlaybackChapter> _chapters = const [];
  int _index = 0;

  /// The order the tracks are played in — the indices of [_sources], drawn
  /// once when shuffle is switched on and kept until it is switched off or
  /// the queue starts over. Without a kept order, „previous" cannot say what
  /// was actually played and the same track turns up twice in a row.
  List<int> _order = const [];
  final _random = Random();

  MediaTracks _tracks = const MediaTracks();

  Duration _position = Duration.zero;
  final ValueNotifier<Duration> _positionClock = ValueNotifier(Duration.zero);
  Duration? _duration;
  bool _playing = false;
  bool _playbackRequested = false;
  bool _loadingTrack = false;
  int _pauseEpoch = 0;
  int _loadEpoch = 0;
  bool _disposed = false;
  Completer<void>? _speechCompletion;
  int _speechSessionRevision = 0;
  int? _speechSessionId;
  Future<void> Function()? stopSpeechForSleepTimer;
  Future<void> Function()? resumeSpeechFromMediaControl;

  /// Ob ein Werk außerhalb der App nicht beim Namen genannt werden darf.
  ///
  /// Sperrbildschirm, Benachrichtigung, Bluetooth und Autodisplay zeigen, was
  /// die Mediensitzung meldet — und sie sehen alle, die neben dem Gerät
  /// stehen. Gesetzt vom Schutzmodus; ohne ihn ist nichts privat.
  bool Function(WorkView work)? isPrivateWork;

  /// What a car or a watch may list, and how to start one of it. Set by the
  /// scope, which knows the library; the media session only asks.
  List<WorkView> Function()? browsableWorks;
  Future<void> Function(String workId)? playWorkById;

  /// Sagt der Mediensitzung, dass sich die Antwort von [isPrivateWork]
  /// geändert haben kann, etwa weil der Schutzmodus umgestellt wurde.
  void privacyChanged() {
    if ((_work != null && mayPlay?.call(_work!) == false) ||
        _owners.any((work) => mayPlay?.call(work) == false)) {
      unawaited(close());
    } else {
      notifyListeners();
    }
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  /// Remains true through engine EOF/open gaps, until pause, stop or queue end.
  /// Android must not drop its foreground service/wake lock at every track.
  bool get isPlaybackRequested => _playbackRequested;
  bool get isLoadingTrack => _loadingTrack;
  bool get isPlayingSpeech => _speechCompletion != null;
  bool get isSpeechSessionActive => _speechSessionId != null;
  bool get isSpeechFileLoaded =>
      currentSource?.fileId.startsWith('speech:') ?? false;
  Future<bool> Function()? requestAudioFocus;
  Future<void> Function()? releaseAudioFocus;

  void _endPlaybackRequest() {
    _playbackRequested = false;
    _pauseEpoch++;
    unawaited(_releaseFocus());
  }

  Future<void> _releaseFocus() async {
    try {
      await releaseAudioFocus?.call();
    } on Object catch (error) {
      FundusLog.instance.warn('audio.focus.release', {'error': '$error'});
    }
  }

  Future<void> _play() async {
    if (_disposed) return;
    final epoch = _pauseEpoch;
    bool granted;
    try {
      granted = await requestAudioFocus?.call() ?? true;
    } on Object catch (error) {
      _endPlaybackRequest();
      _failure = 'Die Audio-Sitzung konnte nicht aktiviert werden.';
      FundusLog.instance.warn('audio.focus.failed', {'error': '$error'});
      notifyListeners();
      return;
    }
    if (epoch != _pauseEpoch) {
      await _releaseFocus(); // Paused while focus was requested.
      return;
    }
    if (!granted) {
      _endPlaybackRequest();
      _failure =
          'Kein Audio-Fokus verfügbar. Bitte erneut Play drücken, '
          'wenn die andere Wiedergabe beendet ist.';
      FundusLog.instance.warn('audio.focus.denied');
      notifyListeners();
      return;
    }
    _playbackRequested = true;
    notifyListeners();
    try {
      await _engine.play();
    } on Object {
      _endPlaybackRequest();
      notifyListeners();
      rethrow;
    }
  }

  /// Idempotent: an interruption during loading must not toggle into play.
  Future<void> pause() async {
    _endPlaybackRequest();
    _clearBetweenEpisodes();
    _playing = false;
    notifyListeners();
    await _engineOrNull?.pause();
  }

  double _rate = 1;
  bool _expanded = false;
  bool _chrome = true;
  String? _failure;

  /// Ob die Engine gerade nichts mehr hält.
  ///
  /// Eine Liste, die ausläuft, eine Datei, die abreißt, eine, die nicht
  /// erreichbar war: danach ist geladen nichts mehr. „Abspielen" hieße dann,
  /// auf eine leere Engine zu drücken — und genau das war es, was mitten in
  /// der Musik passierte: Schluss, und weiter ging es nur noch über
  /// „Fortsetzen" auf dem Dashboard.
  bool _ended = false;
  String? _finishedPositionKey;

  /// Wie oft dieselbe abgerissene Stelle schon wieder aufgesetzt wurde, und
  /// wo sie lag. Läuft es danach wieder eine Weile, war es ein einzelner
  /// Aussetzer — dann fängt die Zählung von vorn an, sonst gäbe eine Datei
  /// nach zwei Aussetzern in zwei Stunden auf.
  int _resumeTries = 0;
  Duration _brokeOffAt = Duration.zero;

  WorkView? get work => _work;

  /// A host can recover the same vault while media remains open. Retain the
  /// live reading/playback position, but stop writing to the old DB handle.
  void rebindLibrary(FundusLibrary library) {
    if (_library?.manifest.libraryId == library.manifest.libraryId) {
      _library = library;
    }
  }

  /// Der Name der laufenden Liste, wo eine läuft.
  String? get queueName => _queueName;

  /// Das Werk, zu dem die Datei an [index] gehört — für eine Liste, in der
  /// jede Zeile von woanders kommt.
  WorkView? ownerAt(int index) =>
      index >= 0 && index < _owners.length ? _owners[index] : _work;

  List<MediaByteSource> get sources => _sources;
  List<LibraryPlaybackChapter> get chapters => _chapters;

  /// The chapters inside the file that is playing.
  ///
  /// A podcast is a folder of episodes, so the work's chapter list is a list
  /// of episodes; what is inside one of them is a separate question, and only
  /// worth asking about the file actually running.
  List<LibraryPlaybackChapter> get trackChapters => _trackChapters;
  List<LibraryPlaybackChapter> _trackChapters = const [];

  /// The picture belonging to where we are now, where the file carries one.
  String? get chapterImagePath {
    String? path;
    for (final chapter in _trackChapters) {
      if (chapter.position > _position) break;
      if (chapter.imagePath != null) path = chapter.imagePath;
    }
    return path;
  }

  /// The name of the chapter running now, for the line under the title.
  String? get chapterTitle {
    String? title;
    for (final chapter in _trackChapters) {
      if (chapter.position > _position) break;
      if (chapter.title.isNotEmpty) title = chapter.title;
    }
    return title;
  }

  int get trackIndex => _index;
  MediaByteSource? get currentSource =>
      _index < _sources.length ? _sources[_index] : null;

  Duration get position => _position;
  ValueListenable<Duration> get positionListenable => _positionClock;
  Duration? get duration => _duration;
  bool get isPlaying => _playing;

  /// What the running file offers in the way of languages and subtitles.
  MediaTracks get tracks => _tracks;
  double get rate => _rate;
  bool get hasWork => _work != null;

  /// Whether the full player covers the content column.
  bool get isExpanded => _expanded;

  /// Whether the controls are shown over the picture. A film wants the
  /// screen; the bar is a guest, exactly as in the reader.
  bool get showsChrome => _chrome;

  void toggleChrome() {
    _chrome = !_chrome;
    notifyListeners();
  }

  void showChrome() {
    if (_chrome) return;
    _chrome = true;
    notifyListeners();
  }

  String? get failure => _failure;

  /// True, wenn nichts mehr läuft und der nächste Druck auf „abspielen"
  /// erst wieder öffnen muss.
  bool get hasStopped => _ended;

  /// True for the media types that carry a picture.
  bool get showsVideo => switch (_work?.mediaType?.id) {
    'movie' || 'series' || 'anime' => true,
    _ => false,
  };

  /// The video surface of the running engine, or null when there is nothing
  /// to show — no engine yet, or a media type without a picture.
  Widget? videoSurface() => showsVideo ? _engineOrNull?.videoSurface() : null;

  /// The shape of the picture, once the file has said what it is. A player
  /// that assumes 16:9 letterboxes a 4:3 episode a second time.
  ValueListenable<double?> get videoAspectRatio =>
      _engineOrNull?.videoAspectRatio ?? _noAspect;

  static final ValueNotifier<double?> _noAspect = ValueNotifier(null);

  double get progressFraction {
    final total = _duration;
    if (total == null || total.inMilliseconds <= 0) return 0;
    return (_position.inMilliseconds / total.inMilliseconds).clamp(0, 1);
  }

  /// The frame on screen, or null when there is none to take.
  ///
  /// Only where there is a picture: capturing an audiobook would hand back
  /// the cover, which is not what anyone means by a screenshot.
  Future<Uint8List?> captureFrame() async {
    if (!showsVideo || _engineOrNull == null) return null;
    try {
      return await _engine.screenshot();
    } on Object {
      return null;
    }
  }

  /// A file name for a capture that says where it came from.
  String captureName() {
    final title = _work?.title ?? 'Fundus';
    final at = formatPlaybackTime(_position).replaceAll(':', '-');
    return '${_sanitise(title)}_$at.png';
  }

  static String _sanitise(String value) =>
      value.replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '_');

  /// Picks an audio track, and remembers the *language* it was.
  ///
  /// Remembering the id would remember nothing: it is a position inside one
  /// file, and the next episode may well have German second instead of first.
  Future<void> selectAudioTrack(String id) async {
    _handPicked = true;
    await _engine.selectAudioTrack(id);
    final chosen = _tracks.audio.where((track) => track.id == id).firstOrNull;
    if (chosen?.language case final language?) {
      preference = preference.withAudio(language);
      await onPreferenceChanged?.call(preference);
    }
  }

  Future<void> selectSubtitleTrack(String id) async {
    _handPicked = true;
    await _engine.selectSubtitleTrack(id);
    if (id == 'no') {
      preference = preference.withSubtitle(TrackPreference.off);
    } else {
      final chosen = _tracks.subtitles
          .where((track) => track.id == id)
          .firstOrNull;
      if (chosen?.language case final language?) {
        preference = preference.withSubtitle(language);
      }
    }
    await onPreferenceChanged?.call(preference);
  }

  /// Applies the remembered languages to a file that has just reported its
  /// tracks.
  ///
  /// Nur dort, wo die Datei die Sprache wirklich hat: die eigene Wahl der
  /// Datei durch nichts zu ersetzen wäre schlimmer als sie stehen zu lassen.
  ///
  /// Und nicht nur beim ersten Mal. mpv meldet seine Spuren nach und nach —
  /// die erste Meldung trägt oft nur die erste Tonspur. Wer sich darauf
  /// festlegte, hatte entschieden, bevor die deutsche Spur überhaupt gemeldet
  /// war, und der Film lief auf Englisch, obwohl Deutsch dastand. Also wird
  /// bei jeder Meldung erneut geschaut; gewählt wird nur, was noch nicht
  /// gewählt ist, und eine Wahl von Hand hält alles an.
  Future<void> _applyPreference() async {
    if (_handPicked || _tracks.audio.isEmpty) return;
    // Which language ends up playing decides the subtitles, so the audio is
    // settled first and the answer handed on: the rule is about what came
    // out, not about what was asked for.
    var spoken = _tracks.audio
        .where((track) => track.id == _tracks.selectedAudioId)
        .firstOrNull
        ?.language;
    if (preference.audioFor(_tracks.audio) case final track?) {
      spoken = track.language ?? spoken;
      if (track.id != _tracks.selectedAudioId) {
        await _engine.selectAudioTrack(track.id);
      }
    }
    if (preference.subtitleFor(_tracks.subtitles, spokenLanguage: spoken)
        case final track?) {
      if (track.id != _tracks.selectedSubtitleId) {
        await _engine.selectSubtitleTrack(track.id);
      }
    }
  }

  /// States plainly that this work cannot be opened yet.
  ///
  /// Better than handing a comic or an EPUB to libmpv: that plays nothing and
  /// says nothing, which from the outside is a broken button.
  void reject(WorkView work, String message) {
    _work = work;
    _sources = const [];
    _owners = const [];
    _queueName = null;
    _order = const [];
    _chapters = const [];
    _trackChapters = const [];
    _segments = const [];
    _setPosition(Duration.zero);
    _duration = null;
    _expanded = false;
    _failure = message;
    notifyListeners();
  }

  /// Opens a work and starts at its stored position.
  Future<void> open(
    FundusLibrary library,
    WorkView work, {
    bool autoplay = true,
    String? startAt,
    Duration? at,
  }) async {
    // Ein neues Werk beginnt damit, dass das alte aufhört. Ohne das lief bei
    // einer unerreichbaren Datei die vorige Datei einfach weiter — mit dem
    // Namen und dem Bild der neuen darüber.
    await _stopWhatIsPlaying();
    final epoch = _pauseEpoch;
    _failure = null;
    _ended = false;
    _resumeTries = 0;
    _library = library;
    _work = work;
    final completed = startAt == null && at == null
        ? library.loadProgress(work.id)
        : null;
    _finishedPositionKey = completed?.finished == true
        ? completed!.position.withFileId(completed.fileId).syncKey
        : null;
    // Starting a title opens the player; minimising is the deliberate step.
    _expanded = autoplay;
    _chrome = true;

    final span = FundusLog.instance.start('player.open', {
      'work': work.title,
      'kind': work.kind,
    });
    try {
      final tracks = library.playbackTracks(work.id);
      span.step('tracks', {'count': tracks.length});
      if (tracks.isEmpty) {
        _failure = 'Zu diesem Werk sind keine abspielbaren Dateien erfasst.';
        notifyListeners();
        return;
      }
      _sources = [
        for (final track in tracks)
          sourceForTrack(
            track,
            origin: work.origin,
            proxy: proxyForSource?.call(track.sourceId),
          ),
      ];
      _owners = [for (final _ in tracks) work];
      _resume = const [];
      _queueName = null;
      _chapters = await library.playbackChapters(work.id);
      span.step('chapters', {'count': _chapters.length});
      _buildOrder();
      _attachStreams();

      // Wer eine bestimmte Folge angetippt hat, meint diese Folge — nicht
      // die Stelle, an der das Werk zuletzt stand.
      final chosen = startAt == null
          ? -1
          : _sources.indexWhere((source) => source.fileId == startAt);
      final saved = chosen >= 0 ? null : library.loadProgress(work.id);
      final startIndex = chosen >= 0
          ? chosen
          : saved?.fileId == null
          ? 0
          : _sources.indexWhere((s) => s.fileId == saved!.fileId);
      _index = startIndex < 0 ? 0 : startIndex;
      // Eine Folge, die jemand antippt, fängt dort an, wo er sie verlassen
      // hat — dafür wird der Stand je Datei geführt.
      if (work.mediaType?.keepsPositionPerFile ?? false) {
        _perFile = library.filePositions(work.id);
      } else {
        _perFile = const {};
      }
      // Eine angetippte Kapitelmarke ist die genaueste Ansage von allen.
      final resumeAt =
          at ??
          (chosen >= 0
              ? _startOfFile(_sources[_index].fileId)
              : saved == null
              ? Duration.zero
              : Duration(
                  milliseconds: ((saved.position.numericValue ?? 0) * 1000)
                      .round(),
                ));
      await _openCurrent(at: resumeAt);
      // Nur spielen, wenn wirklich etwas geöffnet wurde: sonst hat mpv noch
      // die vorige Datei geladen und „abspielen" hieße, sie fortzusetzen.
      if (autoplay && _failure == null && epoch == _pauseEpoch) await _play();
      span.done();
    } on Object catch (error) {
      span.failed(error);
      _failure = error.toString();
    }
    notifyListeners();
  }

  /// Plays one generated TTS segment through the shared media player. The
  /// caller awaits natural completion before advancing the reader position.
  /// It uses the normal audio-focus and background-session path, but never
  /// writes this temporary WAV as a media-file progress record.
  Future<void> playSpeechFile({
    int? speechSessionId,
    required WorkView work,
    required String fileId,
    required String title,
    required String path,
    Uri? streamUri,
    double? rate,
  }) async {
    if (speechSessionId != null && _speechSessionId != speechSessionId) {
      throw const SpeechPlaybackInterrupted();
    }
    await _stopWhatIsPlaying(preserveSpeechSessionId: speechSessionId);
    final previousRate = _rate;
    final speechRate = rate?.clamp(0.5, 3.0);
    var rateApplied = false;
    final epoch = _pauseEpoch;
    final completion = Completer<void>();
    _speechCompletion = completion;
    _failure = null;
    _ended = false;
    _library = null;
    _work = work;
    _sources = [
      if (streamUri != null)
        RemoteFileSource(
          fileId: 'speech:$fileId',
          title: title,
          uri: streamUri,
          origin: FundusOrigin.local,
        )
      else
        LocalFileSource(fileId: 'speech:$fileId', title: title, path: path),
    ];
    _owners = [work];
    _resume = const [];
    _perFile = const {};
    _queueName = null;
    _chapters = const [];
    _trackChapters = const [];
    _segments = const [];
    _index = 0;
    _order = const [0];
    _expanded = false;
    _chrome = true;
    _finishedPositionKey = null;
    _duration = null;
    _setPosition(Duration.zero);
    _attachStreams();
    try {
      await _openCurrent();
      if (_failure case final failure?) throw StateError(failure);
      if (speechRate != null && _engineOrNull != null) {
        await _engine.setRate(speechRate);
        rateApplied = true;
      }
      // If an interruption arrives while the segment is opening, keep its
      // completion future alive. A later explicit Play can resume it without
      // failing TTS or advancing the reader past audio that was never heard.
      if (epoch == _pauseEpoch) await _play();
      if (epoch == _pauseEpoch && !_playbackRequested && !_playing) {
        throw StateError(
          _failure ?? 'Die Audioausgabe konnte nicht gestartet werden.',
        );
      }
      await completion.future;
    } finally {
      if (rateApplied && _engineOrNull != null) {
        await _engine.setRate(previousRate);
      }
      if (identical(_speechCompletion, completion)) {
        _speechCompletion = null;
      }
    }
  }

  /// Holds Android's media foreground service and audio focus across Phonon
  /// synthesis gaps. Otherwise Android can suspend the app between sentences,
  /// while the next short WAV is being generated.
  Future<int> beginSpeechSession(WorkView work) async {
    await _stopWhatIsPlaying();
    final sessionId = ++_speechSessionRevision;
    _speechSessionId = sessionId;
    _work = work;
    _owners = [work];
    _sources = const [];
    _library = null;
    _failure = null;
    _ended = false;
    bool granted;
    try {
      granted = await requestAudioFocus?.call() ?? true;
    } on Object catch (error) {
      _speechSessionId = null;
      _endPlaybackRequest();
      _failure = 'Die Audio-Sitzung konnte nicht aktiviert werden.';
      FundusLog.instance.warn('audio.focus.failed', {'error': '$error'});
      notifyListeners();
      rethrow;
    }
    if (!granted) {
      _speechSessionId = null;
      _endPlaybackRequest();
      _failure =
          'Kein Audio-Fokus verfügbar. Bitte beende zuerst die andere Wiedergabe.';
      notifyListeners();
      throw StateError(_failure!);
    }
    _playbackRequested = true;
    notifyListeners();
    return sessionId;
  }

  /// Releases the media foreground service only after the whole reading
  /// session ends, not in the gap between generated sentences.
  Future<void> endSpeechSession(int sessionId) async {
    if (_speechSessionId != sessionId) return;
    _speechSessionId = null;
    _cancelSpeechCompletion();
    _endPlaybackRequest();
    _playing = false;
    await _engineOrNull?.stop();
    _work = null;
    _owners = const [];
    _sources = const [];
    _setPosition(Duration.zero);
    _duration = null;
    notifyListeners();
  }

  /// Stops at the next actual chapter boundary when the sleep timer has
  /// elapsed while reading aloud.
  Future<bool> completeSpeechChapter() async {
    if (!_sleepingAtChapterEnd || !isSpeechSessionActive) return false;
    await _sleepNow();
    return true;
  }

  void _cancelSpeechCompletion() {
    final completion = _speechCompletion;
    _speechCompletion = null;
    if (completion != null && !completion.isCompleted) {
      completion.completeError(const SpeechPlaybackInterrupted());
    }
  }

  /// Spielt eine Liste, deren Zeilen aus verschiedenen Werken kommen.
  ///
  /// Der Unterschied zu [open] ist genau einer: welches Werk gerade läuft,
  /// steht nicht mehr fest. Der Stand wird deshalb dem Werk der laufenden
  /// Zeile gutgeschrieben, und beim Übergang von einer Zeile zur nächsten
  /// wird der alte Stand vorher weggeschrieben — sonst verlöre eine Liste
  /// unterwegs genau das, wofür man sie hört.
  Future<void> openQueue(
    FundusLibrary library,
    List<QueueEntry> entries, {
    String? name,
    int startIndex = 0,
    bool autoplay = true,
    bool linear = false,
    Duration? startOffset,
  }) async {
    await _stopWhatIsPlaying();
    final epoch = _pauseEpoch;
    _failure = null;
    _ended = false;
    _resumeTries = 0;
    _library = library;
    _linear = linear;
    _queueName = name;
    _expanded = autoplay;
    _chrome = true;
    if (entries.isEmpty) {
      _failure = 'In dieser Liste steht nichts, was sich abspielen lässt.';
      _work = null;
      _sources = const [];
      _owners = const [];
      notifyListeners();
      return;
    }
    final span = FundusLog.instance.start('player.queue', {
      'name': name ?? '',
      'count': entries.length,
    });
    try {
      _sources = [
        for (final entry in entries)
          sourceForTrack(
            entry.track,
            origin: entry.work.origin,
            proxy: proxyForSource?.call(entry.track.sourceId),
          ),
      ];
      _owners = [for (final entry in entries) entry.work];
      _resume = [for (final entry in entries) entry.resume];
      _index = startIndex.clamp(0, _sources.length - 1);
      _work = _owners[_index];
      _chapters = await library.playbackChapters(_work!.id);
      _buildOrder();
      _attachStreams();
      await _openCurrent(at: startOffset ?? _startOf(_index));
      if (autoplay && _failure == null && epoch == _pauseEpoch) await _play();
      span.done();
    } on Object catch (error) {
      span.failed(error);
      _failure = error.toString();
    }
    notifyListeners();
  }

  /// Hält an, was gerade läuft, und schreibt dessen Stand weg.
  ///
  /// Vor jedem Öffnen: erst danach gehören Titel, Bild und Stand dem neuen
  /// Werk. Die Reihenfolge ist der Punkt — den Stand des alten Werks unter
  /// dem neuen Namen zu speichern wäre schlimmer als ihn zu verlieren.
  Future<void> _stopWhatIsPlaying({int? preserveSpeechSessionId}) async {
    _scheduleSwitch?.cancel();
    _linear = false;
    _loadEpoch++;
    if (_work == null && _sources.isEmpty) return;
    final preserveSpeechSession =
        preserveSpeechSessionId != null &&
        _speechSessionId == preserveSpeechSessionId;
    if (!preserveSpeechSession) _speechSessionId = null;
    _cancelSpeechCompletion();
    if (!preserveSpeechSession) _endPlaybackRequest();
    saveProgress(checkpoint: true);
    _saveTimer?.cancel();
    _clearBetweenEpisodes();
    await _engineOrNull?.stop();
    _playing = false;
    _setPosition(Duration.zero);
    _duration = null;
    _trackChapters = const [];
    _segments = const [];
    _tracks = const MediaTracks();
  }

  /// Wo eine Zeile anfängt.
  ///
  /// Ein einzelner Titel fängt vorn an — wer ihn in eine Liste gelegt hat,
  /// meint den Titel, nicht die Stelle. Ein ganzes Werk in einer Liste ist
  /// dagegen ein Hörbuch oder eine Folge, und die macht dort weiter, wo sie
  /// stand.
  /// Wo eine Datei zuletzt stand. Ganz am Ende zählt als „von vorn": eine
  /// zu Ende gehörte Folge noch einmal zu starten heißt, sie zu hören.
  Duration _startOfFile(String fileId) {
    final saved = _perFile[fileId];
    if (saved == null || saved.position <= 0) return Duration.zero;
    final total = saved.total;
    if (total != null && total - saved.position < 15) return Duration.zero;
    return Duration(milliseconds: (saved.position * 1000).round());
  }

  Duration _startOf(int index) {
    final library = _library;
    final owner = ownerAt(index);
    if (library == null || owner == null) return Duration.zero;
    if (index >= _resume.length || !_resume[index]) return Duration.zero;
    final saved = library.loadProgress(owner.id);
    if (saved == null || saved.fileId != _sources[index].fileId) {
      return Duration.zero;
    }
    return Duration(
      milliseconds: ((saved.position.numericValue ?? 0) * 1000).round(),
    );
  }

  Future<void> _openCurrent({Duration at = Duration.zero}) async {
    if (_disposed) return;
    final epoch = ++_loadEpoch;
    _loadingTrack = true;
    notifyListeners();
    try {
      await _loadCurrent(epoch, at: at);
    } on Object {
      if (_disposed || epoch != _loadEpoch) return;
      _endPlaybackRequest();
      rethrow;
    } finally {
      if (!_disposed && epoch == _loadEpoch) {
        _loadingTrack = false;
        notifyListeners();
      }
    }
  }

  Future<void> _loadCurrent(int epoch, {Duration at = Duration.zero}) async {
    bool cancelled() => _disposed || epoch != _loadEpoch;
    final source = currentSource;
    if (source == null) return;
    // The old checkpoint was saved before moving the queue index.
    final owner = ownerAt(_index);
    if (owner != null && mayPlay?.call(owner) == false) {
      await close();
      return;
    }
    if (owner != null && owner.id != _work?.id) {
      _work = owner;
      _duration = source.duration;
      _setPosition(at);
      final chapters = await _library?.playbackChapters(owner.id) ?? const [];
      if (cancelled()) return;
      _chapters = chapters;
    }
    if (cancelled()) return;
    // The tracks belong to the file, not to the work: a new file starts
    // without a menu until the engine has said what it holds — and the
    // remembered language is applied again, because the next file numbers
    // its tracks however it likes.
    _tracks = const MediaTracks();
    _trackChapters = const [];
    _segments = const [];
    _handPicked = false;
    _clearBetweenEpisodes();
    // Stand und Länge gehören ab jetzt der neuen Datei. Vorher standen sie
    // erst nach der Erreichbarkeitsfrage hier — scheiterte die, blieb der
    // Stand des vorigen Titels stehen, und „abspielen" hätte die neue Datei
    // mitten im Nichts geöffnet.
    _duration = source.duration;
    _setPosition(at);
    final reach = Stopwatch()..start();
    final reachable = await _reach(source);
    if (cancelled()) return;
    if (reach.elapsedMilliseconds > 200) {
      FundusLog.instance.write(LogLevel.warn, 'player.reachable.slow', {
        'file': source.title,
      }, reach.elapsed);
    }
    if (!reachable) {
      _endPlaybackRequest();
      // A file that is gone is a state, not a crash: the work keeps its
      // progress and the origin mark tells the story. Angehalten wird
      // trotzdem — sonst liefe die vorige Datei unter neuem Namen weiter.
      await _engineOrNull?.stop();
      _playing = false;
      _ended = true;
      _failure = 'Die Datei „${source.title}" ist nicht erreichbar.';
      notifyListeners();
      return;
    }
    final span = FundusLog.instance.start('player.file', {
      'file': source.title,
      'origin': source.origin.name,
    });
    final uri = await source.resolve();
    if (cancelled()) return;
    span.step('resolved');
    if (owner != null && mayPlay?.call(owner) == false) {
      await close();
      return;
    }
    await _engine.open(uri, start: at, subtitles: source.subtitles);
    span.done();
    if (cancelled()) return;
    _ended = false;
    _startSaveTimer();
    // After playback has started, never before it: reading the chapters means
    // walking the file's tags, and nobody should wait for a picture.
    unawaited(_loadTrackChapters(source.fileId));
    unawaited(_loadSegments(source.fileId));
  }

  /// Intro, recap and credits as the running file marks them.
  List<SkippableSegment> _segments = const [];
  final Set<Duration> _autoSkipped = {};

  /// The stretch that can be skipped right now, if any.
  SkippableSegment? get activeSegment {
    for (final segment in _segments) {
      if (segment.contains(_position)) return segment;
    }
    return null;
  }

  Future<void> _loadSegments(String fileId) async {
    if (!showsVideo) return;
    try {
      final chapters = await _engine.fileChapters();
      if (_disposed || currentSource?.fileId != fileId) return;
      _segments = skippableSegments(chapters, duration: _duration);
      _autoSkipped.clear();
      notifyListeners();
    } on Object catch (failure) {
      FundusLog.instance.warn('player.segments', {
        'error': failure.runtimeType.toString(),
      });
    }
  }

  /// Leaves the stretch: to its end, or for the credits on to the next
  /// episode where there is one.
  Future<void> skipSegment([SkippableSegment? segment]) async {
    final target = segment ?? activeSegment;
    if (target == null) return;
    _autoSkipped.add(target.start);
    if (target.kind == SkippableKind.credits && _nextIndex() != null) {
      await next();
      return;
    }
    await seek(target.end);
  }

  /// Fragt, ob die Datei da ist — und fragt notfalls ein zweites Mal.
  ///
  /// Aus dem Betrieb: ein Album lief, das Handy ging in die Sperre, das Lied
  /// spielte zu Ende und das nächste kam nicht mehr. Ein Telefon, das gerade
  /// erst wieder aufwacht, lässt die erste Anfrage über sein Funkgerät auch
  /// mal ins Leere laufen. Einmal zu fragen heißt dann: aufgeben, obwohl der
  /// Server einen Wimpernschlag später antwortet.
  static const _secondTry = Duration(milliseconds: 1200);

  Future<bool> _reach(MediaByteSource source) async {
    if (await source.isReachable()) return true;
    FundusLog.instance.warn('player.reachable.retry', {'file': source.title});
    await Future<void>.delayed(_secondTry);
    return source.isReachable();
  }

  /// Reads the chapters of the running file in the background.
  Future<void> _loadTrackChapters(String fileId) async {
    final library = _library;
    final work = _work;
    if (library == null || work == null) return;
    if (!(work.mediaType?.hasChapterImages ?? false)) return;
    try {
      final chapters = await library.trackChapters(work.id, fileId);
      if (_disposed || currentSource?.fileId != fileId) return;
      _trackChapters = chapters;
      notifyListeners();
    } on Object catch (failure) {
      FundusLog.instance.warn('player.chapters', {'error': '$failure'});
    }
  }

  void _attachStreams() {
    if (_subscriptions.isNotEmpty) return;
    _subscriptions.addAll([
      _engine.positionStream.listen((value) {
        final previousTitle = chapterTitle;
        final previousImage = chapterImagePath;
        _setPosition(value);
        if (_habits.skipIntros && _segments.isNotEmpty) {
          final segment = activeSegment;
          // Once per stretch: whoever seeks back into it wants to see it.
          if (segment != null &&
              segment.kind != SkippableKind.credits &&
              _autoSkipped.add(segment.start)) {
            unawaited(seek(segment.end));
          }
        }
        if (_resumeTries > 0 &&
            value - _brokeOffAt > const Duration(minutes: 1)) {
          _resumeTries = 0;
        }
        // Position is a high-frequency value. Sending it through the main
        // ChangeNotifier invalidated every FundusScope-dependent screen once
        // per second. On Windows that work blocked the raster/video texture
        // in the same rhythm as the reported picture freezes. Time labels
        // listen to [_positionClock] directly; the app-wide tree only needs
        // rebuilding when a real chapter boundary changes its contents.
        if (chapterTitle != previousTitle ||
            chapterImagePath != previousImage) {
          notifyListeners();
        }
      }),
      _engine.durationStream.listen((value) {
        if (value > Duration.zero) _duration = value;
        notifyListeners();
      }),
      _engine.playingStream.listen((value) {
        _playing = value;
        if (!value) saveProgress(checkpoint: true);
        notifyListeners();
      }),
      _engine.completedStream.listen((value) {
        if (!value) return;
        if (_sleepingAtChapterEnd) {
          // This is the end the timer was waiting for.
          unawaited(_sleepNow());
          return;
        }
        _finished();
      }),
      _engine.tracksStream.listen((value) {
        _tracks = value;
        notifyListeners();
        _applyPreference();
      }),
      if (_engine case final PlaybackFailureSource failures)
        failures.failureStream.listen((_) {
          if (_work == null || currentSource == null || _ended) return;
          const message =
              'Die Mediendatei konnte nicht geladen werden. '
              'Weitere Hinweise stehen im Diagnoseprotokoll.';
          _failure = message;
          _playing = false;
          _ended = true;
          _endPlaybackRequest();
          final completion = _speechCompletion;
          if (completion != null && !completion.isCompleted) {
            _speechCompletion = null;
            completion.completeError(StateError(message));
          }
          unawaited(_engine.stop().catchError((Object _) {}));
          notifyListeners();
        }),
    ]);
  }

  /// „Abspielen" heißt immer, dass es spielt.
  ///
  /// Hält die Engine nichts mehr — die Liste ist ausgelaufen, der Strom ist
  /// abgerissen, die Datei war kurz nicht da —, dann wäre ein Druck auf
  /// abspielen ein Druck ins Leere. Stattdessen wird dieselbe Stelle noch
  /// einmal geöffnet; das ist genau das, was „Fortsetzen" auf dem Dashboard
  /// tut, nur ohne den Umweg.
  Future<void> playOrPause() async {
    if (_work == null || _engineOrNull == null) return;
    if (_playing || _playbackRequested) {
      await pause();
      return;
    }
    if (_ended || _failure != null) {
      await pickUpAgain();
      return;
    }
    await _play();
  }

  /// Öffnet die laufende Datei noch einmal an der Stelle, an der sie steht.
  Future<void> pickUpAgain() async {
    if (currentSource == null) return;
    final epoch = _pauseEpoch;
    _failure = null;
    final at = _position;
    await _openCurrent(at: at);
    if (_failure == null && epoch == _pauseEpoch) await _play();
    notifyListeners();
  }

  Future<void> seek(Duration value) async {
    if (isSpeechSessionActive || isSpeechFileLoaded) return;
    await _engine.seek(value);
    _setPosition(value);
    notifyListeners();
  }

  Future<void> seekRelative(Duration delta) => seek(
    _position + delta < Duration.zero ? Duration.zero : _position + delta,
  );

  /// Pressing „weiter" always moves on.
  ///
  /// „Titel wiederholen" is about what happens when a track *ends*; someone
  /// who asks for the next one is not asking for this one again.
  Future<void> next() async {
    if (isSpeechSessionActive || isSpeechFileLoaded) return;
    final epoch = _pauseEpoch;
    final target = _nextIndex(manual: true);
    if (target == null) {
      await pause();
      _ended = true;
      notifyListeners();
      return;
    }
    saveProgress(checkpoint: true);
    _index = target;
    await _openCurrent();
    // Nur spielen, wenn wirklich etwas geöffnet wurde. Sonst hieße
    // „abspielen" auf einer leeren Engine, dass der Player sich für laufend
    // hält — und der nächste Druck auf den Knopf pausiert etwas, das nie
    // angefangen hat.
    if (_failure == null && epoch == _pauseEpoch) await _play();
    notifyListeners();
  }

  Future<void> previous() async {
    final epoch = _pauseEpoch;
    // Like every player: back jumps to the start of the track first.
    final at = _orderPosition;
    if (_position > const Duration(seconds: 3) || at <= 0) {
      await seek(Duration.zero);
      return;
    }
    saveProgress(checkpoint: true);
    _index = _order[at - 1];
    await _openCurrent();
    if (_failure == null && epoch == _pauseEpoch) await _play();
    notifyListeners();
  }

  /// Where the current track sits in the playing order.
  int get _orderPosition {
    final at = _order.indexOf(_index);
    return at < 0 ? 0 : at;
  }

  /// What plays after this one, or null when nothing does.
  int? _nextIndex({bool manual = false}) {
    if (_sources.isEmpty) return null;
    if (_linear) {
      for (var i = 1; i <= _sources.length; i++) {
        final next = (_index + i) % _sources.length;
        final owner = ownerAt(next);
        if (owner != null && mayPlay?.call(owner) != false) return next;
      }
      return null;
    }
    if (!manual && habits.repeat == RepeatMode.one) return _index;
    final at = _orderPosition;
    if (at + 1 < _order.length) return _order[at + 1];
    if (habits.repeat == RepeatMode.none) return null;
    // Round again. A fresh draw, or the same album would repeat in the same
    // „random" order every time.
    if (habits.shuffle) _drawOrder(startingWith: null);
    return _order.isEmpty ? null : _order.first;
  }

  /// Builds the playing order for the tracks now loaded.
  void _buildOrder() {
    if (!_linear && habits.shuffle) {
      _drawOrder(startingWith: _index);
    } else {
      _order = [for (var index = 0; index < _sources.length; index++) index];
    }
  }

  void _drawOrder({required int? startingWith}) {
    final rest = [
      for (var index = 0; index < _sources.length; index++)
        if (index != startingWith) index,
    ]..shuffle(_random);
    _order = [?startingWith, ...rest];
  }

  /// Draws a new order, or puts the tracks back in the order they are in.
  Future<void> setShuffle(bool value) async {
    habits = habits.copyWith(shuffle: value);
    _buildOrder();
    await onHabitsChanged?.call(habits);
    notifyListeners();
  }

  Future<void> cycleRepeat() async {
    habits = habits.copyWith(repeat: habits.repeat.next);
    await onHabitsChanged?.call(habits);
    notifyListeners();
  }

  bool get isShuffling => habits.shuffle;
  RepeatMode get repeatMode => habits.repeat;

  /// Whether shuffle and repeat mean anything here.
  ///
  /// One file has nothing to shuffle, and a film is not a queue.
  bool get hasQueueControls => _sources.length > 1 && !showsVideo;

  Future<void> jumpToTrack(int index) async {
    if (index < 0 || index >= _sources.length) return;
    final epoch = _pauseEpoch;
    // Erst festhalten, wo die laufende Folge steht, dann wechseln.
    saveProgress();
    _index = index;
    await _openCurrent(at: _startOfFile(_sources[index].fileId));
    if (_failure == null && epoch == _pauseEpoch) await _play();
    notifyListeners();
  }

  Future<void> jumpToChapter(LibraryPlaybackChapter chapter) async {
    final epoch = _pauseEpoch;
    final index = _sources.indexWhere((s) => s.fileId == chapter.fileId);
    if (index >= 0 && index != _index) {
      saveProgress(checkpoint: true);
      _index = index;
      await _openCurrent(at: chapter.position);
      if (_failure == null && epoch == _pauseEpoch) await _play();
    } else {
      await seek(chapter.position);
    }
    notifyListeners();
  }

  /// Per-work TTS speed must never overwrite the user's audiobook/music habit.
  Future<void> setSpeechRate(double value) async {
    if (isSpeechSessionActive || isPlayingSpeech) {
      await _engineOrNull?.setRate(value.clamp(0.5, 2.5));
    }
  }

  Future<void> setRate(double value) async {
    _rate = value.clamp(0.5, 3);
    if (_engineOrNull != null) await _engine.setRate(_rate);
    // Speed is a habit rather than a property of this file, so it is kept.
    habits = habits.copyWith(rate: _rate);
    await onHabitsChanged?.call(habits);
    notifyListeners();
  }

  Future<void> cycleRate() {
    final steps = PlaybackPreference.rates;
    final index = steps.indexOf(_rate);
    return setRate(steps[(index + 1) % steps.length]);
  }

  /// Skips by the distance this device is set to.
  Future<void> skipBackward() => seekRelative(-habits.skipBack);

  Future<void> skipForward() => seekRelative(habits.skipForward);

  /// An episode has ended.
  ///
  /// A series goes on: the next one starts by itself after a moment, with the
  /// moment being what makes it stoppable. Anything else — an audiobook's
  /// next file, a single film — behaves as it always did, because there is
  /// nothing to decide.
  void _finished() {
    if (!_playbackRequested || _loadingTrack) return;
    final speech = _speechCompletion;
    if (speech != null) {
      _speechCompletion = null;
      _ended = true;
      // Keep the Android media session in its foreground state while Phonon
      // prepares the next sentence. The complete book session will release it.
      if (!isSpeechSessionActive) _endPlaybackRequest();
      if (!speech.isCompleted) speech.complete();
      notifyListeners();
      return;
    }
    // Ein Strom, der reißt, meldet sich wie ein Ende. Der Unterschied ist
    // messbar: was zu Ende ist, steht am Ende. Steht es mitten drin, wird
    // dieselbe Stelle noch einmal geöffnet — das ist, was ein Mensch täte,
    // und es geht auch ohne ihn.
    if (_brokeOff) {
      saveProgress();
      if (_resumeTries < 2) {
        _resumeTries++;
        _brokeOffAt = _position;
        FundusLog.instance.warn('player.brokeOff', {
          'file': currentSource?.title ?? '',
          'at': _position.inSeconds,
          'try': _resumeTries,
        });
        unawaited(_resumeAfterBreak());
        return;
      }
      // Zweimal abgerissen ist kein Zufall mehr. Angehalten wird gesagt, und
      // der nächste Druck auf abspielen setzt hier wieder an.
      _playing = false;
      _ended = true;
      _failure = 'Die Wiedergabe ist abgerissen.';
      _endPlaybackRequest();
      notifyListeners();
      return;
    }
    _resumeTries = 0;
    final target = _nextIndex();
    final library = _library;
    final work = _work;
    final source = currentSource;
    final verifiedEnd =
        _duration != null &&
        _duration! > Duration.zero &&
        _duration! - _position <= const Duration(seconds: 3);
    if (verifiedEnd &&
        library != null &&
        work != null &&
        source != null &&
        !library.isReadOnly) {
      try {
        library.setFileFinished(
          workId: work.id,
          fileId: source.fileId,
          finished: true,
        );
      } on Object {
        /* Missing completion evidence must keep the copy. */
      }
    }
    if (target == null) {
      saveProgress(finished: verifiedEnd);
      _ended = true;
      _endPlaybackRequest();
      notifyListeners();
      return;
    }
    if (_linear || !showsVideo) {
      unawaited(_playIndex(target));
      return;
    }
    _endPlaybackRequest();
    _nextIn = habits.autoplayNext ? habits.autoplayDelay : null;
    _betweenEpisodes = true;
    _chrome = true;
    notifyListeners();
    if (_nextIn == null) return;
    _nextTick = Timer.periodic(const Duration(seconds: 1), (_) {
      final left = (_nextIn ?? Duration.zero) - const Duration(seconds: 1);
      if (left <= Duration.zero) {
        playNextNow();
        return;
      }
      _nextIn = left;
      notifyListeners();
    });
  }

  /// Ob das gemeldete Ende keines sein kann.
  ///
  /// Großzügig gemessen, und mit Absicht: eine Datei versehentlich von der
  /// falschen Stelle noch einmal zu öffnen wäre schlimmer als ein Abriss,
  /// den niemand bemerkt hat. Erst wenn eine halbe Minute *und* ein
  /// Zwanzigstel des Stücks fehlen, war es kein Ende.
  bool get _brokeOff {
    final total = _duration;
    if (total == null || total <= Duration.zero) return false;
    final left = total - _position;
    return left > const Duration(seconds: 30) &&
        left.inMilliseconds * 20 > total.inMilliseconds;
  }

  Future<void> _resumeAfterBreak() async {
    try {
      await pickUpAgain();
    } on Object catch (error) {
      if (_disposed) return;
      _endPlaybackRequest();
      _ended = true;
      _failure =
          'Die Wiedergabe konnte nach dem Abbruch nicht fortgesetzt werden.';
      FundusLog.instance.warn('player.resume.failed', {'error': '$error'});
      notifyListeners();
    }
  }

  Timer? _nextTick;
  Duration? _nextIn;
  bool _betweenEpisodes = false;

  /// True while the „next episode" card is up.
  bool get isBetweenEpisodes => _betweenEpisodes;

  /// How long until the next one starts, or null when it will not.
  Duration? get nextEpisodeIn => _nextIn;

  /// The title of what comes next, for the card to name.
  String? get nextEpisodeTitle {
    final at = _orderPosition;
    if (at + 1 >= _order.length) return null;
    return _sources[_order[at + 1]].title;
  }

  Future<void> _playIndex(int index) async {
    final epoch = _pauseEpoch;
    saveProgress(checkpoint: true);
    _index = index;
    try {
      await _openCurrent();
      if (_failure == null && epoch == _pauseEpoch) await _play();
    } on Object catch (error) {
      _endPlaybackRequest();
      _ended = true;
      _failure = 'Der nächste Titel konnte nicht gestartet werden.';
      FundusLog.instance.warn('player.next.failed', {'error': '$error'});
    }
    notifyListeners();
  }

  void playNextNow() {
    _clearBetweenEpisodes();
    next();
  }

  /// Stays where it is. The episode stands finished and nothing starts.
  void stayHere() {
    _clearBetweenEpisodes();
    saveProgress();
    notifyListeners();
  }

  void _clearBetweenEpisodes() {
    _nextTick?.cancel();
    _nextTick = null;
    _nextIn = null;
    _betweenEpisodes = false;
  }

  /// Stops playing after a while.
  ///
  /// Falling asleep and finding the position three chapters on is what this
  /// exists to prevent — which is why it can also wait for the end of the
  /// chapter it lands in, rather than cutting a sentence in half.
  void startSleepTimer([Duration? after]) {
    _sleepTimer?.cancel();
    _sleepingAtChapterEnd = false;
    final span = after ?? habits.sleepTimer;
    _sleepEndsAt = DateTime.now().add(span);
    _sleepTimer = Timer(span, _fallAsleep);
    _sleepTick ??= Timer.periodic(
      const Duration(seconds: 1),
      (_) => notifyListeners(),
    );
    notifyListeners();
  }

  void cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTick?.cancel();
    _sleepTick = null;
    _sleepEndsAt = null;
    _sleepingAtChapterEnd = false;
    notifyListeners();
  }

  /// Adds time to an active timer; if it has already reached a chapter-end
  /// wait, shaking starts a fresh five-minute interval.
  void extendSleepTimer([Duration by = const Duration(minutes: 5)]) {
    final remaining = sleepRemaining;
    if (remaining == null && !_sleepingAtChapterEnd) return;
    startSleepTimer((remaining ?? Duration.zero) + by);
  }

  /// How long the sleep timer still has to run, or null when it is off.
  Duration? get sleepRemaining {
    final ends = _sleepEndsAt;
    if (ends == null) return null;
    final left = ends.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  /// True once the timer has run out and it is waiting for the chapter to end.
  bool get isSleepingAtChapterEnd => _sleepingAtChapterEnd;

  Future<void> _fallAsleep() async {
    if (isSpeechSessionActive) {
      if (habits.sleepAtChapterEnd) {
        _sleepingAtChapterEnd = true;
        notifyListeners();
        return;
      }
      await _sleepNow();
      return;
    }
    if (habits.sleepAtChapterEnd && _chapterEndsLater) {
      _sleepingAtChapterEnd = true;
      notifyListeners();
      return;
    }
    await _sleepNow();
  }

  Future<void> _sleepNow() async {
    cancelSleepTimer();
    saveProgress();
    if (isSpeechSessionActive) {
      await stopSpeechForSleepTimer?.call();
      return;
    }
    if (_engineOrNull != null) await pause();
  }

  /// Whether the current chapter still has a way to run.
  bool get _chapterEndsLater {
    final total = _duration;
    if (total == null) return false;
    return total - _position > const Duration(seconds: 3);
  }

  void expand() {
    _expanded = true;
    notifyListeners();
  }

  void collapse() {
    _expanded = false;
    notifyListeners();
  }

  Future<void> close() async {
    _scheduleSwitch?.cancel();
    _linear = false;
    _loadEpoch++;
    _loadingTrack = false;
    _cancelSpeechCompletion();
    _speechSessionId = null;
    saveProgress();
    await pause();
    await _engineOrNull?.stop();
    _saveTimer?.cancel();
    _ended = false;
    _resumeTries = 0;
    _work = null;
    _sources = const [];
    _owners = const [];
    _resume = const [];
    _perFile = const {};
    _queueName = null;
    _order = const [];
    _chapters = const [];
    _trackChapters = const [];
    _segments = const [];
    _setPosition(Duration.zero);
    _duration = null;
    _expanded = false;
    notifyListeners();
  }

  /// Writes the position back to the library.
  ///
  /// Metadata is never touched here: a position and a title are two different
  /// kinds of truth and must not share a transaction.
  void saveProgress({bool finished = false, bool checkpoint = false}) {
    final library = _library;
    final work = _work;
    final source = currentSource;
    if (library == null || work == null || source == null) return;
    if (library.isReadOnly) return;
    final key = MediaPosition(
      kind: MediaPositionKind.time,
      numericValue: _position.inMilliseconds / 1000,
      fileId: source.fileId,
    ).syncKey;
    _finishedPositionKey = finished || _finishedPositionKey == key ? key : null;
    final effectiveFinished = _finishedPositionKey == key;
    if (_position <= Duration.zero && !effectiveFinished) return;
    try {
      if (finished) {
        library.setFileFinished(
          workId: work.id,
          fileId: source.fileId,
          finished: true,
        );
      }
      library.saveProgress(
        workId: work.id,
        fileId: source.fileId,
        position: _position,
        duration: _duration,
        finished: effectiveFinished,
        deviceId: deviceId,
        deviceName: deviceName,
        checkpoint: checkpoint,
      );
      // Und bei einer Folge zusätzlich dort, wo sie hingehört: an der Datei.
      // Der Stand des Werks zeigt immer nur auf eine — wer zwischen zwei
      // Folgen wechselt, verlöre sonst jedes Mal die andere.
      if (work.mediaType?.keepsPositionPerFile ?? false) {
        if (effectiveFinished) {
          library.clearFilePosition(workId: work.id, fileId: source.fileId);
          _perFile = {..._perFile}..remove(source.fileId);
        } else {
          final seconds = _position.inMilliseconds / 1000;
          final total = _duration == null
              ? null
              : _duration!.inMilliseconds / 1000;
          library.saveFilePosition(
            workId: work.id,
            fileId: source.fileId,
            position: seconds,
            total: total,
          );
          // Auch hier behalten: wer innerhalb einer Sitzung zwischen zwei
          // Folgen hin und her springt, soll nicht den Stand von vorhin
          // wiederfinden.
          _perFile = {
            ..._perFile,
            source.fileId: (
              position: seconds,
              total: total ?? _perFile[source.fileId]?.total,
              updatedAt: DateTime.now().toUtc(),
            ),
          };
        }
      }
    } on Object {
      // Losing one autosave is not worth interrupting playback for; the next
      // tick writes again.
    }
  }

  void _startSaveTimer() {
    _saveTimer?.cancel();
    final interval =
        _work?.mediaType?.progressKind.saveInterval ?? _fallbackSaveInterval;
    _saveTimer = Timer.periodic(interval, (_) {
      if (_playing) saveProgress();
    });
  }

  void _setPosition(Duration value) {
    _position = value;
    if (_positionClock.value.inSeconds != value.inSeconds) {
      _positionClock.value = value;
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    saveProgress(checkpoint: true);
    _disposed = true;
    _scheduleSwitch?.cancel();
    _loadEpoch++;
    _endPlaybackRequest();
    _saveTimer?.cancel();
    _sleepTimer?.cancel();
    _sleepTick?.cancel();
    _nextTick?.cancel();
    for (final subscription in _subscriptions) {
      subscription.cancel();
    }
    _positionClock.dispose();
    _engineOrNull?.dispose();
    super.dispose();
  }
}

/// Eine Zeile einer laufenden Liste.
///
/// Werk und Datei zusammen: die Datei sagt, was klingt, das Werk, wem der
/// Stand gehört und was in der Leiste steht.
final class QueueEntry {
  const QueueEntry({
    required this.work,
    required this.track,
    this.resume = false,
  });

  final WorkView work;
  final LibraryPlaybackTrack track;

  /// Ob diese Zeile dort weitermacht, wo das Werk stand — wahr für ein
  /// ganzes Werk, falsch für einen einzelnen Titel.
  final bool resume;
}

/// Formats a duration the way the player shows it.
String formatPlaybackTime(Duration value) {
  final hours = value.inHours;
  final minutes = (value.inMinutes % 60).toString().padLeft(2, '0');
  final seconds = (value.inSeconds % 60).toString().padLeft(2, '0');
  return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
}
