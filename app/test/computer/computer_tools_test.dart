import 'package:minerva/computer/computer.dart';
import 'package:minerva/computer/computer_tools.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _channel = MethodChannel(Computer.channelName);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<MethodCall> calls;
  late Map<String, Object? Function(MethodCall)> replies;
  late ComputerTools tools;

  Map<String, Object?> shot(int width, int height) => {
        'jpeg': Uint8List.fromList([0xff, 0xd8, 0xff, 0xe0]),
        'width': width,
        'height': height,
        'originX': 0.0,
        'originY': 25.0,
        'scale': 1.5,
      };

  setUp(() {
    calls = [];
    replies = {
      'screenshot': (c) => (c.arguments as Map?)?['region'] == null ? shot(1280, 800) : shot(1024, 512),
      'elementAt': (_) => {'line': 'button "Comprar ahora"', 'app': 'Safari', 'pid': 7},
      'click': (c) => 'clicked',
      'move': (c) => 'moved',
      'drag': (c) => 'dragged',
      'type': (c) => 'typed 5 characters',
      'key': (c) => 'pressed',
      'scroll': (c) => 'scrolled',
      'open': (c) => 'opened',
      'activate': (c) => 'activated',
      'tree': (c) => {
            'text': 'Safari window "Iberia"\n[1] field "Email" = ""\n[2] button "Continuar"\n [3] link "Ayuda"\n'
                '[4] "Vuelos"\n[5] popup "Idioma"',
            'count': 5,
            'app': 'Safari',
            'pid': 7,
          },
      'apps': (c) => [
            {'name': 'Safari', 'pid': 7, 'bundleId': 'com.apple.Safari', 'active': true},
            {'name': 'Google Chrome', 'pid': 9, 'bundleId': 'com.google.Chrome', 'active': false},
          ],
      'requestPermissions': (_) => {'accessibility': false, 'screen': false},
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (c) async {
      calls.add(c);
      final reply = replies[c.method];
      if (reply == null) throw MissingPluginException();
      return reply(c);
    });
    tools = ComputerTools(settle: Duration.zero, look: Duration.zero);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
  });

  Map<Object?, Object?> argsOf(String method) => calls.lastWhere((c) => c.method == method).arguments as Map;
  Iterable<MethodCall> callsOf(String method) => calls.where((c) => c.method == method);

  test('the Mac by accessibility tree and by pixels: ui_tree, screen, zoom and the actions', () {
    final names = [for (final t in tools.tools) t.name];
    expect(names, [
      'ui_tree', 'screen', 'zoom', 'apps', 'windows', 'click', 'type_text', 'press_key', 'scroll', 'open', //
      'activate', 'batch',
    ]);
    Iterable<Object?> props(String name) =>
        (tools.tools.firstWhere((t) => t.name == name).inputSchema['properties'] as Map).keys;
    expect(props('click'), containsAll(['index', 'x', 'y', 'button', 'count', 'modifiers', 'to_x', 'to_y', 'tree']));
    expect(props('type_text'), containsAll(['text', 'index', 'tree']));
    expect(props('open'), containsAll(['target', 'tree', 'screenshot', 'visible']));
    expect(props('activate'), containsAll(['pid', 'app', 'tree', 'screenshot', 'visible']));
    expect(props('batch'), containsAll(['steps', 'tree', 'screenshot']));
    for (final n in ['click', 'type_text', 'press_key', 'scroll']) {
      expect(props(n), contains('visible'), reason: n);
    }
  });

  group('ui_tree', () {
    test('reads the front window, or app pid; its indexes are what click and type_text take', () async {
      final r = await tools.call('ui_tree', {});
      expect(r.isError, isFalse);
      expect(r.text, startsWith('Safari window "Iberia"\n[1] field "Email"'));
      expect(r.text, isNot(contains('few accessible elements')));
      expect(argsOf('tree'), {'maxNodes': 200});
      await tools.call('ui_tree', {'pid': 9});
      expect(argsOf('tree'), {'pid': 9, 'maxNodes': 200});
    });

    test('region is [x0,y0,x1,y1] pixels of the last screen, sent as screen points', () async {
      final none = await tools.call('ui_tree', {
        'region': [0, 0, 10, 10],
      });
      expect(none.isError, isTrue);
      expect(none.text, contains('call screen first'));
      await tools.call('screen', {});
      await tools.call('ui_tree', {
        'region': [100, 200, 500, 400],
      });
      expect(argsOf('tree'), {
        'maxNodes': 200,
        'region': [150.0, 325.0, 600.0, 300.0],
      });
      for (final bad in [
        [1, 2, 3],
        [10, 10, 5, 20],
      ]) {
        expect((await tools.call('ui_tree', {'region': bad})).isError, isTrue, reason: '$bad');
      }
    });

    test('a window with few elements points to screen and pixels', () async {
      replies['tree'] = (_) => {'text': 'Figma window "x"\n[1] button "Menu"', 'count': 1, 'app': 'Figma', 'pid': 3};
      final r = await tools.call('ui_tree', {});
      expect(r.text, contains('few accessible elements: use screen and click by pixels'));
    });

    test('does not move Minerva out of the way', () {
      expect(ComputerTools.needsScreen('ui_tree', {}), isFalse);
    });
  });

  group('click and type_text by index', () {
    test('need a ui_tree first and an index it listed', () async {
      final before = await tools.call('click', {'index': 2});
      expect(before.isError, isTrue);
      expect(before.text, contains('call ui_tree first'));
      await tools.call('ui_tree', {});
      final unknown = await tools.call('click', {'index': 42});
      expect(unknown.isError, isTrue);
      expect(unknown.text, contains('Unknown element [42]'));
      expect((await tools.call('type_text', {'text': 'x', 'index': 42})).isError, isTrue);
      expect(callsOf('click'), isEmpty);
      expect(callsOf('type'), isEmpty);
    });

    test('a click on an element goes to native by index, with button, count and modifiers', () async {
      await tools.call('ui_tree', {});
      // No screenshot needed: the index is enough.
      replies['click'] = (_) => 'pressed [2] button "Continuar"';
      final pressed = await tools.call('click', {'index': 2});
      expect(argsOf('click'), {'index': 2, 'button': 'left', 'count': 1});
      expect(pressed.text, 'pressed [2] button "Continuar"');
      expect(callsOf('elementAt'), isEmpty);

      replies['click'] = (_) => 'clicked [3] link "Ayuda"';
      final right = await tools.call('click', {'index': 3, 'button': 'right', 'count': 2, 'modifiers': 'cmd'});
      expect(argsOf('click'), {'index': 3, 'button': 'right', 'count': 2, 'modifiers': 'cmd'});
      expect(right.text, 'cmd-right-double-clicked [3] link "Ayuda"');

      // Something on top of the element got the click: native says what, on a line of its own.
      replies['click'] = (_) => 'clicked [3] link "Ayuda"\nbutton "Aceptar cookies" was on top of it there';
      final covered = await tools.call('click', {'index': 3});
      expect(covered.text, 'clicked [3] link "Ayuda", but button "Aceptar cookies" was on top of it there');
    });

    test('count 0 hovers over the element; a drag stays in pixels', () async {
      await tools.call('ui_tree', {});
      final hover = await tools.call('click', {'index': 5, 'count': 0});
      expect(argsOf('move'), {'index': 5});
      expect(hover.text, 'moved the pointer to [5] popup "Idioma"');
      await tools.call('screen', {});
      final drag = await tools.call('click', {'index': 5, 'x': 1, 'y': 1, 'to_x': 10, 'to_y': 10});
      expect(drag.isError, isTrue);
      expect(callsOf('drag'), isEmpty);
    });

    test('type_text into an element focuses it first, in native', () async {
      await tools.call('ui_tree', {});
      replies['type'] = (_) => 'focused [1], typed 11 characters';
      final r = await tools.call('type_text', {'text': 'ana@x.com\n', 'index': 1});
      expect(argsOf('type'), {'text': 'ana@x.com\n', 'index': 1});
      expect(r.text, 'focused [1], typed 11 characters');
    });

    test('screenshot: true after a click by index', () async {
      await tools.call('ui_tree', {});
      final r = await tools.call('click', {'index': 2, 'screenshot': true});
      expect(r.jpeg, isNotNull);
      expect(r.text, contains('Screenshot of the main display'));
    });

    test('a stale index is native\'s error, passed on', () async {
      await tools.call('ui_tree', {});
      replies['click'] = (_) =>
          throw PlatformException(code: 'gone', message: 'The element is no longer on screen: call ui_tree again');
      final r = await tools.call('click', {'index': 2});
      expect(r.isError, isTrue);
      expect(r.text, contains('call ui_tree again'));
    });
  });

  group('click', () {
    test('pixels need a screenshot and convert to screen points', () async {
      final r = await tools.call('click', {'x': 10, 'y': 10});
      expect(r.isError, isTrue);
      expect(r.text, contains('call screen first'));

      final screen = await tools.call('screen', {});
      expect(screen.jpeg, isNotNull);
      expect(screen.png, isNull);
      expect(screen.text, contains('1280×800'));

      final click = await tools.call('click', {'x': 100, 'y': 200});
      expect(click.isError, isFalse);
      expect(argsOf('elementAt'), {'x': 150.0, 'y': 325.0});
      expect(argsOf('click'), {'x': 150.0, 'y': 325.0, 'button': 'left', 'count': 1});
      // The element under the point describes the click in the result.
      expect(click.text, 'clicked image (100,200) on button "Comprar ahora" in Safari');
      expect(click.jpeg, isNull);
    });

    test('x and y are required', () async {
      await tools.call('screen', {});
      final r = await tools.call('click', {'x': 10});
      expect(r.isError, isTrue);
      expect(callsOf('click'), isEmpty);
    });

    test('button, count and modifiers', () async {
      await tools.call('screen', {});
      final double = await tools.call('click', {'x': 10, 'y': 20, 'count': 2});
      expect(argsOf('click'), {'x': 15.0, 'y': 55.0, 'button': 'left', 'count': 2});
      expect(double.text, startsWith('double-clicked'));

      final right = await tools.call('click', {'x': 10, 'y': 20, 'button': 'right'});
      expect(argsOf('click'), {'x': 15.0, 'y': 55.0, 'button': 'right', 'count': 1});
      expect(right.text, startsWith('right-clicked'));

      final cmd = await tools.call('click', {'x': 10, 'y': 20, 'button': 'middle', 'count': 7, 'modifiers': 'cmd+shift'});
      expect(argsOf('click'), {'x': 15.0, 'y': 55.0, 'button': 'middle', 'count': 3, 'modifiers': 'cmd+shift'});
      expect(cmd.text, startsWith('cmd+shift-middle-triple-clicked'));
    });

    test('pixels outside the last screenshot are rejected', () async {
      await tools.call('screen', {});
      final r = await tools.call('click', {'x': 2000, 'y': 10});
      expect(r.isError, isTrue);
      expect(callsOf('click'), isEmpty);
    });

    test('screenshot: true returns a fresh screenshot that becomes the last one', () async {
      await tools.call('screen', {'window_id': 77});
      final r = await tools.call('click', {'x': 10, 'y': 20, 'screenshot': true});
      expect(r.text, startsWith('clicked image (10,20)'));
      expect(r.text, contains('Screenshot of the window 77'));
      expect(r.jpeg, isNotNull);
      // The same window as the last screen.
      expect(argsOf('screenshot'), {'windowId': 77});
      expect(callsOf('screenshot'), hasLength(2));
    });

    test('screenshot: true falls back to the display when the window closed', () async {
      await tools.call('screen', {'window_id': 77});
      replies['screenshot'] = (c) => (c.arguments as Map?)?['windowId'] == null
          ? shot(1280, 800)
          : throw PlatformException(code: 'not_found', message: 'No on-screen window with id 77');
      final r = await tools.call('press_key', {'combo': 'cmd+w', 'screenshot': true});
      expect(r.isError, isFalse);
      expect(r.text, contains('Screenshot of the main display'));
    });
  });

  test('click count 0 only moves the pointer (hover); to_x,to_y drag', () async {
    await tools.call('screen', {});
    final move = await tools.call('click', {'x': 10, 'y': 20, 'count': 0});
    expect(argsOf('move'), {'x': 15.0, 'y': 55.0});
    expect(move.text, 'moved the pointer to image (10,20) on button "Comprar ahora" in Safari');
    expect(callsOf('click'), isEmpty);

    final drag = await tools.call('click', {'x': 10, 'y': 20, 'to_x': 100, 'to_y': 200, 'modifiers': 'alt'});
    expect(argsOf('drag'), {'x': 15.0, 'y': 55.0, 'toX': 150.0, 'toY': 325.0, 'modifiers': 'alt'});
    expect(drag.text, 'alt-dragged image (10,20) to (100,200)');
    expect(callsOf('click'), isEmpty);

    final bad = await tools.call('click', {'x': 10, 'y': 20, 'to_x': 5000, 'to_y': 200});
    expect(bad.isError, isTrue);
    expect(bad.text, contains('to_x,to_y'));
    final half = await tools.call('click', {'x': 10, 'y': 20, 'to_x': 100});
    expect(half.isError, isTrue);
    expect(callsOf('drag'), hasLength(1));
  });

  group('zoom', () {
    test('a region of the last screen reaches native as screen points, and does not change x,y', () async {
      final none = await tools.call('zoom', {
        'region': [0, 0, 100, 100],
      });
      expect(none.isError, isTrue);
      expect(none.text, contains('call screen first'));

      await tools.call('screen', {});
      final r = await tools.call('zoom', {
        'region': [100, 200, 500, 400],
      });
      expect(r.isError, isFalse);
      expect(r.jpeg, isNotNull);
      expect(r.text, contains('1024×512'));
      expect(r.text, contains('2.6×'));
      expect(argsOf('screenshot'), {
        'region': [150.0, 325.0, 600.0, 300.0],
      });

      // x,y are still pixels of the 1280×800 screen, not of the zoom.
      await tools.call('click', {'x': 1200, 'y': 700});
      expect(argsOf('click'), {'x': 1800.0, 'y': 1075.0, 'button': 'left', 'count': 1});
    });

    test('of a window screenshot zooms that window', () async {
      await tools.call('screen', {'window_id': 77});
      await tools.call('zoom', {
        'region': [0, 0, 10, 10],
      });
      expect(argsOf('screenshot'), {
        'windowId': 77,
        'region': [0.0, 25.0, 15.0, 15.0],
      });
    });

    test('a malformed region is rejected', () async {
      await tools.call('screen', {});
      for (final region in [
        [1, 2, 3],
        [10, 10, 5, 20],
        [0, 0, 2000, 10],
        'top',
      ]) {
        final r = await tools.call('zoom', {'region': region});
        expect(r.isError, isTrue, reason: '$region');
      }
      expect(callsOf('screenshot'), hasLength(1));
    });
  });

  group('keyboard', () {
    test('type_text maps the text', () async {
      final r = await tools.call('type_text', {'text': 'hola\n'});
      expect(argsOf('type'), {'text': 'hola\n'});
      expect(r.text, 'typed 5 characters');
    });

    test('press_key maps the combo and repeat, destructive ones too', () async {
      await tools.call('press_key', {'combo': 'cmd+t'});
      expect(argsOf('key'), {'combo': 'cmd+t'});
      await tools.call('press_key', {'combo': 'cmd+delete'});
      expect(argsOf('key'), {'combo': 'cmd+delete'});
      await tools.call('press_key', {'combo': 'down', 'repeat': 4});
      expect(argsOf('key'), {'combo': 'down', 'repeat': 4});
    });
  });

  test('scroll takes a direction and amount, over an optional point', () async {
    await tools.call('scroll', {'direction': 'down'});
    expect(argsOf('scroll'), {'dx': 0, 'dy': 5});
    await tools.call('scroll', {'direction': 'left', 'amount': 2});
    expect(argsOf('scroll'), {'dx': -2, 'dy': 0});
    await tools.call('screen', {});
    final r = await tools.call('scroll', {'direction': 'up', 'amount': 3, 'x': 10, 'y': 20, 'modifiers': 'shift'});
    expect(argsOf('scroll'), {'dx': 0, 'dy': -3, 'x': 15.0, 'y': 55.0, 'modifiers': 'shift'});
    expect(r.text, 'scrolled up 3 at image (10,20)');
    final bad = await tools.call('scroll', {'direction': 'sideways'});
    expect(bad.isError, isTrue);
  });

  test('screen waits first when asked, at most maxWait', () async {
    final r = await tools.call('screen', {'wait': 0.01});
    expect(r.jpeg, isNotNull);
    expect(r.text, startsWith('waited 0.01s\nScreenshot of the main display, 1280×800 px'));
    expect(ComputerTools.maxWait, 30);
  });

  test('open runs directly; activate brings a running app to the front by pid or name', () async {
    await tools.call('open', {'target': 'Safari'});
    expect(argsOf('open'), {'target': 'Safari'});
    expect((await tools.call('open', {})).isError, isTrue);

    final r = await tools.call('activate', {'pid': 42});
    expect(r.text, 'activated');
    expect(argsOf('activate'), {'pid': 42});
    await tools.call('activate', {'app': 'chrome'});
    expect(argsOf('activate'), {'pid': 9});
    await tools.call('activate', {'app': 'com.apple.safari'});
    expect(argsOf('activate'), {'pid': 7});
    final missing = await tools.call('activate', {'app': 'Figma'});
    expect(missing.isError, isTrue);
    expect(missing.text, contains('open it instead'));
    expect((await tools.call('activate', {})).isError, isTrue);
    expect(callsOf('activate'), hasLength(3));
  });

  test('background by default; visible: true reaches native for every action', () async {
    await tools.call('ui_tree', {});
    await tools.call('click', {'index': 2, 'visible': true});
    expect(argsOf('click'), {'index': 2, 'button': 'left', 'count': 1, 'visible': true});
    await tools.call('click', {'index': 5, 'count': 0, 'visible': true});
    expect(argsOf('move'), {'index': 5, 'visible': true});
    await tools.call('type_text', {'text': 'x', 'visible': true});
    expect(argsOf('type'), {'text': 'x', 'visible': true});
    await tools.call('press_key', {'combo': 'cmd+t', 'visible': true});
    expect(argsOf('key'), {'combo': 'cmd+t', 'visible': true});
    await tools.call('scroll', {'direction': 'down', 'visible': true});
    expect(argsOf('scroll'), {'dx': 0, 'dy': 5, 'visible': true});
    await tools.call('open', {'target': 'Safari', 'visible': true});
    expect(argsOf('open'), {'target': 'Safari', 'visible': true});
    await tools.call('activate', {'app': 'chrome', 'visible': true});
    expect(argsOf('activate'), {'pid': 9, 'visible': true});
    // Background is the default: no flag sent.
    await tools.call('press_key', {'combo': 'tab', 'visible': false});
    expect(argsOf('key'), {'combo': 'tab'});
  });

  test('pixels of a window screenshot go to that window, even when it is covered', () async {
    await tools.call('screen', {'window_id': 77});
    await tools.call('click', {'x': 10, 'y': 20});
    expect(argsOf('elementAt'), {'x': 15.0, 'y': 55.0, 'windowId': 77});
    expect(argsOf('click'), {'x': 15.0, 'y': 55.0, 'button': 'left', 'count': 1, 'windowId': 77});
    replies['move'] = (_) => 'hovered (15,55) in Safari';
    final hover = await tools.call('click', {'x': 10, 'y': 20, 'count': 0});
    expect(argsOf('move'), {'x': 15.0, 'y': 55.0, 'windowId': 77});
    expect(hover.text, 'hovered image (10,20) on button "Comprar ahora" in Safari');
    await tools.call('scroll', {'direction': 'down', 'x': 10, 'y': 20});
    expect(argsOf('scroll'), {'dx': 0, 'dy': 5, 'x': 15.0, 'y': 55.0, 'windowId': 77});
  });

  test('screen of a window passes windowId', () async {
    await tools.call('screen', {'window_id': 77});
    expect(argsOf('screenshot'), {'windowId': 77});
  });

  test('missing permission requests it once and tells the model', () async {
    replies['screenshot'] = (_) => throw PlatformException(code: 'no_screen', message: 'Screen Recording permission missing');
    final r = await tools.call('screen', {});
    expect(r.isError, isTrue);
    expect(r.text, contains('System Settings'));
    await tools.call('screen', {});
    expect(callsOf('requestPermissions').length, 1);
  });

  test('every tool is handled and has an object schema, without a risky flag', () {
    for (final t in tools.tools) {
      expect(tools.handles(t.name), isTrue);
      expect(t.inputSchema['type'], 'object');
      expect((t.inputSchema['properties'] as Map?)?.containsKey('risky') ?? false, isFalse, reason: t.name);
    }
    expect(tools.handles('show'), isFalse);
  });

  test('visible actions move Minerva out of the way; background ones and reads do not', () {
    for (final n in ['click', 'type_text', 'press_key', 'scroll', 'open', 'activate']) {
      expect(ComputerTools.needsScreen(n, {}), isFalse, reason: n);
      expect(ComputerTools.needsScreen(n, {'visible': true}), isTrue, reason: n);
    }
    // Visible anyway: drags, modifier clicks and scrolls, right or middle clicks.
    expect(ComputerTools.needsScreen('click', {'to_x': 1, 'to_y': 2}), isTrue);
    expect(ComputerTools.needsScreen('click', {'modifiers': 'cmd'}), isTrue);
    expect(ComputerTools.needsScreen('click', {'modifiers': ' '}), isFalse);
    expect(ComputerTools.needsScreen('click', {'button': 'right'}), isTrue);
    expect(ComputerTools.needsScreen('click', {'button': 'left'}), isFalse);
    expect(ComputerTools.needsScreen('scroll', {'modifiers': 'shift'}), isTrue);
    expect(ComputerTools.needsScreen('screen', {}), isTrue);
    expect(ComputerTools.needsScreen('screen', {'window_id': 7}), isFalse);
    for (final n in ['ui_tree', 'zoom', 'apps', 'windows', 'run_command', 'show']) {
      expect(ComputerTools.needsScreen(n, {}), isFalse, reason: n);
    }
  });

  group('tree option and batch', () {
    test('tree: true returns a fresh ui_tree right after an action and updates indexes', () async {
      await tools.call('ui_tree', {});
      replies['tree'] = (_) => {
            'text': 'Safari window "Paso 2"\n[1] button "Confirmar"\n[2] link "Cancelar"\n[3] "A"\n[4] "B"\n[5] "C"',
            'count': 5,
            'app': 'Safari',
            'pid': 7,
          };
      final r = await tools.call('click', {'index': 2, 'tree': true});
      expect(r.isError, isFalse);
      expect(r.text, contains('clicked [2] button "Continuar"'));
      expect(r.text, contains('Safari window "Paso 2"'));
      expect(r.text, contains('[1] button "Confirmar"'));
      // Next click uses the updated tree directly without an extra ui_tree turn.
      final r2 = await tools.call('click', {'index': 1});
      expect(r2.isError, isFalse);
      expect(r2.text, contains('[1] button "Confirmar"'));
    });

    test('batch chains actions in order and inspects once at the end', () async {
      await tools.call('screen', {});
      final r = await tools.call('batch', {
        'steps': [
          {'action': 'click', 'args': {'x': 100, 'y': 200}},
          {'action': 'type_text', 'args': {'text': 'hola'}},
          {'action': 'press_key', 'args': {'combo': 'return'}},
        ],
        'screenshot': true,
      });
      expect(r.isError, isFalse);
      expect(r.text, contains('clicked image (100,200)'));
      expect(r.text, contains('typed 5 characters'));
      expect(r.text, contains('pressed'));
      expect(r.jpeg, isNotNull);
      // Only the initial screen + the single end-of-batch screenshot.
      expect(callsOf('screenshot').length, 2);
    });

    test('batch supports tree: true at the end and stops on first error', () async {
      await tools.call('ui_tree', {});
      final ok = await tools.call('batch', {
        'steps': [
          {'action': 'type_text', 'args': {'index': 1, 'text': 'a@b.com'}},
          {'action': 'click', 'args': {'index': 2}},
        ],
        'tree': true,
      });
      expect(ok.isError, isFalse);
      expect(ok.text, contains('Safari window "Iberia"'));

      final fail = await tools.call('batch', {
        'steps': [
          {'action': 'click', 'args': {'index': 2}},
          {'action': 'click', 'args': {'index': 99}},
          {'action': 'press_key', 'args': {'combo': 'return'}},
        ],
      });
      expect(fail.isError, isTrue);
      expect(fail.text, contains('step 2 (click) failed'));
      expect(fail.text, contains('Unknown element [99]'));
      expect(callsOf('key'), isEmpty);
    });

    test('needsScreen checks nested batch steps', () {
      expect(
        ComputerTools.needsScreen('batch', {
          'steps': [
            {'action': 'click', 'args': {'index': 1}},
            {'action': 'type_text', 'args': {'text': 'hi'}},
          ],
        }),
        isFalse,
      );
      expect(
        ComputerTools.needsScreen('batch', {
          'steps': [
            {'action': 'click', 'args': {'index': 1}},
            {'action': 'click', 'args': {'x': 10, 'y': 10, 'visible': true}},
          ],
        }),
        isTrue,
      );
    });
  });
}
