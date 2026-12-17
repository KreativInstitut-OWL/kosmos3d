import '../l10n/app_text.dart';
import 'package:flutter/material.dart';
import '../theme/app_theme.dart';
import 'package:provider/provider.dart';
import '../providers/settings_provider.dart';
import '../services/gopro_service.dart';
import '../services/capture_coordinator.dart';
import '../services/capture_options.dart';
import '../services/exposure_meter.dart';
import '../services/insta360_service.dart';
import '../services/system_settings_service.dart';
import '../models/scan_project.dart';
import '../services/project_service.dart';

import 'capture_session.dart';
import '../widgets/camera_bar.dart';
import '../widgets/insta_card.dart';
import '../widgets/gaussian_labs_qr.dart';

/// New project / project settings on one page: name, cameras, preset, capture
/// settings (sent and verified over Bluetooth) and exposure (Labs QR).
class ProjectFlowScreen extends StatefulWidget {
  const ProjectFlowScreen({super.key, this.project, this.rigOnly = false});

  /// Set to change an existing project's settings instead of creating one.
  final ScanProject? project;

  /// Camera tab: set up all cameras before any project exists. No name
  /// step; the settings go to every connected camera and become the
  /// defaults for the next new project.
  final bool rigOnly;

  @override
  State<ProjectFlowScreen> createState() => _ProjectFlowScreenState();
}

class _ProjectFlowScreenState extends State<ProjectFlowScreen> {
  final _nameController = TextEditingController();
  final Map<String, String> _s = {};
  String? _presetName;
  bool _isStarting = false;
  String? _startError;

  String get _mode => _s['Mode'] ?? 'video';
  bool get _video => _mode == 'video';

