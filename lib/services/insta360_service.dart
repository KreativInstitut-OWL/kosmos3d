import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'capture_coordinator.dart';

/// One Insta360 camera (X6) on the rig. Starts and stops together with the
/// GoPros over Bluetooth; its Wi-Fi is only used to copy files. The native
/// side is android/app/src/insta360; builds without the SDK report
/// [available] = false and nothing of this is shown.
class Insta360Service extends ChangeNotifier {
  Insta360Service({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('kosmos/insta360') {
    instance = this;
    _channel.setMethodCallHandler(_fromCamera);
    _load();
  }

  /// For the rig built in GoProService, which has no BuildContext.
  static Insta360Service? instance;

  final MethodChannel _channel;
  bool available = false, connected = false, busy = false;
  String? name, model, error;

  /// Recording right now, and all settings of the current mode.
  bool recording = false;
  List<InstaParam> params = const [];
  int? battery, freeBytes;

  /// What is happening now, and how far a copy is (0 to 1).
  String status = '';
  double? progress;
  String? _id;
  double _done = 0;
  int _files = 0;

  Future<void> _load() async {
    try {
      available = await _channel.invokeMethod<bool>('available') ?? false;
    } on MissingPluginException {
      return; // iOS, desktop
    } on PlatformException {
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    _id = prefs.getString('insta360_id');
    name = prefs.getString('insta360_name');
    notifyListeners();
  }

  Future<void> _fromCamera(MethodCall call) async {
    switch (call.method) {
      case 'disconnected':
        connected = false;
        error = 'The connection to the Insta360 was lost';
        notifyListeners();
      case 'progress':
        final total = (call.arguments['total'] as num).toDouble();
        final part = total == 0 ? 0 : (call.arguments['done'] as num) / total;
        progress = (_done + part) / _files;
        notifyListeners();
    }
  }

  Future<T?> _call<T>(String method, [Map<String, Object?>? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on PlatformException catch (e) {
      throw StateError(e.message ?? e.code);
    }
  }

  /// Runs one user action; its failure is kept in [error] and shown.
  Future<bool> _action(String text, Future<void> Function() body) async {
    if (busy) return false;
    busy = true;
    error = null;
    status = text;
    notifyListeners();
    try {
      await body();
      return true;
    } catch (e) {
      error = describeError(e);
      return false;
    } finally {
      busy = false;
      status = '';
      progress = null;
      notifyListeners();
    }
  }

  /// Cameras in reach: {Bluetooth id: name}.
  Future<Map<String, String>> scan() async {
    final result = <String, String>{};
    await _action('Searching for the Insta360', () async {
      for (final camera in await _call<List>('scan') ?? const []) {
        result[camera['id'] as String] = camera['name'] as String;
      }
      if (result.isEmpty) {
        throw StateError(
          'No Insta360 found. Switch it on and close the Insta360 app.',
        );
      }
    });
    return result;
  }

  void _setRecording(bool on) {
    recording = on;
    notifyListeners();
  }

  bool get known => _id != null;

  Future<bool> connect([String? id, String? label]) =>
      _action('Connecting. Confirm on the camera if it asks.', () async {
        final target = id ?? _id ?? (throw StateError('Search first'));
        _read(await _call<Map>('connect', {'id': target}));
        _id = target;
        name = label ?? name ?? model;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('insta360_id', target);
        await prefs.setString('insta360_name', name ?? 'Insta360');
      });

  void _read(Map? s) {
    connected = true;
    model = s?['model'] as String?;
    battery = s?['battery'] as int?;
    freeBytes = s?['free'] as int?;
    recording = s?['recording'] as bool? ?? false;
  }

  Future<void> refresh() =>
      _action('', () async => _read(await _call<Map>('status')));

  /// How many cameras this adds to the rig.
  int get count => connected ? 1 : 0;

  void _readParams(List? raw) => params = [
    for (final p in raw ?? const [])
      InstaParam(p['name'] as String, p['value'] as String, [
        for (final o in p['options'] as List) '$o',
      ]),
  ];

  Future<void> loadParams() => _action('Reading the settings', () async {
    _read(await _call<Map>('status'));
    _readParams(await _call<List>('params'));
  });

  Future<bool> setParam(String name, String value) =>
      _action('Applying the setting', () async {
        _readParams(
          await _call<List>('setParam', {'name': name, 'value': value}),
        );
      });

  /// Record or stop from the camera's own panel, outside a project.
  Future<bool> record(bool on) =>
      _action(on ? 'Starting' : 'Stopping', () async {
        await _call<bool>(on ? 'start' : 'stop');
        _read(await _call<Map>('status'));
      });

  Future<bool> powerOff() => _action('Switching off', () async {
    await _call<bool>('powerOff');
    connected = recording = false;
  });

  Future<void> disconnect() => _action('Disconnecting', () async {
    await _call<bool>('disconnect');
    connected = false;
  });

  Future<void> forget() async {
    if (connected) await disconnect();
    _id = name = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('insta360_id');
    await prefs.remove('insta360_name');
    notifyListeners();
  }

  /// Copies all recordings that are not here yet to
  /// Download/KOSMOS3D/[project]/Insta360. Nothing is deleted on the camera.
  Future<int?> copyFiles(String project) async {
    var copied = 0;
    _stopCopy = false;
    final prefs = await SharedPreferences.getInstance();
    final have = {...?prefs.getStringList('insta360_copied')};
    final ok = await _action('Joining the Insta360 Wi-Fi', () async {
      final temp = Directory(
        '${(await getExternalStorageDirectory())!.path}/insta360',
      );
      try {
        final all = (await _call<List>('openFiles') ?? const []).cast<String>();
        final files =
            all
                .where((f) => _wanted.hasMatch(f) && !have.contains(_name(f)))
                .toList()
              // Names carry date and time: newest recordings first.
              ..sort((a, b) => _order(b).compareTo(_order(a)));
        _files = files.length;
        for (var i = 0; i < files.length && !_stopCopy; i++) {
          _done = i.toDouble();
          status = 'Copying ${i + 1} of ${files.length}: ${_name(files[i])}';
          notifyListeners();
          final path = '${temp.path}/${_name(files[i])}';
          // The SDK decides on the final path and returns it.
          String saved;
          try {
            saved =
                await _call<String>('download', {
                  'url': files[i],
                  'path': path,
                }) ??
                path;
          } catch (_) {
            if (_stopCopy) break;
            rethrow;
          }
          await _export(saved, '$project/Insta360/${_name(files[i])}');
          have.add(_name(files[i]));
          await prefs.setStringList('insta360_copied', have.toList());
          copied++;
        }
      } finally {
        if (await temp.exists()) await temp.delete(recursive: true);
        progress = null;
        status = 'Returning to Bluetooth';
        notifyListeners();
        try {
          await _call<bool>('closeFiles');
        } catch (_) {
          connected = false; // connect again by hand
        }
      }
    });
    return ok ? copied : null;
  }

  static final _wanted = RegExp(
    r'\.(insv|insp|jpg|dng|mp4)$',
    caseSensitive: false,
  );
  static String _order(String url) =>
      _name(url).replaceFirst(RegExp(r'^[A-Za-z]+_'), '');

  bool _stopCopy = false;
  bool get copying => progress != null;

  /// Ends the running copy; files already copied stay.
  void stopCopy() {
    _stopCopy = true;
    _channel.invokeMethod<bool>('stopDownload').ignore();
  }

  static String _name(String url) => Uri.decodeComponent(url.split('/').last);

  Future<void> _export(String path, String relative) =>
      const MethodChannel('com.kosmos3d.kosmos3d/system_settings').invokeMethod(
        'saveToDownloads',
        {'sourcePath': path, 'relativePath': relative},
      );

  /// The camera as a member of the rig, or null when it is not connected.
  RigCamera? get rigCamera => connected ? _InstaRigCamera(this) : null;
}

/// One setting of the Insta360 with the values it offers now.
class InstaParam {
  const InstaParam(this.name, this.value, this.options);
  final String name, value;
  final List<String> options;

  static const _labels = {
    'capture_function_mode': 'Mode',
    'function_mode': 'Mode',
    'aeb_capture_num': 'HDR photos',
    'exposure_bias': 'EV',
    'white_balance': 'White balance',
    'photography_self_timer': 'Self-timer (s)',
    'splicing_base_enable': 'FlowState stabilization',
    'video_iso_top_limit': 'ISO max',
    'accelerate_frequency': 'Speed',
    'lapse_time': 'Interval (s)',
    'record_duration': 'Duration (s)',
    'living_bitrate': 'Bitrate',
    'burst_capture_params': 'Burst',
    'hdr_switch': 'Active HDR',
    'p3_switch': 'P3 color',
    'i_log_switch': 'I-Log',
    'pure_video_enhance_switch': 'PureVideo enhancement',
    'undamage_zoom': 'Lossless zoom',
    'live_photo_switch': 'Live photo',
    'filter_mode': 'Filter',
    'color_mode': 'Color',
    'record_resolution': 'Resolution',
    'raw_capture_type': 'Photo format',
    'photo_size_id': 'Aspect ratio',
    'photo_resolution': 'Photo resolution',
    'hdr_photo_mode': 'HDR photo',
    'exposure_individual': 'Separate exposure per lens',
    'fov_type': 'Lens',
    'flowstate_level': 'Stabilization',
    'export_type': 'Format',
    'exposure_program': 'Exposure',
    'exposure_iso': 'ISO',
    'exposure_shutter_speed': 'Shutter',
    'lens_accessory_type': 'Lens guard',
    'iq_3a_mode': 'Exposure control',
  };

  String get label => _labels[name] ?? _words(name);

  static String _words(String s) {
    final t = s.replaceAll('_', ' ').toLowerCase();
    return t.isEmpty ? t : t[0].toUpperCase() + t.substring(1);
  }

  /// The camera's value in words: VIDEO_NORMAL becomes "Video normal",
  /// RES_7680_3840P30 "7680x3840, 30 fps".
  String show(String v) {
    final r = RegExp(r'^(?:RES_)?(\d+)_(\d+)(?:_?P?(\d+))?').firstMatch(v);
    if (r != null) {
      final fps = r.group(3) == null ? '' : ', ${r.group(3)} fps';
      return '${r.group(1)}x${r.group(2)}$fps';
    }
    if (v == 'true') return 'On';
    if (v == 'false') return 'Off';
    if (v == '0' &&
        const {
          'exposure_iso',
          'white_balance',
          'video_iso_top_limit',
        }.contains(name)) {
      return 'Auto';
    }
    if (name == 'white_balance' && int.tryParse(v) != null) return '${v}K';
    return RegExp(r'^[A-Z][A-Z_0-9]+$').hasMatch(v) && v.contains('_') ||
            RegExp(r'^[A-Z]{4,}$').hasMatch(v)
        ? _words(v)
        : v;
  }
}

class _InstaRigCamera implements RigCamera {
  _InstaRigCamera(this.service);
  final Insta360Service service;
  @override
  String get id => 'insta360';

  @override
  Future<void> configure(
    String mode,
    Map<String, String> settings,
    void Function(String) progress,
  ) async {
    progress('Insta360');
    final own = settings['Interval Timing'] == cameraTimerTiming;
    final interval = settings['Interval'] ?? 'Off';
    await service._call<bool>('configure', {
      'mode': mode,
      'interval': mode == 'photo' && own && interval != 'Off'
          ? double.parse(interval.replaceAll('s', ''))
          : null,
    });
  }

  @override
  Future<void> verifyReady() => service._call<bool>('ready');
  @override
  Future<void> start() async {
    await service._call<bool>('start');
    service._setRecording(true);
  }

  @override
  Future<void> stop() async {
    await service._call<bool>('stop');
    service._setRecording(false);
  }

  @override
  Future<int?> photoCount() async => null;
}
