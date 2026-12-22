part of 'app.dart';

final externalPlayerLauncherProvider =
    Provider<ExternalPlayerLauncher>((ref) => ExternalPlayerLauncher());

final externalMpvBridgeProvider = Provider<ExternalMpvBridge>((ref) {
  final bridge = ExternalMpvBridge();
  ref.onDispose(bridge.dispose);
  return bridge;
});

final _externalPlaybackCompletedSpecProvider =
    StateProvider<MediaPlaySpec?>((ref) => null);

final _externalEpisodeSwitchRequestProvider =
    StateProvider<({MediaPlaySpec spec, int index, int nonce})?>((ref) => null);
int _externalEpisodeSwitchNonce = 0;

final _externalSourceSwitchRequestProvider =
    StateProvider<({MediaPlaySpec spec, int sourceIndex, int nonce})?>(
        (ref) => null);
int _externalSourceSwitchNonce = 0;

/// 应用启动后静默预热内置/外部 mpv，消除首次点播的冷启动等待。
final _warmUpExternalMpvProvider = Provider<void Function()>((ref) {
  return () {
    final settings = resolveEffectiveExternalPlayer(
      ref.read(settingsRepositoryProvider).playerSettings.externalPlayer,
    );
    if (!settings.isConfigured ||
        !settings.autoLaunch ||
        settings.kind != ExternalPlayerKind.mpv) {
      return;
    }
    unawaited(
      ref.read(externalMpvBridgeProvider).warmUp(settings.executablePath),
    );
  };
});

typedef PlaybackExternalConfirmation = Future<bool> Function(
    List<String> warnings);

final launchExternalPlaybackProvider =
    Provider<Future<void> Function(PlaybackExternalConfirmation)>(
        (ref) => (confirm) => _launchExternalPlayback(ref, confirm));

final _launchDirectExternalPlaybackProvider = Provider<
    Future<void> Function(
      MediaPlaySpec spec, {
      Duration startPosition,
      PlaybackSession? session,
    })>(
  (ref) => (
    spec, {
    Duration startPosition = Duration.zero,
    PlaybackSession? session,
  }) =>
      _launchDirectExternalPlayback(
        ref,
        spec,
        startPosition: startPosition,
        sessionOverride: session,
      ),
);

MediaPlaySpec? _lastAutoExternalSpec;

final _autoLaunchExternalPlaybackProvider = Provider<void Function()>((ref) {
  return () {
    final spec = ref.read(activePlaySpecProvider);
    if (spec == null || spec.isLive) {
      _lastAutoExternalSpec = null;
      return;
    }
    if (identical(_lastAutoExternalSpec, spec)) return;
    final settings = resolveEffectiveExternalPlayer(
      ref.read(settingsRepositoryProvider).playerSettings.externalPlayer,
    );
    if (!settings.isConfigured || !settings.autoLaunch) return;
    if (_sourceChangeBlocked(ref) ||
        ref.read(playbackIntentProvider) != null) {
      return;
    }
    _lastAutoExternalSpec = spec;
    Future<void>.microtask(() {
      if (!identical(ref.read(activePlaySpecProvider), spec)) return;
      unawaited(ref.read(launchExternalPlaybackProvider)((_) async => true));
    });
  };
});

