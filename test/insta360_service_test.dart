import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kosmos3d/services/insta360_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('kosmos/insta360');
  final calls = <MethodCall>[];
  late Map<String, Object? Function()> answers;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls.clear();
    answers = {
      'available': () => true,
      'connect': () => {'model': 'Insta360 X6', 'battery': 80, 'free': 64000},
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return answers[call.method]?.call() ?? true;
        });
  });

  test('joins the rig only while connected', () async {
    final insta = Insta360Service();
    expect(insta.rigCamera, isNull);
    expect(await insta.connect('AA', 'X6 123'), isTrue);
    expect((insta.model, insta.battery), ('Insta360 X6', 80));
    final camera = insta.rigCamera!;
    await camera.configure('video', {'Interval': 'Off'}, (_) {});
    await camera.start();
    await camera.stop();
    expect(calls.map((c) => c.method).skipWhile((m) => m != 'configure'), [
      'configure',
      'start',
      'stop',
    ]);
  });

  test('uses the camera interval only for camera timing', () async {
    final insta = Insta360Service();
    await insta.connect('AA', 'X6');
    Future<Object?> interval(String timing) async {
      await insta.rigCamera!.configure('photo', {
        'Interval': '2s',
        'Interval Timing': timing,
      }, (_) {});
      return calls.last.arguments['interval'];
    }

    expect(await interval('Camera timer'), 2.0);
    expect(await interval('App (confirmed)'), isNull);
  });

  test('a failed connection is explained and leaves the rig alone', () async {
    answers['connect'] = () =>
        throw PlatformException(code: 'INSTA360', message: 'too far away');
    final insta = Insta360Service();
    expect(await insta.connect('AA', 'X6'), isFalse);
    expect(insta.error, 'too far away');
    expect(insta.rigCamera, isNull);
  });

  test('offers every camera setting and writes it', () async {
    List<Object?> params(String iso) => [
      {
        'name': 'exposure_iso',
        'value': iso,
        'options': ['0', '100', '200'],
      },
      {
        'name': 'record_resolution',
        'value': 'RES_7680_3840P30',
        'options': ['RES_7680_3840P30'],
      },
    ];
    answers['params'] = () => params('0');
    answers['setParam'] = () => params('200');
    answers['status'] = () => {'recording': false};
    final insta = Insta360Service();
    await insta.connect('AA', 'X6');
    expect(insta.count, 1);
    await insta.loadParams();
    expect(insta.params.first.label, 'ISO');
    expect(insta.params.first.show('0'), 'Auto');
    expect(insta.params.last.show('RES_7680_3840P30'), '7680x3840, 30 fps');
    await insta.setParam('exposure_iso', '200');
    expect(calls.last.arguments, {'name': 'exposure_iso', 'value': '200'});
    expect(insta.params.first.value, '200');
    expect(await insta.powerOff(), isTrue);
    expect(insta.count, 0);
  });
}
