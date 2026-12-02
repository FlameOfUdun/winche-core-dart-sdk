@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';
import 'package:winche_core/winche_core.dart';

/// The folder name before 1.2.0: the user's id alone.
String _oldKey(String id) => sha256.convert(utf8.encode(id)).toString().substring(0, 32);

void main() {
  final user = WincheIdentity('beaa5170-2278-4c64-95ec-46a3dc1985d9');
  var n = 0;
  WincheApp app(WincheOptions options) => Winche.initializeApp(name: 'folders-${n++}', options: options);
  tearDown(() => Winche.deinitializeAll());

  group('storageKeyFor', () {
    test('the same server and project: the same key, however the address is written', () {
      final a = app(WincheOptions(baseUrl: Uri.parse('https://Platform.example.com/projects/p1/')));
      final b = app(WincheOptions(baseUrl: Uri.parse('https://platform.example.com/projects/p1')));
      expect(a.storageKeyFor(user), b.storageKeyFor(user));
      expect(a.storageKeyFor(user), hasLength(32));
      expect(a.storageKeyFor(user), isNot(user.storageKey));
    });

    test('another server, project or emulator: another key', () {
      final keys = {
        app(WincheOptions(baseUrl: Uri.parse('https://platform.example.com/projects/p1'))).storageKeyFor(user),
        app(WincheOptions(baseUrl: Uri.parse('https://platform.example.com/projects/p2'))).storageKeyFor(user),
        app(WincheOptions(baseUrl: Uri.parse('http://localhost:5092/projects/p1'))).storageKeyFor(user),
        app(WincheOptions(projectId: 'other', baseUrl: Uri.parse('https://platform.example.com/projects/p1'))).storageKeyFor(user),
        (app(WincheOptions(baseUrl: Uri.parse('https://platform.example.com/projects/p1')))..useEmulator()).storageKeyFor(user),
      };
      expect(keys, hasLength(5));
    });

    test('no address at all: the user alone, as before', () {
      expect(app(const WincheOptions()).storageKeyFor(user), user.storageKey);
    });
  });

  group('storageFolder', () {
    late Directory root;
    setUp(() => root = Directory.systemTemp.createTempSync('winche-folders-'));
    tearDown(() => root.deleteSync(recursive: true));
    WincheApp platform() => app(WincheOptions(baseUrl: Uri.parse('https://platform.example.com/projects/p1')));

    test("adopts the user's folder from before (unmarked) once, marked with its server from then on", () async {
      final old = Directory('${root.path}/winche/${_oldKey(user.id)}/database')..createSync(recursive: true);
      File('${old.path}/outbox').writeAsStringSync('unsent');
      final a = platform();
      final folder = await a.storageFolder(root.path, user);
      expect(folder, '${root.path}/winche/${a.storageKeyFor(user)}');
      expect(File('$folder/database/outbox').readAsStringSync(), 'unsent');
      expect(Directory('${root.path}/winche/${_oldKey(user.id)}').existsSync(), isFalse);
      expect(File('$folder/.scope').readAsStringSync(), 'https://platform.example.com/projects/p1');
    });

    test('two products opening at once adopt it once', () async {
      Directory('${root.path}/winche/${_oldKey(user.id)}/storage').createSync(recursive: true);
      final a = platform();
      final both = await Future.wait([a.storageFolder(root.path, user), a.storageFolder(root.path, user)]);
      expect(both[0], both[1]);
      expect(Directory('${both[0]}/storage').existsSync(), isTrue);
    });

    test("a folder marked with another server isn't adopted", () async {
      final old = Directory('${root.path}/winche/${_oldKey(user.id)}')..createSync(recursive: true);
      File('${old.path}/.scope').writeAsStringSync('http://localhost:5092/projects/p1');
      final folder = await platform().storageFolder(root.path, user);
      expect(Directory(folder).listSync().map((e) => e.uri.pathSegments.where((s) => s.isNotEmpty).last), ['.scope']);
      expect(old.existsSync(), isTrue);
    });

    test("this server's folder, once there, is used; an unmarked old one beside it is left alone", () async {
      final a = platform();
      final mine = Directory('${root.path}/winche/${a.storageKeyFor(user)}/database')..createSync(recursive: true);
      final old = Directory('${root.path}/winche/${_oldKey(user.id)}')..createSync(recursive: true);
      expect(await a.storageFolder(root.path, user), mine.parent.path);
      expect(old.existsSync(), isTrue);
    });
  });
}