/// 清洗传给 mpv 的剧集标题，去除网盘体积/扩展名/画质/日期乱码并规范化集号，提高弹幕自动匹配率。
String? _cleanExternalTitle(MediaPlaySpec spec, PlaybackSession? session) {
  String cleanPart(String raw) {
    var text = raw.trim();
    if (text.isEmpty) return '';
    text = text.replaceAll(
      RegExp(
        r'\[[^\]]*(?:GB|MB|KB|4K|1080P|2160P|HDR|HEVC|H265|H264)[^\]]*\]',
        caseSensitive: false,
      ),
      ' ',
    );
    text = text.replaceAll(
      RegExp(r'\.(?:mp4|mkv|avi|ts|flv|mov|webm)\b', caseSensitive: false),
      ' ',
    );
    text = text.replaceAll(
      RegExp(
        r'[（(][^）)]*(?:夸|原|画质|网盘|线路|备|4K|1080|蓝光|超清|高清)[^）)]*[）)]',
        caseSensitive: false,
      ),
      ' ',
    );
    // 去掉常见的纯日期串（如 2026-12-12 / 2026.10.1）与网盘拼音/画质碎片
    text = text.replaceAll(
      RegExp(r'\b20\d{2}[.\-/]\d{1,2}[.\-/]\d{1,2}\b'),
      ' ',
    );
    text = text.replaceAll(
      RegExp(r'\b(?:4K|2160P|1080P|720P|HDR|HEVC|H265|H264|WEB-DL|BluRay)\b',
          caseSensitive: false),
      ' ',
    );
    text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return text;
  }

  if (!spec.isLive &&
      session != null &&
      session.index >= 0 &&
      session.index < session.episodes.length) {
    final vodName = cleanPart(session.item.name);
    final rawEp = session.episodes[session.index].name;
    final epName = cleanPart(rawEp);
    final isVarietyPart = RegExp(r'第?\s*\d+\s*期|先导|特辑|加更|纯享|彩蛋')
        .hasMatch(rawEp);
    final epMatch = RegExp(
      r'(?:第\s*(\d{1,4})\s*[集话話回]|S\d{1,2}E(\d{1,4})|\bEP?(\d{1,4})\b|^(\d{1,4})$)',
      caseSensitive: false,
    ).firstMatch(epName);
    final epNumStr = epMatch == null
        ? null
        : (epMatch.group(1) ??
            epMatch.group(2) ??
            epMatch.group(3) ??
            epMatch.group(4));
    final epNum = epNumStr == null ? null : int.tryParse(epNumStr);
    if (vodName.isNotEmpty && epNum != null && epNum > 0 && !isVarietyPart) {
      return '$vodName 第$epNum集';
    }
    final effectiveEp = epName.isNotEmpty ? epName : rawEp.trim();
    if (vodName.isNotEmpty && effectiveEp.isNotEmpty) {
      if (effectiveEp.contains(vodName)) return effectiveEp;
      return '$vodName $effectiveEp';
    }
    if (vodName.isNotEmpty) return vodName;
  }
  final rawTitle = spec.title?.trim();
  if (rawTitle == null || rawTitle.isEmpty) return null;
  final cleaned = cleanPart(rawTitle);
  return cleaned.isNotEmpty ? cleaned : rawTitle;
}

Future<void> _bringAppWindowToFront() async {
  try {
    await windowManager.show();
    await windowManager.focus();
  } catch (_) {
    // 忽略窗口聚焦异常。
  }
}

ExternalMpvEpisodeCatalog? _buildEpisodeCatalog(
  MediaPlaySpec spec,
  PlaybackSession? session,
) {
  if (spec.isLive || session == null || session.episodes.isEmpty) return null;
  return ExternalMpvEpisodeCatalog(
    title: session.item.name.trim(),
    currentIndex: session.index,
    episodes: [
      for (final ep in session.episodes) ep.name.trim(),
    ],
    currentSourceIndex: session.sourceIndex,
    sources: [
      for (final src in session.sources) src.name.trim(),
    ],
  );
}

Future<int?> _applyExternalSkipAction(
  Ref ref, {
  required String action,
  required Duration pos,
  required Duration dur,
}) async {
  final session = ref.read(activePlaybackSessionProvider);
  if (session == null) return null;
  final repository = ref.read(settingsRepositoryProvider);
  final preferences = repository.playSkipPreferences;
  final entry = preferences.entryFor(session.item.id);
  final now = DateTime.now().millisecondsSinceEpoch;
  final newest = preferences.items.values
      .fold<int>(0, (acc, item) => item.updatedAt > acc ? item.updatedAt : acc);
  final stamp = now > newest ? now : newest + 1;

  if (action == 'clear_opening' || action == 'clear_ending') {
    final ending = action == 'clear_ending';
    if (entry == null) return ending ? 0 : null;
    final next = entry.copyWith(
      openingMs: ending ? null : 0,
      endingMs: ending ? 0 : null,
      updatedAt: stamp,
    );
    await repository
        .updatePlaySkipPreferences(preferences.upsert(session.item.id, next));
    return ending ? 0 : null;
  }

  final ending = action == 'skip_ending';
  final decision = assessSkipMarker(
    positionMs: pos.inMilliseconds,
    durationMs: dur.inMilliseconds,
    openingMs: entry?.openingMs ?? 0,
    endingMs: entry?.endingMs ?? 0,
    side: ending ? SkipMarkerSide.ending : SkipMarkerSide.opening,
  );
  if (!decision.allowed) return null;
  final valueMs = decision.valueMs;
  final next = (entry ?? const PlaySkipEntry()).copyWith(
    openingMs: ending ? null : valueMs,
    endingMs: ending ? valueMs : null,
    updatedAt: stamp,
  );
  final nextPrefs = preferences.enabled
      ? preferences.upsert(session.item.id, next)
      : preferences.copyWith(enabled: true).upsert(session.item.id, next);
  await repository.updatePlaySkipPreferences(nextPrefs);
  return ending ? valueMs : null;
}

