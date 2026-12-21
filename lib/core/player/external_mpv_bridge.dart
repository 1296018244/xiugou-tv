import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../settings/models/external_player_settings.dart';

/// 探测与修狗TV 同级目录下的内置便携版 mpv（`.\mpv\mpv.exe`）。
String? resolveBundledMpvPath({String? resolvedExecutable}) {
  if (!Platform.isWindows) return null;
  try {
    final exePath = resolvedExecutable ?? Platform.resolvedExecutable;
    final exeDir = File(exePath).parent.path;
    final candidate =
        '$exeDir${Platform.pathSeparator}mpv${Platform.pathSeparator}mpv.exe';
    if (File(candidate).existsSync()) {
      return candidate;
    }
  } catch (_) {
    // 忽略路径检测异常，回退到未发现状态。
  }
  return null;
}

/// 解析实际生效的外部播放器配置：
/// - 若用户已手动配置路径，直接使用用户配置；
/// - 若未配置且同级目录存在 `mpv\mpv.exe`，自动启用内置 mpv（含自动唤起）。
ExternalPlayerSettings resolveEffectiveExternalPlayer(
  ExternalPlayerSettings settings, {
  String? bundledPath,
}) {
  if (settings.isConfigured) return settings;
  final bundled = bundledPath ?? resolveBundledMpvPath();
  if (bundled == null) return settings;
  return ExternalPlayerSettings(
    executablePath: bundled,
    kind: ExternalPlayerKind.mpv,
    autoLaunch: true,
  );
}

class ExternalMpvEpisodeCatalog {
  final String title;
  final int currentIndex;
  final List<String> episodes;
  final int currentSourceIndex;
  final List<String> sources;

  const ExternalMpvEpisodeCatalog({
    required this.title,
    required this.currentIndex,
    required this.episodes,
    this.currentSourceIndex = -1,
    this.sources = const [],
  });

  String toJsonString() => jsonEncode(<String, Object?>{
        'title': title,
        'current': currentIndex,
        'episodes': episodes,
        'currentSource': currentSourceIndex,
        'sources': sources,
      });
}

class ExternalMpvProgressSnapshot {
  final int seq;
  final Duration position;
  final Duration duration;
  final bool eof;
  final int reqId;
  final String reqType;
  final int reqIndex;
  final Duration reqPos;
  final Duration reqDur;

  const ExternalMpvProgressSnapshot({
    required this.seq,
    required this.position,
    required this.duration,
    required this.eof,
    required this.reqId,
    required this.reqType,
    required this.reqIndex,
    required this.reqPos,
    required this.reqDur,
  });
}

/// 管理单实例外部/内置 mpv 进程：
/// - 支持后台热备预热（`warmUp`），消除首次启动冷启动等待；
/// - 切集/换线时优先复用已打开的 mpv 窗口原地切流（不闪、不退全屏、0.15s 响应）；
/// - 支持在 mpv 内通过 uosc 选集、换线路、设片头/片尾反向联动修狗TV；
/// - 实时回传进度、触发播完(EOF)连播，并在用户手动关窗时回调并重新预热。
class ExternalMpvBridge {
  Process? _process;
  String? _activeExecutable;
  bool _isWarmStandby = false;
  Timer? _pollTimer;
  Timer? _rewarmTimer;
  File? _stateFile;
  File? _cmdFile;
  File? _episodesFile;
  int _generation = 0;
  int _currentSeq = 0;
  int _lastHandledReqId = 0;
  bool _eofNotified = false;
  bool _disposed = false;
  void Function(Duration position, Duration duration)? _onProgress;
  void Function()? _onCompleted;
  void Function(int episodeIndex)? _onSelectEpisode;
  void Function(int sourceIndex)? _onSelectSource;
  void Function(String action, Duration pos, Duration dur)? _onSkipAction;
  void Function()? _onClosed;

  ExternalMpvBridge() {
    _cleanupStaleTempFiles();
  }

  bool get isRunning => _process != null;

  /// 将当前正在播放的 mpv 窗口拉回前台置顶。
  bool focusWindow() {
    final file = _cmdFile;
    if (_disposed || _process == null || _isWarmStandby || file == null) {
      return false;
    }
    return _writeAtomic(file, '{"action":"focus"}');
  }

  /// 运行中实时刷新 mpv 侧的选集与线路目录文件。
  void updateCatalog(ExternalMpvEpisodeCatalog? catalog) {
    final file = _episodesFile;
    if (_disposed || _process == null || file == null) return;
    _writeEpisodesFile(file, catalog);
  }

