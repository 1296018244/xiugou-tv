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
    final candidate = '$exeDir${Platform.pathSeparator}mpv${Platform.pathSeparator}mpv.exe';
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

class ExternalMpvProgressSnapshot {
  final Duration position;
  final Duration duration;
  final bool eof;

  const ExternalMpvProgressSnapshot({
    required this.position,
    required this.duration,
    required this.eof,
  });
}

/// 管理单实例外部/内置 mpv 进程，并通过轻量状态文件同步观看进度与播完信号。
class ExternalMpvBridge {
  Process? _process;
  Timer? _pollTimer;
  File? _stateFile;
  int _generation = 0;
  bool _eofNotified = false;
  bool _disposed = false;
  void Function(Duration position, Duration duration)? _onProgress;
  void Function()? _onCompleted;

  bool get isRunning => _process != null;

  /// 启动新的 mpv 实例；若已有旧实例正在运行，先读取其最后状态并平滑结束。
  Future<void> launchManaged({
    required String executable,
    required List<String> arguments,
    required void Function(Duration position, Duration duration) onProgress,
    required void Function() onCompleted,
  }) async {
    if (_disposed) return;
    await stopCurrent();
    if (_disposed) return;

    final gen = ++_generation;
    _eofNotified = false;
    _onProgress = onProgress;
    _onCompleted = onCompleted;

    final statePath =
        '${Directory.systemTemp.path}${Platform.pathSeparator}xiugou_mpv_state_${pid}_$gen.json';
    final stateFile = File(statePath);
    _stateFile = stateFile;

    final managedArgs = _injectStateOption(arguments, statePath);
    final process = await Process.start(executable, managedArgs);
    if (_disposed || gen != _generation) {
      process.kill();
      _cleanupStateFile(stateFile);
      return;
    }

    _process = process;
    // 消费标准输出/错误流，避免 Windows 管道缓冲区满后阻塞子进程。
    unawaited(process.stdout.drain<void>().catchError((_) {}));
    unawaited(process.stderr.drain<void>().catchError((_) {}));

    _pollTimer = Timer.periodic(const Duration(milliseconds: 2500), (_) {
      if (gen != _generation || _disposed) return;
      _pollState(gen, stateFile);
    });

    unawaited(process.exitCode.then((_) {
      if (gen != _generation) return;
      _pollState(gen, stateFile);
      _clearSession(gen, stateFile);
    }).catchError((_) {
      if (gen == _generation) {
        _clearSession(gen, stateFile);
      }
    }));
  }

  /// 停止当前托管的 mpv 实例并清理状态文件。
  Future<void> stopCurrent() async {
    final gen = _generation;
    final process = _process;
    final stateFile = _stateFile;
    if (stateFile != null) {
      _pollState(gen, stateFile, allowCompleted: false);
    }
    _generation++;
    _pollTimer?.cancel();
    _pollTimer = null;
    _process = null;
    _stateFile = null;
    _onProgress = null;
    _onCompleted = null;
    if (process != null) {
      try {
        process.kill();
      } catch (_) {}
    }
    if (stateFile != null) {
      _cleanupStateFile(stateFile);
    }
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
    if (snapshot.position > Duration.zero) {
      _onProgress?.call(snapshot.position, snapshot.duration);
    }
    if (allowCompleted && snapshot.eof && !_eofNotified) {
      _eofNotified = true;
      _onCompleted?.call();
    }
  }

  void _clearSession(int gen, File stateFile) {
    if (gen != _generation) return;
    _pollTimer?.cancel();
    _pollTimer = null;
    _process = null;
    _stateFile = null;
    _onProgress = null;
    _onCompleted = null;
    _cleanupStateFile(stateFile);
  }

  static List<String> _injectStateOption(
    List<String> arguments,
    String statePath,
  ) {
    final option = '--script-opts-append=xiugou-state=$statePath';
    final separatorIndex = arguments.indexOf('--');
    if (separatorIndex < 0) {
      return [...arguments, option];
    }
    return [
      ...arguments.sublist(0, separatorIndex),
      option,
      ...arguments.sublist(separatorIndex),
    ];
  }

  static ExternalMpvProgressSnapshot? _readSnapshot(File file) {
    try {
      if (!file.existsSync()) return null;
      final raw = file.readAsStringSync().trim();
      if (raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final posSec = (decoded['pos'] as num?)?.toDouble() ?? 0;
      final durSec = (decoded['dur'] as num?)?.toDouble() ?? 0;
      final eof = decoded['eof'] == true;
      return ExternalMpvProgressSnapshot(
        position: Duration(milliseconds: (posSec * 1000).round()),
        duration: Duration(milliseconds: (durSec * 1000).round()),
        eof: eof,
      );
    } catch (_) {
      return null;
    }
  }

  static void _cleanupStateFile(File file) {
    try {
      if (file.existsSync()) file.deleteSync();
    } catch (_) {}
    try {
      final tmp = File('${file.path}.tmp');
      if (tmp.existsSync()) tmp.deleteSync();
    } catch (_) {}
  }
}