ExternalPlayerLauncher _buildManagedMpvLauncher(
  Ref ref, {
  required MediaPlaySpec spec,
  required MediaPlaySpec launchSpec,
  required PlaybackSession? session,
  required Duration startPosition,
  required int endingSkipMs,
  required bool clearSpecOnClose,
}) {
  final bridge = ref.read(externalMpvBridgeProvider);
  var activeEndingSkipMs = endingSkipMs;
  var seenBeforeEnding = false;
  var completedTriggered = false;

  void triggerCompleted() {
    if (completedTriggered || spec.isLive) return;
    if (!identical(ref.read(activePlaySpecProvider), spec)) return;
    completedTriggered = true;
    ref.read(_externalPlaybackCompletedSpecProvider.notifier).state = spec;
  }

  return ExternalPlayerLauncher(
    start: (executable, arguments) => bridge.launchManaged(
      executable: executable,
      arguments: arguments,
      url: launchSpec.url,
      title: launchSpec.title,
      startPosition: startPosition,
      headers: launchSpec.headers ?? const <String, String>{},
      subtitles: [
        for (final sub in launchSpec.subtitles)
          if (sub.uri.toString().isNotEmpty) sub.uri.toString(),
      ],
      catalog: _buildEpisodeCatalog(spec, session),
      onProgress: (position, duration) {
        if (!identical(ref.read(activePlaySpecProvider), spec)) return;
        unawaited(
          ref.read(playbackHistoryTrackerProvider).updateExternalProgress(
                position,
                duration,
              ),
        );
        if (!spec.isLive && activeEndingSkipMs > 0 && duration > Duration.zero) {
          final endAt = duration - Duration(milliseconds: activeEndingSkipMs);
          if (endAt > Duration.zero) {
            if (position < endAt) {
              seenBeforeEnding = true;
            } else if (seenBeforeEnding) {
              triggerCompleted();
            }
          }
        }
      },
      onCompleted: triggerCompleted,
      onSelectEpisode: (episodeIndex) {
        if (spec.isLive) return;
        if (!identical(ref.read(activePlaySpecProvider), spec)) return;
        ref.read(_externalEpisodeSwitchRequestProvider.notifier).state = (
          spec: spec,
          index: episodeIndex,
          nonce: ++_externalEpisodeSwitchNonce,
        );
      },
      onSelectSource: (sourceIndex) {
        if (spec.isLive) return;
        if (!identical(ref.read(activePlaySpecProvider), spec)) return;
        ref.read(_externalSourceSwitchRequestProvider.notifier).state = (
          spec: spec,
          sourceIndex: sourceIndex,
          nonce: ++_externalSourceSwitchNonce,
        );
      },
      onSkipAction: (action, pos, dur) {
        if (spec.isLive) return;
        if (!identical(ref.read(activePlaySpecProvider), spec)) return;
        unawaited(
          _applyExternalSkipAction(ref, action: action, pos: pos, dur: dur)
              .then((updatedEndingMs) {
            if (updatedEndingMs != null) {
              activeEndingSkipMs = updatedEndingMs;
              seenBeforeEnding = false;
            }
          }).catchError((_) {}),
        );
      },
      onClosed: () {
        if (clearSpecOnClose &&
            identical(ref.read(activePlaySpecProvider), spec)) {
          ref.read(activePlaySpecProvider.notifier).state = null;
        }
        unawaited(_bringAppWindowToFront());
      },
    ),
  );
}