  @override
  void initState() {
    super.initState();
    final project = widget.project;
    if (project != null) {
      _nameController.text = project.name;
      _s
        ..addAll(project.cameraSettings)
        ..['Mode'] = project.captureMode;
      return;
    }
    _applyPreset(SettingsProvider.builtInPresets.first, notify: false);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final provider = context.read<SettingsProvider>();
      await provider.ready;
      final defaults = await provider.getDefaultSettings();
      if (!mounted) return;
      setState(() {
        _s
          ..clear()
          ..addAll(defaults);
        _presetName = provider.allPresets
            .where((p) => _same(p.settings, defaults))
            .firstOrNull
            ?.name;
      });
    });
  }

  static bool _same(Map<String, String> a, Map<String, String> b) =>
      a.length == b.length && a.entries.every((e) => b[e.key] == e.value);

  void _applyPreset(CameraPreset preset, {bool notify = true}) {
    void apply() {
      _s
        ..clear()
        ..addAll(preset.settings);
      // Older presets used "Photo Output" / "Standard Photo".
      final format = _s.remove('Photo Output');
      if (format != null) _s['Photo Format'] ??= format;
      if (_s['Photo Format'] == 'Standard Photo') {
        _s['Photo Format'] = 'Standard';
      }
      _presetName = preset.name;
    }

    notify ? setState(apply) : apply();
  }

  bool _metering = false;
  String? _meterStatus;

  /// Auto before the scan, fixed during it: one camera takes a photo in auto
  /// exposure, its ISO x time is converted to the scan's shutter and locked
  /// (ISO min = max) for every camera.
  Future<void> _meter(BuildContext context) async {
    final goPro = context.read<GoProService>();
    final messenger = ScaffoldMessenger.of(context);
    final cams = goPro.devices.where((d) => d.isConnected).toList();
    if (cams.isEmpty) {
      messenger.showSnackBar(
        const SnackBar(content: AppText('Connect a camera first.')),
      );
      return;
    }
    var id = cams.first.id;
    if (cams.length > 1) {
      final picked = await showDialog<String>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: const AppText('Measure with which camera?'),
          children: [
            for (final c in cams)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, c.id),
                child: AppText(c.displayName),
              ),
          ],
        ),
      );
      if (picked == null) return;
      id = picked;
    }
    final name = goPro.nameOf(id);
    setState(() {
      _metering = true;
      _meterStatus = name;
    });
    try {
      final result = await goPro.meterExposure(
        id,
        onStatus: (status) {
          if (mounted) setState(() => _meterStatus = status);
        },
      );
      if (!context.mounted) return;
      // Auto exposure protects lamps and windows and leaves the room dark:
      // start from the brightness the picture itself needs.
      var stops = result.picture == null
          ? 0.0
          : await stopsToMidtone(result.picture!);
      if (!context.mounted) return;
      LockedExposure locked() => LockedExposure.fromAuto(
        result.exposure,
        video: _video,
        shutter: _s['Target Shutter'],
        fps: int.tryParse(_s['FPS'] ?? '') ?? 30,
        shutterSteps: _video
            ? CaptureOptions.shutter
            : CaptureOptions.photoShutter,
        stops: stops,
      );
      var lock = locked();
      const balances = [
        '2300K', '2800K', '3200K', '4000K', '4500K', //
        '5000K', '5500K', '6000K', '6500K',
      ];
      var wb = balances.contains(_s['Target White Balance'])
          ? _s['Target White Balance']!
          : '5500K';
      final apply = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setLocal) => AlertDialog(
            title: const AppText('Measured light'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (result.picture != null)
                    ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: ColorFiltered(
                        colorFilter: brightnessFilter(lock.gain),
                        child: Image.memory(
                          result.picture!,
                          width: double.maxFinite,
                          fit: BoxFit.cover,
                          cacheWidth: 900,
                          gaplessPlayback: true,
                          errorBuilder: (_, _, _) => const SizedBox.shrink(),
                        ),
                      ),
                    ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      TextButton.icon(
                        onPressed: () => setLocal(() {
                          stops -= 1;
                          lock = locked();
                        }),
                        icon: const Icon(Icons.remove, size: 18),
                        label: const AppText('Darker'),
                      ),
                      TextButton.icon(
                        onPressed: () => setLocal(() {
                          stops += 1;
                          lock = locked();
                        }),
                        icon: const Icon(Icons.add, size: 18),
                        label: const AppText('Brighter'),
                      ),
                    ],
                  ),
                  AppText('Camera auto: ${lock.autoText}'),
                  const SizedBox(height: 4),
                  AppText(
                    'Locked for all cameras: ISO ${lock.iso}'
                    '${lock.shutter == null ? '' : ', ${lock.shutter}'}',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                  if (lock.slowed)
                    const AppText(
                      'Little light: the shutter is slower than planned. Walk slowly or add light.',
                      style: TextStyle(fontSize: 12, color: Colors.orange),
                    ),
                  if (lock.clipped)
                    const AppText(
                      'Outside ISO 100-6400: the scan will be darker or brighter than the test photo. Change the shutter or the light.',
                      style: TextStyle(fontSize: 12, color: Colors.orange),
                    ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    initialValue: wb,
                    decoration: const InputDecoration(
                      labelText: 'White balance (fixed)',
                      isDense: true,
                    ),
                    items: [
                      for (final b in balances)
                        DropdownMenuItem(value: b, child: AppText(b)),
                    ],
                    onChanged: (v) => setLocal(() => wb = v ?? wb),
                  ),
                  const SizedBox(height: 6),
                  const AppText(
                    'Daylight 5500K, overcast 6500K, indoor LED 4000K, warm light 3200K.',
                    style: TextStyle(fontSize: 11),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const AppText('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const AppText('Use for all cameras'),
              ),
            ],
          ),
        ),
      );
      if (apply == true && mounted) {
        setState(() {
          _s['Target ISO Min'] = lock.iso;
          _s['Target ISO'] = lock.iso;
          if (lock.shutter != null) _s['Target Shutter'] = lock.shutter!;
          _s['Target White Balance'] = wb;
          _s['Target EV'] = '0';
          _presetName = null;
        });
      }
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 12),
          content: AppText('Light not measured: ${describeError(e)}'),
        ),
      );
    } finally {
      // Give the phone its normal network back.
      SystemSettingsService.releaseCameraWifi().catchError((_) {});
      if (mounted) setState(() => _metering = false);
    }
  }

  void _set(String key, String value) => setState(() {
    _s[key] = value;
    _presetName = null;
    if (key == 'Resolution') {
      // Keep a frame rate the new resolution has on every camera.
      final fps = context.read<GoProService>().fpsFor(value);
      if (fps != null && fps.isNotEmpty && !fps.contains(_s['FPS'])) {
        _s['FPS'] = fps.contains('30') ? '30' : fps.first;
      }
    }
  });

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  int _step = 0;

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    final goPro = context.watch<GoProService>();
    final cams =
        goPro.devices.where((d) => d.isConnected).length + instaCount(context);
    final name = _nameController.text.trim();
    final rigOnly = widget.rigOnly;
    final lastStep = rigOnly ? 1 : 2;
    // An existing project can be saved without cameras: its settings are
    // sent when its session opens with cameras connected.
    final saveOnly = widget.project != null && cams == 0;

    void next() {
      if (!rigOnly && _step == 0 && _nameController.text.trim().isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: AppText('Please enter a project name.')),
        );
        return;
      }
      if (_step < lastStep) {
        setState(() => _step++);
      } else if (rigOnly) {
        _applyToRig(context);
      } else if (saveOnly) {
        _saveOnly(context);
      } else {
        _start(context);
      }
    }

    return PopScope(
      canPop: !_isStarting,
      child: Scaffold(
        appBar: AppBar(
          title: AppText(
            rigOnly
                ? 'Settings for all cameras'
                : name.isNotEmpty
                ? name
                : widget.project == null
                ? settings.translate('new_project')
                : 'Project settings',
          ),
        ),
        body: AbsorbPointer(
          absorbing: _isStarting,
          child: Stepper(
            currentStep: _step,
            onStepTapped: (i) {
              if (rigOnly || i == 0 || _nameController.text.trim().isNotEmpty) {
                setState(() => _step = i);
              }
            },
            onStepContinue: next,
            onStepCancel: _step > 0 ? () => setState(() => _step--) : null,
            controlsBuilder: (context, details) {
              final last = details.stepIndex == lastStep;
              if (_isStarting && last) {
                return Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: Row(
                    children: [
                      const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      const SizedBox(width: 12),
                      Expanded(child: AppText(goPro.capture.progress)),
                    ],
                  ),
                );
              }
              return Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (last && _startError != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: AppText(
                          'Project not started: $_startError',
                          style: const TextStyle(color: Colors.redAccent),
                        ),
                      ),
                    // Wrap: long German labels and large fonts must not
                    // push "Back" off screen.
                    Wrap(
                      spacing: 0,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        ElevatedButton(
                          onPressed:
                              last &&
                                  (cams == 0 && !saveOnly ||
                                      goPro.learningVideoOptions)
                              ? null
                              : details.onStepContinue,
                          child: AppText(
                            !last
                                ? settings.translate('next')
                                : saveOnly
                                ? 'Save settings'
                                : cams == 0
                                ? 'Connect a camera first'
                                : rigOnly
                                ? 'Apply to all cameras'
                                : widget.project == null
                                ? settings.translate('start_capture')
                                : 'Save and continue',
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (details.stepIndex > 0)
                          TextButton(
                            onPressed: details.onStepCancel,
                            child: AppText(settings.translate('back')),
                          ),
                      ],
                    ),
                  ],
                ),
              );
            },
            steps: [
              if (!rigOnly)
                Step(
                  title: AppText(
                    name.isEmpty ? settings.translate('project_name') : name,
                  ),
                  subtitle: AppText(
                    cams == 0
                        ? 'No camera connected'
                        : '$cams camera${cams == 1 ? '' : 's'} connected',
                  ),
                  isActive: _step >= 0,
                  content: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      TextField(
                        controller: _nameController,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          labelText: settings.translate('enter_project_name'),
                          // Inside a step the raised label gets cut off.
                          floatingLabelBehavior: FloatingLabelBehavior.never,
                          border: const OutlineInputBorder(),
                          hintText: 'e.g. Living Room Scan',
                        ),
                      ),
                      _header('Cameras'),
                      const CameraBar(),
                    ],
                  ),
                ),
              Step(
                title: AppText(settings.translate('camera_settings')),
                subtitle: AppText(_presetName ?? 'Custom'),
                isActive: _step >= (rigOnly ? 0 : 1),
                content: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const CameraBar(),
                    _header('Preset'),
                    SizedBox(
                      height: 44,
                      child: ListView(
                        scrollDirection: Axis.horizontal,
                        children: [
                          for (final preset in settings.allPresets)
                            Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: ChoiceChip(
                                avatar: AppText(preset.icon),
                                label: AppText(preset.name),
                                selected: _presetName == preset.name,
                                onSelected: (_) => _applyPreset(preset),
                              ),
                            ),
                        ],
                      ),
                    ),
                    if ((_s['Guidance'] ?? '').isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: AppText(
                          _s['Guidance']!,
                          style: TextStyle(
                            color: context.ink(0.6),
                            fontSize: 12,
                          ),
                        ),
                      ),
                    _header('Capture'),
                    ..._captureRows(context),
                    _header('Exposure'),
                    ..._exposureRows(context),
                  ],
                ),
              ),
              Step(
                title: AppText(settings.translate('summary')),
                isActive: _step >= lastStep,
                content: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (!rigOnly)
                      _summary(Icons.folder, 'Project', _nameController.text),
                    _summary(Icons.tune, 'Preset', _presetName ?? 'Custom'),
                    _summary(
                      _video ? Icons.videocam : Icons.photo_camera,
                      'Capture',
                      _video
                          ? 'Video ${_s['Resolution'] ?? ''} / ${_s['FPS'] ?? ''} fps / ${_s['Lens'] ?? ''}'
                          : 'Photo ${_s['Photo Format'] ?? ''} / ${_s['Interval'] ?? ''} / ${_s['Lens'] ?? ''}',
                    ),
                    _summary(Icons.exposure, 'Exposure', exposureSummary(_s)),
                    _summary(Icons.linked_camera, 'Cameras', '$cams connected'),
                    const SizedBox(height: 4),
                    AppText(
                      saveOnly
                          ? 'No camera connected: the settings are saved and sent to the cameras when you open the project with cameras connected.'
                          : rigOnly
                          ? 'Sends every setting to all cameras over Bluetooth and reads it back. New projects start with these settings.'
                          : 'Start sends every setting to all cameras over Bluetooth and reads it back.',
                      style: TextStyle(color: context.ink(0.54), fontSize: 12),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _summary(IconData icon, String label, String value) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 18, color: Theme.of(context).primaryColor),
        const SizedBox(width: 8),
        SizedBox(
          width: 80,
          child: AppText(label, style: TextStyle(color: context.ink(0.54))),
        ),
        Expanded(
          child: AppText(
            value.isEmpty ? '-' : value,
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
        ),
      ],
    ),
  );

  List<Widget> _captureRows(BuildContext context) => [
    SegmentedButton<String>(
      segments: const [
        ButtonSegment(
          value: 'video',
          icon: Icon(Icons.videocam),
          label: AppText('Video'),
        ),
        ButtonSegment(
          value: 'photo',
          icon: Icon(Icons.photo_camera),
          label: AppText('Photo'),
        ),
      ],
      selected: {_mode},
      onSelectionChanged: (v) => _set('Mode', v.first),
    ),
    const SizedBox(height: 12),
    if (_video) ...[
      ..._comboHint(context),
      _row(
        'Resolution',
        'Resolution',
        CaptureOptions.resolutions,
        '4K',
        allowed: _allowedResolutions(context),
      ),
      _row(
        'Frame rate',
        'FPS',
        CaptureOptions.fps,
        '30',
        allowed: context.read<GoProService>().fpsFor(_s['Resolution'] ?? '4K'),
      ),
      _row('Lens', 'Lens', CaptureOptions.videoLenses, 'Linear'),
      _row('Bitrate', 'Bitrate', CaptureOptions.bitrates, 'High'),
      _row(
        'Stabilization',
        'Hypersmooth',
        CaptureOptions.hypersmooth,
        keepCamera,
      ),
      _row('Bit depth', 'Bit Depth', CaptureOptions.bitDepth, keepCamera),
    ] else ...[
      _row(
        'Photo format',
        'Photo Format',
        CaptureOptions.photoFormats,
        'Standard',
      ),
      _row('Interval', 'Interval', CaptureOptions.intervals, '1s'),
      if ((_s['Interval'] ?? '1s') != 'Off') ...[
        _row('Timing', 'Interval Timing', const [
          cameraTimerTiming,
          appTiming,
        ], cameraTimerTiming),
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: AppText(
            (_s['Interval Timing'] ?? cameraTimerTiming) == cameraTimerTiming
                ? 'Each camera runs its own timer, started together: exact interval.'
                : 'The app fires every shot and waits for all cameras: confirmed shots, about 3 s apart at best.',
            style: TextStyle(color: context.ink(0.54), fontSize: 11),
          ),
        ),
      ],
      _row('Lens', 'Lens', CaptureOptions.photoLenses, 'Linear'),
    ],
  ];

  List<Widget> _exposureRows(BuildContext context) => [
    Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: OutlinedButton.icon(
        onPressed: _metering ? null : () => _meter(context),
        icon: _metering
            ? const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.wb_sunny_outlined, size: 18),
        label: const AppText('Measure light with camera auto'),
      ),
    ),
    Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: OutlinedButton.icon(
        onPressed: _metering
            ? null
            : () => setState(() {
                _s['Target ISO Min'] = '100';
                _s['Target ISO'] = '1600';
                _s['Target Shutter'] = 'Auto';
                _s['Target EV'] = '0';
                _presetName = null;
              }),
        icon: const Icon(Icons.auto_awesome_outlined, size: 18),
        label: const AppText('Let the cameras decide (no Wi-Fi)'),
      ),
    ),
    Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: AppText(
        'Measuring needs the camera Wi-Fi: Bluetooth can neither send the photo nor the values the camera chose. Without Wi-Fi every camera exposes by itself, so brightness can differ between cameras.',
        style: TextStyle(color: context.ink(0.54), fontSize: 11),
      ),
    ),
    if (_metering && _meterStatus != null)
      Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: AppText(
          _meterStatus!,
          style: TextStyle(color: context.ink(0.7), fontSize: 12),
        ),
      ),
    _row('ISO min', 'Target ISO Min', CaptureOptions.iso, keepCamera),
    _row('ISO max', 'Target ISO', CaptureOptions.iso, keepCamera),
    _row(
      'Shutter',
      'Target Shutter',
      _video ? CaptureOptions.shutter : CaptureOptions.photoShutter,
      keepCamera,
    ),
    _row(
      'White balance',
      'Target White Balance',
      CaptureOptions.whiteBalance,
      keepCamera,
    ),
    _row('EV', 'Target EV', CaptureOptions.ev, keepCamera),
    _row('Color', 'Target Color', CaptureOptions.color, keepCamera),
    _row('Sharpness', 'Target Sharpness', CaptureOptions.sharpness, keepCamera),
    AppText(
      'Sent over Bluetooth and read back (HERO10 and newer). In video the shutter steps depend on the frame rate. For older cameras use the GoPro Labs QR.',
      style: TextStyle(color: context.ink(0.54), fontSize: 11),
    ),
    TextButton.icon(
      onPressed: () => showSettingsLabsQr(context, Map.of(_s)),
      icon: const Icon(Icons.qr_code, size: 18),
      label: const AppText('GoPro Labs QR (fallback)'),
    ),
  ];

  Widget _header(String text) => Padding(
    padding: const EdgeInsets.only(top: 20, bottom: 8),
    child: AppText(
      text.toUpperCase(),
      style: TextStyle(
        color: Theme.of(context).primaryColor,
        fontWeight: FontWeight.bold,
        fontSize: 12,
        letterSpacing: 1.2,
      ),
    ),
  );

  /// Resolutions every connected camera can record (null: not known yet).
  List<String>? _allowedResolutions(BuildContext context) {
    final goPro = context.read<GoProService>();
    if (goPro.knownConnectedModels.isEmpty) return null;
    return [
      for (final r in CaptureOptions.resolutions)
        if (goPro.fpsFor(r)?.isNotEmpty ?? true) r,
    ];
  }

  final Set<String> _learnStarted = {};

  /// Reads out new camera models once (resolution x frame rate), then
  /// explains the greyed options.
  List<Widget> _comboHint(BuildContext context) {
    final goPro = context.watch<GoProService>();
    for (final model in goPro.modelsWithoutOptions) {
      if (_learnStarted.add(model)) {
        final id = goPro.connectedIds.firstWhere(
          (i) => goPro.modelFor(i) == model,
        );
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => goPro.learnVideoOptions(id),
        );
      }
    }
    final models = goPro.knownConnectedModels;
    return [
      if (goPro.learningVideoOptions)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            children: [
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: AppText(
                  'Reading which resolutions and frame rates the cameras offer (about 30 s)…',
                  style: TextStyle(color: context.ink(0.6), fontSize: 12),
                ),
              ),
            ],
          ),
        )
      else if (models.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: AppText(
            'Greyed out: not possible on {models}.'.replaceAll(
              '{models}',
              models.join(', '),
            ),
            style: TextStyle(color: context.ink(0.6), fontSize: 12),
          ),
        ),
    ];
  }

  Widget _row(
    String label,
    String key,
    List<String> options,
    String fallback, {
    List<String>? allowed,
  }) {
    final current = _s[key];
    final blocked = allowed != null && !allowed.contains(current ?? fallback);
    final value = options.contains(current)
        ? current!
        : options.contains(fallback)
        ? fallback
        : options.first;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          SizedBox(
            width: 120,
            child: AppText(label, style: TextStyle(color: context.ink(0.75))),
          ),
          Expanded(
            child: DropdownButtonFormField<String>(
              initialValue: value,
              key: ValueKey('$key=$value'),
              isExpanded: true,
              items: [
                for (final o in options)
                  DropdownMenuItem(
                    value: o,
                    enabled: allowed == null || allowed.contains(o),
                    child: AppText(
                      o,
                      style: allowed == null || allowed.contains(o)
                          ? null
                          : TextStyle(color: context.ink(0.3)),
                    ),
                  ),
              ],
              validator: (_) => null,
              decoration: InputDecoration(
                isDense: true,
                border: const OutlineInputBorder(),
                errorText: blocked ? 'Not possible on these cameras' : null,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
              ),
              onChanged: (v) {
                if (v != null) _set(key, v);
              },
            ),
          ),
        ],
      ),
    );
  }

  /// Settings for the cameras: only keys of the chosen mode, with each
  /// dropdown's shown value written out explicitly.
  Map<String, String> _cameraSettings() {
    String pick(String key, List<String> options, String fallback) =>
        options.contains(_s[key]) ? _s[key]! : fallback;
    final c = <String, String>{'Mode': _mode};
    if (_video) {
      c['Resolution'] = pick('Resolution', CaptureOptions.resolutions, '4K');
      c['FPS'] = pick('FPS', CaptureOptions.fps, '30');
      c['Lens'] = pick('Lens', CaptureOptions.videoLenses, 'Linear');
      c['Bitrate'] = pick('Bitrate', CaptureOptions.bitrates, 'High');
      c['Hypersmooth'] = pick(
        'Hypersmooth',
        CaptureOptions.hypersmooth,
        keepCamera,
      );
      c['Bit Depth'] = pick('Bit Depth', CaptureOptions.bitDepth, keepCamera);
      c['Interval'] = 'Off';
    } else {
      c['Photo Format'] = pick(
        'Photo Format',
        CaptureOptions.photoFormats,
        'Standard',
      );
      c['Interval'] = pick('Interval', CaptureOptions.intervals, '1s');
      c['Interval Timing'] = pick('Interval Timing', const [
        cameraTimerTiming,
        appTiming,
      ], cameraTimerTiming);
      c['Lens'] = pick('Lens', CaptureOptions.photoLenses, 'Linear');
    }
    for (final (key, options) in [
      ('Target ISO Min', CaptureOptions.iso),
      ('Target ISO', CaptureOptions.iso),
      (
        'Target Shutter',
        _video ? CaptureOptions.shutter : CaptureOptions.photoShutter,
      ),
      ('Target White Balance', CaptureOptions.whiteBalance),
      ('Target EV', CaptureOptions.ev),
      ('Target Color', CaptureOptions.color),
      ('Target Sharpness', CaptureOptions.sharpness),
    ]) {
      c[key] = pick(key, options, keepCamera);
    }
    c['Orientation'] = _s['Orientation'] ?? 'Portrait';
    if (_s['Guidance'] != null) c['Guidance'] = _s['Guidance']!;
    if (_presetName != null) c['Preset'] = _presetName!;
    return c;
  }

  /// Camera tab: send the settings to every connected camera and keep them
  /// as the defaults for the next project.
  Future<void> _applyToRig(BuildContext context) async {
    if (_isStarting) return;
    setState(() {
      _isStarting = true;
      _startError = null;
    });
    final goPro = context.read<GoProService>();
    final provider = context.read<SettingsProvider>();
    final cameraSettings = _cameraSettings();
    try {
      await goPro.prepareCapture(_mode, cameraSettings);
      await provider.setDefaultSettings(cameraSettings);
      if (!context.mounted) return;
      final adjusted = goPro.exposureAdjustments;
      final cams =
          goPro.devices.where((d) => d.isConnected).length +
          (Insta360Service.instance?.count ?? 0);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 6),
          content: AppText(
            adjusted.isEmpty
                ? 'Applied to {n} cameras. New projects start with these settings.'
                      .replaceAll('{n}', '$cams')
                : 'Applied to {n} cameras. Adjusted to what the camera offers: {a}'
                      .replaceAll('{n}', '$cams')
                      .replaceAll('{a}', adjusted.join(', ')),
          ),
        ),
      );
      Navigator.pop(context);
    } catch (e) {
      debugPrint('Apply to rig failed: $e');
      if (mounted) {
        setState(() {
          _startError = describeError(e);
          _isStarting = false;
        });
      }
    }
  }

  /// Existing project, no camera connected: save only.
  Future<void> _saveOnly(BuildContext context) async {
    final name = _nameController.text.trim();
    final existing = widget.project!;
    existing
      ..name = name.isEmpty ? existing.name : name
      ..captureMode = _mode
      ..cameraSettings = _cameraSettings();
    await context.read<ProjectService>().updateProject(existing);
    if (!context.mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: AppText('Settings saved.')));
    Navigator.pop(context);
  }

  Future<void> _start(BuildContext context) async {
    if (_isStarting) return;
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: AppText('Please enter a project name.')),
      );
      return;
    }
    setState(() {
      _isStarting = true;
      _startError = null;
    });
    final projectService = context.read<ProjectService>();
    final goPro = context.read<GoProService>();
    final cameraSettings = _cameraSettings();
    try {
      await goPro.prepareCapture(_mode, cameraSettings);
      if (!mounted) return;
      final existing = widget.project;
      final ScanProject project;
      if (existing != null) {
        existing
          ..name = name
          ..captureMode = _mode
          ..cameraSettings = cameraSettings;
        await projectService.updateProject(existing);
        project = existing;
      } else {
        project = await projectService.createProject(
          name,
          captureMode: _mode,
          smartCapture: false,
          cameraSettings: cameraSettings,
        );
      }
      if (!context.mounted) return;
      final adjusted = goPro.exposureAdjustments;
      if (adjusted.isNotEmpty) {
        // Shown on the capture screen, which keeps the same messenger.
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 8),
            content: AppText(
              'Adjusted to what the camera offers: ${adjusted.join(', ')}',
            ),
          ),
        );
      }
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (context) =>
              CaptureSessionScreen(project: project, camerasPrepared: true),
        ),
      );
    } catch (e) {
      debugPrint('Project start failed: $e');
      if (mounted) {
        setState(() {
          _startError = describeError(e);
          _isStarting = false;
        });
      }
    }
  }
}
