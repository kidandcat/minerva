// ignore_for_file: avoid_print
// Sets or checks the PIN that confirms an order is the owner's voice (VoicePin). There is no
// setting for it in the app: Minerva reads `<data dir>/voice_pin.json` (a salted PBKDF2 hash,
// mode 0600) at launch, so restart Minerva after changing it.
// Run: dart run tool/voice_pin.dart          (asks for a new PIN twice, without echo)
//      dart run tool/voice_pin.dart --check  (asks for a PIN and says whether it is the one set)
// The data dir is MINERVA_DATA_DIR, else ~/Library/Application Support/com.kidandcat.minerva.
import 'dart:io';

import 'package:minerva/voice/voice_pin.dart';

Future<void> main(List<String> args) async {
  final dir = Platform.environment['MINERVA_DATA_DIR'] ??
      '${Platform.environment['HOME']}/Library/Application Support/com.kidandcat.minerva';
  final pin = VoicePin('$dir/voice_pin.json');
  await pin.load();
  if (args.contains('--check')) {
    if (!pin.isSet) return print('no PIN set in $dir');
    print(await pin.verify(_ask('PIN: ')) ? 'that is the PIN' : 'that is not the PIN');
    return;
  }
  final first = _ask('New PIN (${VoicePin.newMinLength}-${VoicePin.maxLength} digits): ');
  if (!VoicePin.validNew(first)) {
    print('the PIN must be ${VoicePin.newMinLength} to ${VoicePin.maxLength} digits');
    exitCode = 1;
    return;
  }
  if (_ask('Again: ') != first) {
    print('they do not match');
    exitCode = 1;
    return;
  }
  await pin.set(first);
  print('PIN saved in ${pin.path}; restart Minerva to use it');
}

String _ask(String prompt) {
  stdout.write(prompt);
  final echo = stdin.hasTerminal && stdin.echoMode;
  if (stdin.hasTerminal) stdin.echoMode = false;
  try {
    return (stdin.readLineSync() ?? '').trim();
  } finally {
    if (stdin.hasTerminal) stdin.echoMode = echo;
    stdout.writeln();
  }
}