Future<void> _launchDirectExternalPlayback(
  Ref ref,
  MediaPlaySpec spec, {
  Duration startPosition = Duration.zero,
  PlaybackSession? sessionOverride,
}) async {
  final settingsRepo = ref.read(settingsRepositoryProvider);
  final playerSettings = settingsRepo.playerSettings;
  final rawSettings = playerSettings.externalPlayer;
  final settings = resolveEffectiveExternalPlayer(rawSettings);
  if (!settings.isConfigured) return;
  final isBundled = !rawSettings.isConfigured && settings.isConfigured;

  final session = sessionOverride ?? ref.read(activePlaybackSessionProvider);
  final skipPrefs = settingsRepo.playSkipPreferences;
  final skipEntry = (!spec.isLive && skipPrefs.enabled && session != null)
      ? skipPrefs.entryFor(session.item.id)
      : null;

  var effectiveStart = startPosition;
  if (!spec.isLive &&
      effectiveStart <= Duration.zero &&
      skipEntry != null &&
      skipEntry.openingMs > 0) {
    effectiveStart = Duration(milliseconds: skipEntry.openingMs);
  }

  final launchSpec = spec.copyWith(
    title: _cleanExternalTitle(spec, session),
    headers: withBrowserHeaderFallbacks(
      spec.headers,
      spec.url,
      enabled: playerSettings.browserHeaders,
    ),
  );
  final launcher = settings.kind == ExternalPlayerKind.mpv
      ? _buildManagedMpvLauncher(
          ref,
          spec: spec,
          launchSpec: launchSpec,
          session: session,
          startPosition: effectiveStart,
          endingSkipMs: skipEntry?.endingMs ?? 0,
          clearSpecOnClose: true,
        )
      : ref.read(externalPlayerLauncherProvider);
  bool isCurrent() => identical(ref.read(activePlaySpecProvider), spec);
  try {
    final plan = launcher.buildPlan(
      settings: settings,
      spec: launchSpec,
      position: effectiveStart,
    );
    final started = await launcher.launch(plan, isCurrent: isCurrent);
    if (!started || !isCurrent()) return;
    ref.read(autoLineSwitchProvider).disarm();
    ref.read(lineSwitchNoticeProvider.notifier).state =
        settings.kind == ExternalPlayerKind.mpv
            ? (isBundled
                ? '已直通启动内置 mpv（原地切集 + 进度同步 + 自动连播）'
                : '已直通启动外部 mpv（原地切集 + 进度同步 + 自动连播）')
            : '已直通启动外部播放器';
  } on ExternalPlayerLaunchException catch (error) {
    if (isCurrent()) {
      ref.read(lineSwitchNoticeProvider.notifier).state = error.message;
    }
  } catch (_) {
    if (isCurrent()) {
      ref.read(lineSwitchNoticeProvider.notifier).state =
          '无法启动外部播放器，请检查播放设置中的程序路径';
    }
  }
}