  /// 在后台静默预热一个无窗口 mpv 实例，提前加载全部脚本以消除首次播放冷启动延迟。
  Future<void> warmUp(String executable) async {
    if (_disposed || _process != null) return;
    if (!File(executable).existsSync()) return;

    final gen = ++_generation;
    _currentSeq = 0;
    _lastHandledReqId = 0;
    _eofNotified = false;
    _isWarmStandby = true;

    final baseDir = Directory.systemTemp.path;
    final sep = Platform.pathSeparator;
    final stateFile = File('$baseDir${sep}xiugou_mpv_state_${pid}_$gen.json');
    final cmdFile = File('$baseDir${sep}xiugou_mpv_cmd_${pid}_$gen.json');
    final episodesFile =
        File('$baseDir${sep}xiugou_mpv_episodes_${pid}_$gen.json');
    _stateFile = stateFile;
    _cmdFile = cmdFile;
    _episodesFile = episodesFile;
    _writeEpisodesFile(episodesFile, null);

    final warmArgs = <String>[
      '--idle=yes',
      '--force-window=no',
      '--no-terminal',
      '--script-opts-append=xiugou-state=${stateFile.path}',
      '--script-opts-append=xiugou-cmd=${cmdFile.path}',
      '--script-opts-append=xiugou-episodes=${episodesFile.path}',
      '--script-opts-append=xiugou-seq=0',
    ];
    try {
      final process = await Process.start(executable, warmArgs);
      if (_disposed || gen != _generation) {
        process.kill();
        _cleanupFiles(stateFile, cmdFile, episodesFile);
        return;
      }
      _attachProcess(
        gen: gen,
        executable: executable,
        process: process,
        stateFile: stateFile,
        cmdFile: cmdFile,
        episodesFile: episodesFile,
      );
    } catch (_) {
      if (gen == _generation) {
        _isWarmStandby = false;
        _clearSession(gen, stateFile, cmdFile, episodesFile);
      }
    }
  }

  /// 启动或原地复用当前 mpv 实例（含热备实例）播放新媒体。
  Future<void> launchManaged({
    required String executable,
    required List<String> arguments,
    required String url,
    String? title,
    Duration startPosition = Duration.zero,
    Map<String, String> headers = const {},
    List<String> subtitles = const [],
    ExternalMpvEpisodeCatalog? catalog,
    required void Function(Duration position, Duration duration) onProgress,
    required void Function() onCompleted,
    void Function(int episodeIndex)? onSelectEpisode,
    void Function(int sourceIndex)? onSelectSource,
    void Function(String action, Duration pos, Duration dur)? onSkipAction,
    void Function()? onClosed,
  }) async {
    if (_disposed) return;
    _rewarmTimer?.cancel();
    _rewarmTimer = null;

    // 优先原地复用已打开或后台热备的同路径 mpv 进程。
    if (_process != null &&
        _activeExecutable == executable &&
        _cmdFile != null &&
        _stateFile != null &&
        _episodesFile != null) {
      if (!_isWarmStandby) {
        _pollState(_generation, _stateFile!, allowCompleted: false);
      }
      final nextSeq = ++_currentSeq;
      _isWarmStandby = false;
      _eofNotified = false;
      _onProgress = onProgress;
      _onCompleted = onCompleted;
      _onSelectEpisode = onSelectEpisode;
      _onSelectSource = onSelectSource;
      _onSkipAction = onSkipAction;
      _onClosed = onClosed;

      _writeEpisodesFile(_episodesFile!, catalog);

      final headerList = <String>[
        for (final entry in headers.entries) '${entry.key}: ${entry.value}',
      ];
      final payload = jsonEncode(<String, Object?>{
        'seq': nextSeq,
        'url': url,
        'title': title ?? '',
        'start': startPosition.inMilliseconds / 1000.0,
        'headers': headerList,
        'subtitles': subtitles,
      });
      if (_writeAtomic(_cmdFile!, payload)) {
        return;
      }
      // 指令文件写入失败时回退为冷启动。
    }

    await stopCurrent();
    if (_disposed) return;

    final gen = ++_generation;
    final seq = ++_currentSeq;
    _lastHandledReqId = 0;
    _isWarmStandby = false;
    _eofNotified = false;
    _onProgress = onProgress;
    _onCompleted = onCompleted;
    _onSelectEpisode = onSelectEpisode;
    _onSelectSource = onSelectSource;
    _onSkipAction = onSkipAction;
    _onClosed = onClosed;

    final baseDir = Directory.systemTemp.path;
    final sep = Platform.pathSeparator;
    final stateFile = File('$baseDir${sep}xiugou_mpv_state_${pid}_$gen.json');
    final cmdFile = File('$baseDir${sep}xiugou_mpv_cmd_${pid}_$gen.json');
    final episodesFile =
        File('$baseDir${sep}xiugou_mpv_episodes_${pid}_$gen.json');
    _stateFile = stateFile;
    _cmdFile = cmdFile;
    _episodesFile = episodesFile;

    _writeEpisodesFile(episodesFile, catalog);

    final managedArgs = _injectSyncOptions(
      arguments,
      statePath: stateFile.path,
      cmdPath: cmdFile.path,
      episodesPath: episodesFile.path,
      seq: seq,
    );
    final process = await Process.start(executable, managedArgs);
    if (_disposed || gen != _generation) {
      process.kill();
      _cleanupFiles(stateFile, cmdFile, episodesFile);
      return;
    }

    _attachProcess(
      gen: gen,
      executable: executable,
      process: process,
      stateFile: stateFile,
      cmdFile: cmdFile,
      episodesFile: episodesFile,
    );
  }

