import 'dart:io';
import '../services/rig_geometry_service.dart';
import '../services/file_naming.dart';
import '../services/project_service.dart';
import '../models/scan_project.dart';
import '../l10n/app_text.dart';
import 'package:flutter/material.dart';
import '../services/rig_sets.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:path_provider/path_provider.dart';
import '../services/gopro_service.dart';
import '../screens/media_library_screen.dart';
import '../services/system_settings_service.dart';

class GoProMediaTransferDialog extends StatefulWidget {
  final String? projectCapturesPath;
  const GoProMediaTransferDialog({super.key, this.projectCapturesPath});
  static Future<void> show(
    BuildContext context, {
    String? projectCapturesPath,
  }) => showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    isDismissible: false,
    enableDrag: false,
    builder: (_) =>
        GoProMediaTransferDialog(projectCapturesPath: projectCapturesPath),
  );
  @override
  State<GoProMediaTransferDialog> createState() =>
      _GoProMediaTransferDialogState();
}

class _GoProMediaTransferDialogState extends State<GoProMediaTransferDialog> {
  late final GoProService _service = context.read<GoProService>();

  @override
  void initState() {
    super.initState();
    _service; // resolve while the context is active
    _loadWindows();
  }

  @override
  void dispose() {
    // Browsing or importing may have joined a camera Wi-Fi, which routes all
    // app traffic to the camera. Give the phone its normal network back.
    if (!_service.isSyncingMedia) {
      SystemSettingsService.releaseCameraWifi().catchError((_) {});
    }
    super.dispose();
  }

  bool _loading = false, _transferring = false, _gallery = true;

  /// Project whose name goes into the file names ({project}).
  String? _projectName;

  String? _projectFromPath() {
    final path = widget.projectCapturesPath;
    if (path == null) return null;
    final m = RegExp(r'kosmos3d_projects/([^/]+)').firstMatch(path);
    if (m == null) return null;
    return context
        .read<ProjectService>()
        .projects
        .where((p) => p.id == m.group(1))
        .firstOrNull
        ?.name;
  }

  String get _namingProject {
    if (_projectName != null) return _projectName!;
    if (_onlyProject && _scope != null) return _scope!.name;
    final fromPath = _projectFromPath();
    if (fromPath != null) return fromPath;
    final projects = [...context.read<ProjectService>().projects]
      ..sort((a, b) => b.lastModifiedAt.compareTo(a.lastModifiedAt));
    return projects.isEmpty ? 'KOSMOS3D' : projects.first.name;
  }

  double _progress = 0;
  String _status =
      'Join a camera’s Wi-Fi, then browse its files. Bluetooth controls the rig; Wi-Fi transfers originals.';
  List<GoProMediaItem> _items = [];
  String? _target;