Future<void> _launchExternalPlayback(
    Ref ref, PlaybackExternalConfirmation confirm) async {
  final spec = ref.read(activePlaySpecProvider);
  if (spec == null || spec.embyId != null ||
      _sourceChangeBlocked(ref) ||
      ref.read(playbackIntentProvider) != null) {
    return;
  }
  final settingsRepo = ref.read(settingsRepositoryProvider);
  final playerSettings = settingsRepo.playerSettings;
  final rawSettings = playerSettings.externalPlayer;
  final settings = resolveEffectiveExternalPlayer(rawSettings);
  final isBundled = !rawSettings.isConfigured && settings.isConfigured;
  final session = ref.read(activePlaybackSessionProvider);
  final skipPrefs = settingsRepo.playSkipPreferences;
  final skipEntry = (!spec.isLive && skipPrefs.enabled && session != null)
      ? skipPrefs.entryFor(session.item.id)
      : null;
  final launchSpec = spec.copyWith(
    title: _cleanExternalTitle(spec, session),
    headers: withBrowserHeaderFallbacks(
      spec.headers,
      spec.url,
      enabled: playerSettings.browserHeaders,
    ),
  );
  if (!settings.isConfigured) {
    ref.read(settingsPageOpenProvider.notifier).state = true;
    ref.read(lineSwitchNoticeProvider.notifier).state =
        '请在「播放设置 → 第三方播放器」中选择播放器程序';
    return;
  }
  final owner = _SourceChangeOwner(ref, PlaybackSourceChangeKind.external);
  final engine = ref.read(playerEngineProvider);
  final engineSpec = engine.currentSpec;
  var effectiveStart = engine.position;
  if (!spec.isLive &&
      effectiveStart <= Duration.zero &&
      skipEntry != null &&
      skipEntry.openingMs > 0) {
    effectiveStart = Duration(milliseconds: skipEntry.openingMs);
  }
  final launcher = settings.kind == ExternalPlayerKind.mpv
      ? _buildManagedMpvLauncher(
          ref,
          spec: spec,
          launchSpec: launchSpec,
          session: session,
          startPosition: effectiveStart,
          endingSkipMs: skipEntry?.endingMs ?? 0,
          clearSpecOnClose: false,
        )
      : ref.read(externalPlayerLauncherProvider);
  var handedOff = false;
  bool isCurrent() =>
      owner.isCurrent &&
      identical(ref.read(activePlaySpecProvider), spec) &&
      identical(engine.currentSpec, engineSpec) &&
      ref.read(settingsRepositoryProvider).playerSettings.externalPlayer ==
          rawSettings &&
      ref.read(settingsRepositoryProvider).playerSettings.browserHeaders ==
          playerSettings.browserHeaders;
  try {
    owner.status(isBundled ? '正在准备内置 mpv…' : '正在准备外部播放器…');
    var hdrStream = false;
    if (playerSettings.colorHdr.externalMpvHdrPassthrough) {
      try {
        hdrStream = engine.videoColorInfoNotifier.value?.isHdr ?? false;
      } on UnimplementedError {
        hdrStream = false;
      }
    }
    final hdrPassthrough =
        playerSettings.colorHdr.externalMpvHdrPassthrough && hdrStream;
    var plan = launcher.buildPlan(
      settings: settings,
      spec: launchSpec,
      position: effectiveStart,
      hdrPassthrough: hdrPassthrough,
    );
    if (plan.warnings.isNotEmpty) {
      owner.status('等待确认外部播放器…');
      final accepted = await owner.wait(confirm(plan.warnings));
      if (!accepted || !isCurrent()) return;
      // The internal video keeps playing while the confirmation is open.
      plan = launcher.buildPlan(
        settings: settings,
        spec: launchSpec,
        position: engine.position,
        hdrPassthrough: hdrPassthrough,
      );
    }
    if (!isCurrent()) return;
    owner.status(isBundled ? '正在启动内置 mpv…' : '正在启动外部播放器…');
    final started =
        await owner.wait(launcher.launch(plan, isCurrent: isCurrent));
    if (!started || !isCurrent()) return;
    handedOff = true;
    ref.read(autoLineSwitchProvider).disarm();
    try {
      await owner.wait(engine.runtimeType == MpvPlayerEngine
          ? engine.pauseForExternalPlayback()
          : engine.pause());
      if (!isCurrent()) return;
      await owner.wait(ref.read(playbackHistoryTrackerProvider).flush());
      if (!isCurrent()) return;
      ref.read(lineSwitchNoticeProvider.notifier).state =
          settings.kind == ExternalPlayerKind.mpv
              ? (isBundled
                  ? '已启动内置 mpv 播放，已开启进度同步与自动连播'
                  : '已启动外部 mpv 播放，已开启进度同步与自动连播')
              : '已启动外部播放器，内置播放已暂停；外部播放进度不会回传';
    } catch (_) {
      if (isCurrent()) {
        ref.read(lineSwitchNoticeProvider.notifier).state =
            '已启动外部播放器，请手动暂停内置播放';
      }
    }
  } on PlaybackSourceCancelled {
    // Cancellation must not act on a newer playback or its notices.
  } on ExternalPlayerLaunchException catch (error) {
    if (isCurrent()) {
      ref.read(lineSwitchNoticeProvider.notifier).state = error.message;
    }
  } catch (_) {
    if (isCurrent()) {
      ref.read(lineSwitchNoticeProvider.notifier).state =
          '无法启动外部播放器，请检查播放设置中的程序路径';
    }
  } finally {
    owner.dispose(rearm: !handedOff);
  }
}

