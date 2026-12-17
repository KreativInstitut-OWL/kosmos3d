// Renders the main screens on a narrow phone (360 x 760 dp) in German with
// enlarged text. Any RenderFlex overflow fails the test, so overlapping or
// clipped UI is caught without a device.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:kosmos3d/models/camera_device.dart';
import 'package:kosmos3d/providers/settings_provider.dart';
import 'package:kosmos3d/screens/project_flow.dart';
import 'package:kosmos3d/screens/main_menu.dart';
import 'package:kosmos3d/screens/settings.dart';
import 'package:kosmos3d/screens/rig_control_screen.dart';
import 'package:kosmos3d/screens/transfer_hub.dart';
import 'package:kosmos3d/screens/device_manager.dart';
import 'package:kosmos3d/screens/rig_settings_screen.dart';
import 'package:kosmos3d/screens/qr_config_screen.dart';
import 'package:kosmos3d/screens/camera_networks_screen.dart';
import 'package:kosmos3d/services/gopro_service.dart';
import 'package:kosmos3d/services/insta360_service.dart';
import 'package:kosmos3d/services/project_service.dart';
import 'package:kosmos3d/services/cloud_storage_service.dart';
import 'package:kosmos3d/services/upload_service.dart';
import 'package:kosmos3d/services/trajectory_service.dart';
import 'package:kosmos3d/services/orientation_service.dart';
import 'package:kosmos3d/services/rig_geometry_service.dart';
import 'package:kosmos3d/services/lidar_service.dart';
import 'package:kosmos3d/widgets/camera_bar.dart';
import 'package:kosmos3d/widgets/camera_live_monitor.dart';
import 'package:kosmos3d/widgets/gopro_media_transfer_dialog.dart';

class _Rig extends GoProService {
  _Rig(int n)
    : _cams = [
        for (var i = 1; i <= n; i++)
          CameraDevice(
            id: 'cam$i',
            name: 'GoPro 532114$i',
            customName: 'KreativCampus A0$i',
            isConnected: true,
            batteryLevel: 87,
          ),
      ];
  final List<CameraDevice> _cams;
  @override
  List<CameraDevice> get devices => _cams;
}

Future<void> _pump(
  WidgetTester tester,
  Widget child, {
  required int cameras,
  String language = 'de',
}) async {
  SharedPreferences.setMockInitialValues({'language': language});
  final rig = _Rig(cameras);
  final projects = ProjectService(loadOnStart: false);
  final settings = SettingsProvider();
  addTearDown(rig.dispose);
  addTearDown(projects.dispose);
  addTearDown(settings.dispose);
  tester.view.physicalSize = const Size(720, 1520);
  tester.view.devicePixelRatio = 2;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<GoProService>.value(value: rig),
        ChangeNotifierProvider<ProjectService>.value(value: projects),
        ChangeNotifierProvider<SettingsProvider>.value(value: settings),
        ChangeNotifierProvider(create: (_) => CloudStorageService()),
        ChangeNotifierProvider(create: (_) => UploadService()),
        ChangeNotifierProvider(create: (_) => TrajectoryService()),
        ChangeNotifierProvider(create: (_) => OrientationService()),
        ChangeNotifierProvider(create: (_) => RigGeometryService()),
        ChangeNotifierProvider(create: (_) => LidarService()),
        ChangeNotifierProvider(
          create: (_) => Insta360Service()
            ..available = true
            ..connected = true
            ..model = 'Insta360 X6'
            ..battery = 100
            ..freeBytes = 512000000000,
        ),
      ],
      child: MaterialApp(
        builder: (context, w) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(1.2)),
          child: w!,
        ),
        home: child,
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 500));
}

void main() {
  for (final language in ['de', 'en']) {
    for (final cameras in [0, 1, 3]) {
      testWidgets('project setup, $cameras cameras, $language', (t) async {
        await _pump(
          t,
          const ProjectFlowScreen(),
          cameras: cameras,
          language: language,
        );
        await t.enterText(find.byType(TextField).first, 'KreativCampus Sam');
        await t.pump();
        for (var i = 0; i < 2; i++) {
          t.widget<Stepper>(find.byType(Stepper)).onStepContinue!();
          await t.pump(const Duration(milliseconds: 500));
        }
      });
    }
    testWidgets('all cameras panel, $language', (t) async {
      await _pump(
        t,
        const Scaffold(body: SingleChildScrollView(child: AllCamerasPanel())),
        cameras: 3,
        language: language,
      );
    });
    testWidgets('camera panel, $language', (t) async {
      await _pump(
        t,
        const Scaffold(
          body: SingleChildScrollView(
            child: CameraPanel(id: 'cam1', showHeader: true),
          ),
        ),
        cameras: 3,
        language: language,
      );
    });
    for (final (name, screen) in <(String, Widget)>[
      ('home', const MainMenuScreen()),
      ('settings', const SettingsScreen()),
      ('rig control', const RigControlScreen()),
      ('transfers', const TransferHubScreen()),
      ('cameras', const DeviceManagerScreen()),
      ('rig settings', const RigSettingsScreen()),
      ('qr config', const QrConfigScreen()),
      ('camera networks', const CameraNetworksScreen()),
      ('import', const Scaffold(body: GoProMediaTransferDialog())),
    ]) {
      testWidgets('$name, $language', (t) async {
        await _pump(t, screen, cameras: 3, language: language);
      });
    }
    testWidgets('viewfinder, $language', (t) async {
      await _pump(
        t,
        const Scaffold(body: SingleChildScrollView(child: CameraLiveMonitor())),
        cameras: 3,
        language: language,
      );
    });
  }
}