  /// Where imported files can be found, in words a user can act on.
  List<String> _whereFiles(int galleryFailures) => [
    'In the app: Transfers → View files.',
    if (_gallery)
      Platform.isIOS
          ? 'Copies in Photos, sorted by the date the camera took them.'
          : 'Copies in the gallery album KOSMOS3D, sorted by the date the camera took them.',
    if (galleryFailures > 0)
      'Gallery exports needing attention: $galleryFailures.',
    'Camera SD cards are unchanged.',
  ];
  final Set<int> _selected = {};
  Future<void> _credentials(String id) async {
    final service = context.read<GoProService>();
    try {
      final credentials = await service.readWifiCredentials(id);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const AppText('Camera Wi-Fi'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectableText(
                'SSID: ${credentials.ssid}\nPassword: ${credentials.password}',
              ),
              const SizedBox(height: 12),
              const AppText(
                'The app reads the camera password over Bluetooth. Removing Wi-Fi security is unnecessary.',
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () =>
                  Clipboard.setData(ClipboardData(text: credentials.password)),
              child: const AppText('Copy password'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx),
              child: const AppText('Done'),
            ),
          ],
        ),
      );
    } catch (e) {
      if (mounted) setState(() => _status = '$e');
    }
  }

  /// Groups a project's imported photos into rig sets by capture time.
  Future<String?> _matchRigSets() async {
    final captures = widget.projectCapturesPath;
    if (captures == null) return null;
    try {
      final result = await writeRigSets(captures);
      if (result == null) return null;
      return 'Matched by capture time: ${result.completeSets} of '
          '${result.sets.length} photo sets complete'
          '${result.unmatched.isEmpty ? '' : ', ${result.unmatched.length} photos without a set'}.';
    } catch (e) {
      return 'Photo sets not matched: $e';
    }
  }

  /// Capture windows of the project whose files are imported (empty when
  /// importing everything or when the project has no recorded times).
  List<({DateTime start, DateTime end})> _windows = [];

  /// Import only the files recorded during [_scope]'s capture sessions.
  bool _onlyProject = true;
  ScanProject? _scope;

  /// True when the windows come from the project's dates instead of its
  /// session/shutter log (projects made before 2.5).
  bool _byDates = false;

  ScanProject? _projectById(String? id) => id == null
      ? null
      : context
            .read<ProjectService>()
            .projects
            .where((p) => p.id == id)
            .firstOrNull;

  Future<void> _loadWindows() async {
    final path = widget.projectCapturesPath;
    final fromPath = path == null
        ? null
        : _projectById(
            RegExp(r'kosmos3d_projects/([^/]+)').firstMatch(path)?.group(1),
          );
    if (_scope == null) {
      final projects = [...context.read<ProjectService>().projects]
        ..sort((a, b) => b.lastModifiedAt.compareTo(a.lastModifiedAt));
      _scope = fromPath ?? projects.firstOrNull;
    }
    final project = _scope;
    if (project == null) {
      if (mounted) setState(() => _windows = []);
      return;
    }
    final captures = await context
        .read<ProjectService>()
        .getProjectCapturesPath(project.id);
    var windows = await projectRunWindows(captures);
    var byDates = false;
    if (windows.isEmpty) {
      // Older projects have no session log: use the project's dates.
      byDates = true;
      windows = [
        (
          start: project.createdAt.subtract(const Duration(minutes: 5)),
          end: project.lastModifiedAt.add(const Duration(minutes: 30)),
        ),
      ];
    }
    if (mounted && identical(project, _scope)) {
      setState(() {
        _windows = windows;
        _byDates = byDates;
      });
    }
  }

  /// Windows the next import or browse filters by (empty = everything).
  List<({DateTime start, DateTime end})> get _activeWindows =>
      _onlyProject && _scope != null ? _windows : const [];

  /// Destination: the dialog's project, else the scoped project, else the
  /// loose download folder.
  Future<String> _destination() async {
    if (widget.projectCapturesPath != null) return widget.projectCapturesPath!;
    final scope = _scope;
    if (_onlyProject && scope != null) {
      return context.read<ProjectService>().getProjectCapturesPath(scope.id);
    }
    final root = await getApplicationDocumentsDirectory();
    return '${root.path}/kosmos3d_downloads';
  }

  Future<void> _importAll() async {
    if (_loading || _transferring) return;
    final service = context.read<GoProService>();
    setState(() {
      _transferring = true;
      _progress = 0;
    });
    try {
      final target = await _destination();
      final windows = _activeWindows;
      final report = await service.importAllConnectedCameras(
        target,
        saveToGallery: _gallery,
        projectName: _namingProject,
        include: windows.isEmpty
            ? null
            : (item) => inRunWindows(item.modifiedTime, windows),
        onStatus: (message) {
          if (mounted) {
            setState(() {
              _status = message;
              _progress = service.syncProgress;
            });
          }
        },
      );
      final sets = await _matchRigSets();
      if (mounted) {
        setState(() {
          _progress = report.complete ? 1 : _progress;
          _target = report.destination;
          _status = [
            '${report.complete ? 'Import complete' : 'Import needs attention'}: ${report.imported} local files.',
            for (final c in report.cameras)
              '${c.cameraName}: ${c.imported}/${c.found}${c.error == null ? '' : ' — ${c.error}'}',
            ?sets,
            ..._whereFiles(service.galleryFailures.length),
          ].join('\n');
        });
      }
    } catch (e) {
      if (mounted) setState(() => _status = '$e');
    } finally {
      if (mounted) setState(() => _transferring = false);
    }
  }

  Future<void> _fetch() async {
    if (_loading || _transferring) return;
    final service = context.read<GoProService>();
    setState(() {
      _loading = true;
      _status = 'Finding cameras and reading SD cards…';
    });
    try {
      if (service.capture.active || service.capture.busy) {
        throw StateError('Stop capture before importing.');
      }
      final items = await service.fetchAllMediaItemsFromAllCameras();
      if (!mounted) return;
      setState(() {
        _items = items;
        _selected.clear();
        _selected.addAll([
          for (var i = 0; i < items.length; i++)
            if (_activeWindows.isEmpty ||
                inRunWindows(items[i].modifiedTime, _activeWindows))
              i,
        ]);
        _status = items.isEmpty
            ? 'No readable media found. Connect a camera by Bluetooth and join its Wi-Fi.'
            : '${items.length} files available. Select the originals to import.';
      });
    } catch (e) {
      if (mounted) setState(() => _status = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _transfer() async {
    if (_transferring || _selected.isEmpty) return;
    final service = context.read<GoProService>();
    final items = _selected.map((i) => _items[i]).toList();
    setState(() {
      _transferring = true;
      _progress = 0;
    });
    try {
      final target = await _destination();
      final count = await service.transferMediaItems(
        items,
        targetCapturesDirectory: target,
        saveToNativeGallery: _gallery,
        projectName: _namingProject,
        onProgress: (current, total, fraction, status) {
          if (mounted) {
            setState(() {
              _progress = (current - 1 + fraction) / total;
              _status = status;
            });
          }
        },
      );
      final sets = await _matchRigSets();
      if (mounted) {
        setState(() {
          _progress = count == items.length ? 1 : _progress;
          _target = target;
          _status = [
            '$count of ${items.length} originals available locally. '
                '${count == items.length ? 'Import complete.' : 'Retry to fetch missing files.'}',
            ?sets,
            ..._whereFiles(service.galleryFailures.length),
          ].join('\n');
        });
      }
    } catch (e) {
      if (mounted) setState(() => _status = 'Import stopped: $e');
    } finally {
      if (mounted) setState(() => _transferring = false);
    }
  }

  /// "Only this project" switch, with a project picker when the dialog was
  /// not opened from a project.
  Widget _projectScope(bool busy) {
    final projects = [...context.watch<ProjectService>().projects]
      ..sort((a, b) => b.lastModifiedAt.compareTo(a.lastModifiedAt));
    final fixed = widget.projectCapturesPath != null;
    final scope = _scope;
    final hint = Theme.of(context).hintColor;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          value: _onlyProject && scope != null,
          onChanged: busy || scope == null
              ? null
              : (v) => setState(() {
                  _onlyProject = v;
                  _items = [];
                  _selected.clear();
                }),
          title: const AppText('Only files from this project'),
          subtitle: AppText(
            scope == null
                ? 'No project yet: every file on the cameras is imported.'
                : !_onlyProject
                ? 'Off: every file on the camera cards is imported, also old ones.'
                : _byDates
                ? 'Files recorded between the project\'s start and last change.'
                : 'Files recorded while this project\'s capture was open. Older files on the cards stay there.',
            style: TextStyle(fontSize: 12, color: hint),
          ),
        ),
        if (_onlyProject && !fixed && projects.isNotEmpty)
          DropdownButtonFormField<String>(
            initialValue: scope?.id,
            isExpanded: true,
            decoration: const InputDecoration(
              labelText: 'Project',
              isDense: true,
            ),
            items: [
              for (final p in projects)
                DropdownMenuItem(
                  value: p.id,
                  child: AppText(p.name, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: busy
                ? null
                : (id) {
                    setState(() {
                      _scope = _projectById(id);
                      _windows = [];
                      _items = [];
                      _selected.clear();
                    });
                    _loadWindows();
                  },
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final busy = _loading || _transferring;
    final cameras = context
        .watch<GoProService>()
        .devices
        .where((c) => c.isConnected)
        .toList();
    return PopScope(
      canPop: !busy,
      child: SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * 0.83,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: AppText(
                        'Import originals',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      tooltip: 'Close import',
                      onPressed: busy ? null : () => Navigator.pop(context),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                // Everything between the title and the import button
                // scrolls, so small phones and large fonts never overflow.
                Expanded(
                  child: ListView(
                    padding: EdgeInsets.zero,
                    children: [
                      const SizedBox(height: 8),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 110),
                        child: SingleChildScrollView(
                          child: AppText(
                            _status,
                            style: TextStyle(
                              color: Theme.of(
                                context,
                              ).colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                      if (_transferring)
                        TextButton(
                          onPressed: context.read<GoProService>().cancelImport,
                          child: const AppText('Cancel import'),
                        ),
                      if (!busy && _target != null)
                        TextButton.icon(
                          onPressed: () => Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => MediaLibraryScreen(
                                folder: Directory(_target!),
                                title: 'Imported files',
                              ),
                            ),
                          ),
                          icon: const Icon(Icons.photo_library_outlined),
                          label: const AppText('View files'),
                        ),
                      const SizedBox(height: 8),
                      _projectScope(busy),
                      const SizedBox(height: 8),
                      FilledButton.icon(
                        onPressed:
                            busy ||
                                cameras.isEmpty ||
                                (_onlyProject &&
                                    _scope != null &&
                                    _windows.isEmpty)
                            ? null
                            : _importAll,
                        icon: const Icon(Icons.download_for_offline),
                        label: AppText(
                          _activeWindows.isNotEmpty
                              ? 'Import files of {name}'.replaceFirst(
                                  '{name}',
                                  _scope!.name,
                                )
                              : cameras.length == 1
                              ? 'Import all files from 1 camera'
                              : 'Import all files from ${cameras.length} cameras',
                        ),
                      ),
                      const AppText(
                        'Cameras transfer one at a time. Approve each Wi-Fi connection when asked.',
                      ),
                      if (cameras.isNotEmpty)
                        Wrap(
                          children: cameras
                              .map(
                                (camera) => TextButton.icon(
                                  onPressed: busy
                                      ? null
                                      : () => _credentials(camera.id),
                                  icon: const Icon(Icons.key),
                                  label: AppText('${camera.name} Wi-Fi'),
                                ),
                              )
                              .toList(),
                        ),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: busy
                                  ? null
                                  : () async {
                                      try {
                                        await SystemSettingsService.openWifiSettings();
                                      } catch (e) {
                                        if (mounted) {
                                          setState(() => _status = '$e');
                                        }
                                      }
                                    },
                              icon: const Icon(Icons.wifi),
                              label: const AppText('Wi-Fi settings'),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: FilledButton(
                              onPressed: busy ? null : _fetch,
                              child: const AppText('Browse files'),
                            ),
                          ),
                        ],
                      ),
                      if (busy)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          child: LinearProgressIndicator(
                            value: _loading ? null : _progress,
                          ),
                        ),
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const AppText('Also copy to Photos / Gallery'),
                        subtitle: const AppText(
                          'Originals always remain in the app.',
                        ),
                        value: _gallery,
                        onChanged: busy
                            ? null
                            : (v) => setState(() => _gallery = v!),
                      ),
                      if (_gallery &&
                          _projectFromPath() == null &&
                          !(_onlyProject && _scope != null))
                        Builder(
                          builder: (context) {
                            final names = {
                              for (final p
                                  in context.watch<ProjectService>().projects)
                                p.name,
                              'KOSMOS3D',
                            }.toList();
                            return DropdownButtonFormField<String>(
                              initialValue: names.contains(_namingProject)
                                  ? _namingProject
                                  : names.first,
                              isExpanded: true,
                              decoration: const InputDecoration(
                                labelText: 'Project name in file names',
                                isDense: true,
                              ),
                              items: [
                                for (final n in names)
                                  DropdownMenuItem(value: n, child: AppText(n)),
                              ],
                              onChanged: busy
                                  ? null
                                  : (v) => setState(() => _projectName = v),
                            );
                          },
                        ),
                      if (_gallery)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: AppText(
                            'Gallery files are named by the template in Settings > File naming, e.g. ${applyNamingTemplate(context.watch<RigGeometryService>().namingTemplate, NamingValues(project: _namingProject, camera: 'Cam', serial: '2114', original: 'GX012800.MP4', recorded: DateTime.now(), index: 1))}',
                            style: TextStyle(
                              fontSize: 11,
                              color: Theme.of(context).hintColor,
                            ),
                          ),
                        ),
                      if (_items.isNotEmpty)
                        Row(
                          children: [
                            AppText('${_selected.length} selected'),
                            const Spacer(),
                            TextButton(
                              onPressed: busy
                                  ? null
                                  : () => setState(() {
                                      if (_selected.length == _items.length) {
                                        _selected.clear();
                                      } else {
                                        _selected.addAll(
                                          List.generate(
                                            _items.length,
                                            (i) => i,
                                          ),
                                        );
                                      }
                                    }),
                              child: AppText(
                                _selected.length == _items.length
                                    ? 'Deselect all'
                                    : 'Select all',
                              ),
                            ),
                          ],
                        ),
                      if (_items.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 24),
                          child: Icon(Icons.sd_storage_outlined, size: 48),
                        )
                      else
                        for (var i = 0; i < _items.length; i++)
                          Builder(
                            builder: (_) {
                              final item = _items[i];
                              return CheckboxListTile(
                                value: _selected.contains(i),
                                onChanged: busy
                                    ? null
                                    : (v) => setState(() {
                                        if (v!) {
                                          _selected.add(i);
                                        } else {
                                          _selected.remove(i);
                                        }
                                      }),
                                title: AppText(
                                  item.filename,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: AppText(
                                  '${item.cameraName} · ${item.formattedSize}',
                                ),
                                secondary: Icon(
                                  item.isVideo
                                      ? Icons.videocam_outlined
                                      : Icons.image_outlined,
                                ),
                              );
                            },
                          ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: busy || _selected.isEmpty ? null : _transfer,
                    icon: const Icon(Icons.download),
                    label: AppText('Import ${_selected.length} files'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