  void _attachProcess({
    required int gen,
    required String executable,
    required Process process,
    required File stateFile,
    required File cmdFile,
    required File episodesFile,
  }) {
    _process = process;
    _activeExecutable = executable;
    // 消费标准输出/错误流，避免 Windows 管道缓冲区满后阻塞子进程。
    unawaited(process.stdout.drain<void>().catchError((_) {}));
    unawaited(process.stderr.drain<void>().catchError((_) {}));

    // 500ms 轻量轮询，确保 mpv 内选集/换线/设跳过秒级响应。
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (gen != _generation || _disposed || _isWarmStandby) return;
      _pollState(gen, stateFile);
    });

    unawaited(process.exitCode.then((_) {
      if (gen != _generation) return;
      final wasStandby = _isWarmStandby;
      if (!wasStandby) {
        _pollState(gen, stateFile);
      }
      final closedCallback = wasStandby ? null : _onClosed;
      _clearSession(gen, stateFile, cmdFile, episodesFile);
      closedCallback?.call();
      // 用户关闭播放窗口后，延迟 1.5s 静默预热下一个实例，下次点播继续秒开。
      if (!wasStandby && !_disposed) {
        _rewarmTimer?.cancel();
        _rewarmTimer = Timer(const Duration(milliseconds: 1500), () {
          if (!_disposed && _process == null) {
            unawaited(warmUp(executable));
          }
        });
      }
    }).catchError((_) {
      if (gen == _generation) {
        _clearSession(gen, stateFile, cmdFile, episodesFile);
      }
    }));
  }

  /// 停止当前托管的 mpv 实例并清理临时文件。
  Future<void> stopCurrent() async {
    _rewarmTimer?.cancel();
    _rewarmTimer = null;
    final gen = _generation;
    final process = _process;
    final stateFile = _stateFile;
    final cmdFile = _cmdFile;
    final episodesFile = _episodesFile;
    if (stateFile != null && !_isWarmStandby) {
      _pollState(gen, stateFile, allowCompleted: false);
    }
    _generation++;
    _pollTimer?.cancel();
    _pollTimer = null;
    _process = null;
    _activeExecutable = null;
    _isWarmStandby = false;
    _stateFile = null;
    _cmdFile = null;
    _episodesFile = null;
    _onProgress = null;
    _onCompleted = null;
    _onSelectEpisode = null;
    _onSelectSource = null;
    _onSkipAction = null;
    _onClosed = null;
    if (process != null) {
      try {
        process.kill();
      } catch (_) {}
    }
    _cleanupFiles(stateFile, cmdFile, episodesFile);
  }

  void dispose() {
    _disposed = true;
    unawaited(stopCurrent());
  }

  void _pollState(
    int gen,
    File stateFile, {
    bool allowCompleted = true,
  }) {
    if (gen != _generation || _disposed) return;
    final snapshot = _readSnapshot(stateFile);
    if (snapshot == null) return;

    // 交互指令（选集/换线/设跳过）不依赖 seq 严格相等，只要 reqId 递增就立刻响应。
    if (snapshot.reqId > _lastHandledReqId) {
      _lastHandledReqId = snapshot.reqId;
      final type = snapshot.reqType;
      if ((type.isEmpty || type == 'episode') && snapshot.reqIndex >= 0) {
        _onSelectEpisode?.call(snapshot.reqIndex);
        return;
      }
      if (type == 'source' && snapshot.reqIndex >= 0) {
        _onSelectSource?.call(snapshot.reqIndex);
        return;
      }
      if (type == 'skip_opening' ||
          type == 'skip_ending' ||
          type == 'clear_opening' ||
          type == 'clear_ending') {
        _onSkipAction?.call(type, snapshot.reqPos, snapshot.reqDur);
      }
    }

    if (snapshot.seq != _currentSeq) return;
    if (snapshot.position > Duration.zero) {
      _onProgress?.call(snapshot.position, snapshot.duration);
    }
    if (allowCompleted && snapshot.eof && !_eofNotified) {
      _eofNotified = true;
      _onCompleted?.call();
    }
  }

  void _clearSession(
    int gen,
    File stateFile,
    File cmdFile,
    File episodesFile,
  ) {
    if (gen != _generation) return;
    _pollTimer?.cancel();
    _pollTimer = null;
    _process = null;
    _activeExecutable = null;
    _isWarmStandby = false;
    _stateFile = null;
    _cmdFile = null;
    _episodesFile = null;
    _onProgress = null;
    _onCompleted = null;
    _onSelectEpisode = null;
    _onSelectSource = null;
    _onSkipAction = null;
    _onClosed = null;
    _cleanupFiles(stateFile, cmdFile, episodesFile);
  }

  static void _writeEpisodesFile(
    File target,
    ExternalMpvEpisodeCatalog? catalog,
  ) {
    if (catalog == null) {
      _writeAtomic(
        target,
        '{"title":"","current":-1,"episodes":[],"currentSource":-1,"sources":[]}',
      );
      return;
    }
    _writeAtomic(target, catalog.toJsonString());
  }

  static List<String> _injectSyncOptions(
    List<String> arguments, {
    required String statePath,
    required String cmdPath,
    required String episodesPath,
    required int seq,
  }) {
    final options = <String>[
      '--script-opts-append=xiugou-state=$statePath',
      '--script-opts-append=xiugou-cmd=$cmdPath',
      '--script-opts-append=xiugou-episodes=$episodesPath',
      '--script-opts-append=xiugou-seq=$seq',
    ];
    final separatorIndex = arguments.indexOf('--');
    if (separatorIndex < 0) {
      return [...arguments, ...options];
    }
    return [
      ...arguments.sublist(0, separatorIndex),
      ...options,
      ...arguments.sublist(separatorIndex),
    ];
  }

  static bool _writeAtomic(File target, String content) {
    try {
      final tmp = File('${target.path}.tmp');
      tmp.writeAsStringSync(content, flush: true);
      if (target.existsSync()) {
        target.deleteSync();
      }
      tmp.renameSync(target.path);
      return true;
    } catch (_) {
      return false;
    }
  }

  static ExternalMpvProgressSnapshot? _readSnapshot(File file) {
    try {
      if (!file.existsSync()) return null;
      final raw = file.readAsStringSync().trim();
      if (raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final seq = (decoded['seq'] as num?)?.toInt() ?? 0;
      final posSec = (decoded['pos'] as num?)?.toDouble() ?? 0;
      final durSec = (decoded['dur'] as num?)?.toDouble() ?? 0;
      final eof = decoded['eof'] == true;
      final reqId = (decoded['reqId'] as num?)?.toInt() ?? 0;
      final reqType = (decoded['reqType'] as String?) ?? '';
      final reqIndex = (decoded['reqIndex'] as num?)?.toInt() ?? -1;
      final reqPosSec = (decoded['reqPos'] as num?)?.toDouble() ?? posSec;
      final reqDurSec = (decoded['reqDur'] as num?)?.toDouble() ?? durSec;
      return ExternalMpvProgressSnapshot(
        seq: seq,
        position: Duration(milliseconds: (posSec * 1000).round()),
        duration: Duration(milliseconds: (durSec * 1000).round()),
        eof: eof,
        reqId: reqId,
        reqType: reqType,
        reqIndex: reqIndex,
        reqPos: Duration(milliseconds: (reqPosSec * 1000).round()),
        reqDur: Duration(milliseconds: (reqDurSec * 1000).round()),
      );
    } catch (_) {
      return null;
    }
  }

  static void _cleanupFiles(
    File? stateFile,
    File? cmdFile,
    File? episodesFile,
  ) {
    for (final file in [stateFile, cmdFile, episodesFile]) {
      if (file == null) continue;
      try {
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
      try {
        final tmp = File('${file.path}.tmp');
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
    }
  }

  /// 启动时清理上次异常退出残留的 `xiugou_mpv_*` 临时同步文件。
  static void _cleanupStaleTempFiles() {
    try {
      final dir = Directory.systemTemp;
      final cutoff = DateTime.now().subtract(const Duration(hours: 6));
      for (final entity in dir.listSync(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isNotEmpty
            ? entity.uri.pathSegments.last
            : '';
        if (!name.startsWith('xiugou_mpv_')) continue;
        if (name.contains('_${pid}_')) continue;
        try {
          if (entity.lastModifiedSync().isBefore(cutoff)) {
            entity.deleteSync();
          }
        } catch (_) {}
      }
    } catch (_) {
      // 忽略临时目录遍历异常。
    }
  }
}
