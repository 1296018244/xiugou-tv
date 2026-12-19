/// 外部播放器的参数协议；通用模式仅传递播放地址。
enum ExternalPlayerKind { generic, mpv, vlc }

class ExternalPlayerSettings {
  static const ExternalPlayerSettings defaults = ExternalPlayerSettings();

  final String executablePath;
  final ExternalPlayerKind kind;
  final bool autoLaunch;

  const ExternalPlayerSettings({
    this.executablePath = '',
    this.kind = ExternalPlayerKind.generic,
    this.autoLaunch = false,
  });

  /// 仅表示已填写路径；路径合法性与文件存在性由启动器检查。
  bool get isConfigured => executablePath.trim().isNotEmpty;

  ExternalPlayerSettings copyWith({
    String? executablePath,
    ExternalPlayerKind? kind,
    bool? autoLaunch,
  }) =>
      ExternalPlayerSettings(
        executablePath: executablePath ?? this.executablePath,
        kind: kind ?? this.kind,
        autoLaunch: autoLaunch ?? this.autoLaunch,
      );

  /// 兼容旧设置中缺失的字段；非法类型与未知协议分别回退到默认值。
  factory ExternalPlayerSettings.fromJson(Object? json) {
    if (json is! Map) return defaults;
    final path = json['executablePath'];
    return ExternalPlayerSettings(
      executablePath: path is String ? path : '',
      kind: switch (json['kind']) {
        'mpv' => ExternalPlayerKind.mpv,
        'vlc' => ExternalPlayerKind.vlc,
        _ => ExternalPlayerKind.generic,
      },
      autoLaunch: json['autoLaunch'] == true,
    );
  }

  Map<String, dynamic> toJson() => {
        'executablePath': executablePath,
        'kind': kind.name,
        'autoLaunch': autoLaunch,
      };

  @override
  bool operator ==(Object other) =>
      other is ExternalPlayerSettings &&
      other.executablePath == executablePath &&
      other.kind == kind &&
      other.autoLaunch == autoLaunch;

  @override
  int get hashCode => Object.hash(executablePath, kind, autoLaunch);
}
