import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/app_text.dart';
import '../services/insta360_service.dart';
import '../services/project_service.dart';
import '../theme/app_theme.dart';

/// Cameras of the rig that are not GoPros (0 or 1 Insta360), for counters.
int instaCount(BuildContext context) =>
    context.watch<Insta360Service?>()?.count ?? 0;

/// The Insta360 in the camera list, like the GoPros. Hidden in builds without
/// the Insta360 SDK.
class InstaCard extends StatelessWidget {
  const InstaCard({super.key});

  Future<void> _add(BuildContext context, Insta360Service insta) async {
    final found = await insta.scan();
    if (found.isEmpty || !context.mounted) return;
    var id = found.keys.first;
    if (found.length > 1) {
      final picked = await _pick(context, 'Choose the Insta360', found);
      if (picked == null) return;
      id = picked;
    }
    await insta.connect(id, found[id]);
  }

  @override
  Widget build(BuildContext context) {
    final insta = context.watch<Insta360Service>();
    if (!insta.available) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final on = insta.connected;
    void open() => on
        ? showInstaSheet(context)
        : insta.known
        ? insta.connect()
        : _add(context, insta);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: insta.busy ? null : open,
        onLongPress: insta.known && !on && !insta.busy ? insta.forget : null,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: on
                          ? scheme.primary.withValues(alpha: 0.15)
                          : context.ink(0.05),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      Icons.threesixty,
                      color: on ? scheme.primary : context.ink(0.38),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          insta.name ?? 'Insta360',
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 15,
                          ),
                        ),
                        if (on) Text(_details(insta), style: _small),
                        AppText(
                          insta.recording
                              ? 'Recording'
                              : on
                              ? 'Connected (BLE)'
                              : insta.known
                              ? 'Tap to connect · hold to forget'
                              : 'Tap to add your Insta360 to the rig',
                          style: TextStyle(
                            fontSize: 12,
                            color: insta.recording
                                ? Colors.redAccent
                                : on
                                ? scheme.primary
                                : context.ink(0.6),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Icon(
                    on ? Icons.tune : Icons.add_link,
                    color: context.ink(0.6),
                  ),
                ],
              ),
              const _InstaState(),
            ],
          ),
        ),
      ),
    );
  }
}

const _small = TextStyle(fontSize: 11);

String _details(Insta360Service insta) => [
  ?insta.model,
  if (insta.battery != null) '${insta.battery} %',
  if (insta.freeBytes != null)
    '${(insta.freeBytes! / 1e9).toStringAsFixed(0)} GB',
].join(' · ');

/// What the camera is doing, or what went wrong.
class _InstaState extends StatelessWidget {
  const _InstaState();

  @override
  Widget build(BuildContext context) {
    final insta = context.watch<Insta360Service>();
    final text = insta.error ?? insta.status;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (text.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: AppText(
              text,
              style: TextStyle(
                fontSize: 12,
                color: insta.error != null
                    ? Theme.of(context).colorScheme.error
                    : context.ink(0.6),
              ),
            ),
          ),
        if (insta.busy)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: LinearProgressIndicator(value: insta.progress),
          ),
        if (insta.copying)
          TextButton.icon(
            onPressed: insta.stopCopy,
            icon: const Icon(Icons.stop, size: 18),
            label: const AppText('Stop copying'),
          ),
      ],
    );
  }
}

Future<void> showInstaSheet(BuildContext context) => showModalBottomSheet<void>(
  context: context,
  showDragHandle: true,
  isScrollControlled: true,
  builder: (_) => const SafeArea(
    child: SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(16, 0, 16, 16),
      child: InstaPanel(),
    ),
  ),
);

/// Every control of the Insta360: record, files, power and all settings the
/// camera offers in its current mode.
class InstaPanel extends StatefulWidget {
  const InstaPanel({super.key});

  @override
  State<InstaPanel> createState() => _InstaPanelState();
}

class _InstaPanelState extends State<InstaPanel> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) context.read<Insta360Service>().loadParams();
    });
  }

  Future<void> _copy(Insta360Service insta) async {
    final messenger = ScaffoldMessenger.of(context);
    final names = {
      for (final p in context.read<ProjectService>().projects) p.name: p.name,
    };
    if (names.isEmpty) {
      messenger.showSnackBar(
        const SnackBar(content: AppText('Create a project first')),
      );
      return;
    }
    final project = await _pick(context, 'Copy into project', names);
    if (project == null) return;
    final folder = project.replaceAll(RegExp(r'[^A-Za-z0-9_-]+'), '-');
    final copied = await insta.copyFiles(folder);
    if (copied != null) {
      messenger.showSnackBar(
        SnackBar(
          content: AppText('$copied files copied to Downloads/KOSMOS3D'),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final insta = context.watch<Insta360Service>();
    final usable = insta.connected && !insta.busy;
    Widget action(
      IconData icon,
      String label,
      Future<void> Function() run, {
      Color? color,
    }) => OutlinedButton.icon(
      onPressed: usable ? run : null,
      icon: Icon(icon, size: 18, color: usable ? color : null),
      label: AppText(label),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          insta.name ?? 'Insta360',
          style: Theme.of(context).textTheme.titleLarge,
        ),
        Text(
          insta.connected ? _details(insta) : '',
          style: TextStyle(color: context.ink(0.6), fontSize: 12),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            insta.recording
                ? action(
                    Icons.stop_circle_outlined,
                    'Stop recording',
                    () => insta.record(false),
                    color: Colors.redAccent,
                  )
                : action(
                    Icons.fiber_manual_record,
                    'Record',
                    () => insta.record(true),
                    color: Colors.redAccent,
                  ),
            if (!insta.recording) ...[
              action(Icons.download_outlined, 'Copy files', () => _copy(insta)),
              action(Icons.link_off, 'Disconnect', insta.disconnect),
              action(
                Icons.power_settings_new,
                'Power off',
                insta.powerOff,
                color: Colors.redAccent,
              ),
            ],
          ],
        ),
        const _InstaState(),
        const SizedBox(height: 16),
        for (final p in insta.params)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                SizedBox(
                  width: 130,
                  child: AppText(
                    p.label,
                    style: TextStyle(color: context.ink(0.75)),
                  ),
                ),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    key: ValueKey('${p.name}=${p.value}/${p.options.length}'),
                    initialValue: p.options.contains(p.value) ? p.value : null,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                    hint: AppText(p.show(p.value)),
                    items: [
                      for (final o in p.options)
                        DropdownMenuItem(value: o, child: AppText(p.show(o))),
                    ],
                    onChanged: usable && !insta.recording
                        ? (v) => insta.setParam(p.name, v!)
                        : null,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

Future<String?> _pick(
  BuildContext context,
  String title,
  Map<String, String> options,
) => showDialog<String>(
  context: context,
  builder: (dialog) => SimpleDialog(
    title: AppText(title),
    children: [
      for (final o in options.entries)
        SimpleDialogOption(
          onPressed: () => Navigator.pop(dialog, o.key),
          child: Text(o.value),
        ),
    ],
  ),
);