Future<bool> _confirmExternalPlayback(
    BuildContext context, WidgetRef ref, List<String> warnings) async {
  final token = ref.read(playbackSourceChangeProvider)?.cancelToken;
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = AppDialogRoute<bool>(
    context: context,
    builder: (dialogContext) => CurtainDialog(
      title: '使用外部播放器',
      width: 440,
      onClose: () => Navigator.of(dialogContext).pop(false),
      body: Text('${warnings.join('\n\n')}\n\n是否继续打开？'),
      actions: [
        CurtainButton(
          variant: CurtainButtonVariant.secondary,
          onPressed: () => Navigator.of(dialogContext).pop(false),
          label: '取消',
        ),
        CurtainButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          label: '继续打开',
        ),
      ],
    ),
  );
  token?.onCancel(() {
    if (route.isActive) navigator.removeRoute(route);
  });
  return await navigator.push(route) ?? false;
}

bool _isAutoManagedExternalMpvActive(WidgetRef ref) {
  final settings = resolveEffectiveExternalPlayer(
    ref.read(settingsRepositoryProvider).playerSettings.externalPlayer,
  );
  return settings.isConfigured &&
      settings.autoLaunch &&
      settings.kind == ExternalPlayerKind.mpv;
}

Widget _buildExternalMpvStatusPage({
  required BuildContext context,
  required WidgetRef ref,
  required MediaPlaySpec spec,
  required PlaybackSession? session,
}) {
  final title = (session != null &&
          session.index >= 0 &&
          session.index < session.episodes.length)
      ? '${session.item.name} · ${session.episodes[session.index].name}'
      : (spec.title ?? '正在播放');
  final subtitle = session != null && session.sourceName.isNotEmpty
      ? '线路：${session.sourceName}  ·  快捷键：E 选集 / Shift+E 换线 / Ctrl+1,2 设片头片尾'
      : '快捷键：F1~F7 切画质 / F12 性能面板';
  final hasNext = session != null && session.hasNext;
  final theme = Theme.of(context);
  return Scaffold(
    backgroundColor: const Color(0xFF101318),
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.smart_display_rounded,
                size: 52,
                color: Color(0xFF60A5FA),
              ),
              const SizedBox(height: 16),
              Text(
                '正在使用内置 mpv 播放',
                style: theme.textTheme.titleMedium?.copyWith(
                  color: Colors.white70,
                  letterSpacing: 0.4,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                title,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleLarge?.copyWith(
                  color: Colors.white,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                subtitle,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: Colors.white54,
                ),
              ),
              const SizedBox(height: 28),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton.icon(
                    onPressed: () {
                      final focused =
                          ref.read(externalMpvBridgeProvider).focusWindow();
                      if (!focused) {
                        unawaited(
                          ref.read(_launchDirectExternalPlaybackProvider)(
                            spec,
                            session: session,
                          ),
                        );
                      }
                    },
                    icon: const Icon(Icons.open_in_new_rounded, size: 18),
                    label: const Text('唤回 mpv 窗口'),
                  ),
                  if (hasNext)
                    OutlinedButton.icon(
                      onPressed: () => unawaited(
                        _handleEpisodeSwitch(context, ref, session.index + 1),
                      ),
                      icon: const Icon(Icons.skip_next_rounded, size: 18),
                      label: const Text('下一集'),
                    ),
                  OutlinedButton.icon(
                    onPressed: () {
                      unawaited(ref.read(externalMpvBridgeProvider).stopCurrent());
                      ref.read(activePlaySpecProvider.notifier).state = null;
                    },
                    icon: const Icon(Icons.arrow_back_rounded, size: 18),
                    label: const Text('停止并返回'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
