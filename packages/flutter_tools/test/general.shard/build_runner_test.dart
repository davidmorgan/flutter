// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io' as io show Platform;
import 'dart:io' show Process;

import 'package:file/local.dart' show LocalFileSystem;
import 'package:file/memory.dart';
import 'package:flutter_tools/src/base/error_handling_io.dart';
import 'package:flutter_tools/src/base/file_system.dart' hide LocalFileSystem;
import 'package:flutter_tools/src/base/logger.dart';
import 'package:flutter_tools/src/base/platform.dart';
import 'package:flutter_tools/src/build_runner.dart';

import '../src/common.dart';
import '../src/fake_process_manager.dart';

void main() {
  late BufferLogger logger;
  late FakeProcessManager processManager;
  late FileSystem fileSystem;
  late Set<String> heldLocks;
  late String version;

  setUp(() {
    logger = BufferLogger.test();
    processManager = FakeProcessManager.empty();
    fileSystem = MemoryFileSystem.test();
    heldLocks = <String>{};
    version = '2.17.2';
  });

  void writePackageGraph(Map<String, Object?> appPackage, {String root = '/app'}) {
    fileSystem.file('$root/.dart_tool/package_graph.json')
      ..createSync(recursive: true)
      ..writeAsStringSync(
        json.encode(<String, Object?>{
          'configVersion': 1,
          'roots': <String>['app'],
          'packages': <Object?>[
            <String, Object?>{'name': 'app', ...appPackage},
            <String, Object?>{'name': 'build_runner', 'version': version},
          ],
        }),
      );
  }

  BuildRunner createBuildRunner({bool enabled = true, String root = '/app'}) => BuildRunner(
    appName: 'app',
    dartBinary: 'dart',
    enabled: enabled,
    isLocked: (File file) => heldLocks.contains(file.path),
    logger: logger,
    packageConfig: fileSystem.file('$root/.dart_tool/package_config.json'),
    processManager: processManager,
    projectDirectory: fileSystem.directory('/app'),
  );

  void expectBuild({
    List<String> options = const <String>[],
    int exitCode = 0,
    String stdout = '',
    String stderr = '',
  }) {
    processManager.addCommand(
      FakeCommand(
        command: <String>['dart', 'run', 'build_runner', 'build', ...options],
        workingDirectory: '/app',
        exitCode: exitCode,
        stdout: stdout,
        stderr: stderr,
      ),
    );
  }

  test('builds if build_runner is a dev dependency', () async {
    writePackageGraph(<String, Object?>{
      'devDependencies': <String>['build_runner'],
    });
    expectBuild();

    expect(await createBuildRunner().run(), isTrue);
    expect(processManager, hasNoRemainingExpectations);
    expect(logger.statusText, contains('"G" turns it off'));
  });

  test('builds if build_runner is a regular dependency', () async {
    writePackageGraph(<String, Object?>{
      'dependencies': <String>['build_runner'],
    });
    expectBuild();

    expect(await createBuildRunner().run(), isTrue);
    expect(processManager, hasNoRemainingExpectations);
  });

  test('does nothing without a build_runner dependency', () async {
    writePackageGraph(<String, Object?>{
      'dependencies': <String>['flutter'],
    });

    expect(await createBuildRunner().run(), isTrue);
    expect(logger.statusText, isEmpty);
  });

  test('does nothing without a package graph', () async {
    expect(await createBuildRunner().run(), isTrue);
    expect(logger.statusText, isEmpty);
  });

  test('does nothing if disabled', () async {
    writePackageGraph(<String, Object?>{
      'devDependencies': <String>['build_runner'],
    });

    expect(await createBuildRunner(enabled: false).run(), isTrue);
    expect(logger.statusText, isEmpty);
  });

  test('builds if off and asked to build even if off', () async {
    writePackageGraph(<String, Object?>{
      'devDependencies': <String>['build_runner'],
    });
    expectBuild();

    expect(await createBuildRunner(enabled: false).run(evenIfOff: true), isTrue);
    expect(processManager, hasNoRemainingExpectations);
  });

  group('isLockedByAnotherProcess', () {
    late Directory tempDir;
    late File lockFile;

    setUp(() {
      tempDir = ErrorHandlingFileSystem(
        delegate: const LocalFileSystem(),
        platform: const LocalPlatform(),
      ).systemTempDirectory.createTempSync('build_runner_test.');
      lockFile = tempDir.childFile('lock');
    });

    tearDown(() => tempDir.deleteSync(recursive: true));

    // Locks are per process, so take the lock in another one.
    Future<Process> lockInAnotherProcess(String mode) async {
      final File script = tempDir.childFile('lock.dart')
        ..writeAsStringSync('''
import 'dart:io';

Future<void> main() async {
  final file = File(r'${lockFile.path}').openSync(mode: FileMode.write);
  file.lockSync(FileLock.$mode);
  print('locked');
  await stdin.drain<void>();
  file.closeSync();
}
''');
      final Process process = await Process.start(io.Platform.resolvedExecutable, <String>[
        script.path,
      ]);
      await process.stdout.first;
      return process;
    }

    test('is false without a lock file', () {
      expect(BuildRunner.isLockedByAnotherProcess(lockFile), isFalse);
    });

    test('is false with an unlocked file', () {
      lockFile.createSync();
      expect(BuildRunner.isLockedByAnotherProcess(lockFile), isFalse);
    });

    test('is true while another process holds an exclusive lock', () async {
      final Process process = await lockInAnotherProcess('exclusive');
      expect(BuildRunner.isLockedByAnotherProcess(lockFile), isTrue);

      await process.stdin.close();
      await process.exitCode;
      expect(BuildRunner.isLockedByAnotherProcess(lockFile), isFalse);
    });

    test('is false while another process holds a shared lock', () async {
      final Process process = await lockInAnotherProcess('shared');
      expect(BuildRunner.isLockedByAnotherProcess(lockFile), isFalse);

      await process.stdin.close();
      await process.exitCode;
    });
  });

  test('toggle turns builds off then on', () async {
    writePackageGraph(<String, Object?>{
      'devDependencies': <String>['build_runner'],
    });
    final BuildRunner buildRunner = createBuildRunner()..toggle();

    expect(await buildRunner.run(), isTrue);
    expect(logger.statusText, contains('build_runner is off'));

    buildRunner.toggle();
    expectBuild();
    expect(await buildRunner.run(), isTrue);
    expect(processManager, hasNoRemainingExpectations);
  });

  test('failed build returns false and prints its output', () async {
    writePackageGraph(<String, Object?>{
      'devDependencies': <String>['build_runner'],
    });
    expectBuild(exitCode: 1, stdout: 'E bad annotation', stderr: 'on stderr');

    expect(await createBuildRunner().run(), isFalse);
    expect(logger.errorText, contains('E bad annotation'));
    expect(logger.errorText, contains('on stderr'));
  });

  test('says when builders are compiling', () async {
    writePackageGraph(<String, Object?>{
      'devDependencies': <String>['build_runner'],
    });
    expectBuild(stdout: '  compiling builders/aot\n  34s compiling builders/aot\n');

    expect(await createBuildRunner().run(), isTrue);
    expect('Compiling builders'.allMatches(logger.statusText), hasLength(1));
  });

  test('failed build says how to turn off builds without the terminal', () async {
    writePackageGraph(<String, Object?>{
      'devDependencies': <String>['build_runner'],
    });
    expectBuild(exitCode: 1);

    expect(await createBuildRunner().run(), isFalse);
    expect(logger.errorText, contains('--no-build-runner'));
  });

  group('with JSON output', () {
    late BuildRunner buildRunner;

    setUp(() {
      version = '2.18.0';
      writePackageGraph(<String, Object?>{
        'devDependencies': <String>['build_runner'],
      });
      buildRunner = createBuildRunner();
    });

    void expectJsonBuild(List<Map<String, Object?>> events, {int exitCode = 0}) => expectBuild(
      options: <String>['--json'],
      stdout: events.map((Map<String, Object?> e) => '${json.encode(e)}\n').join(),
      exitCode: exitCode,
    );

    test('shows each activity once', () async {
      expectJsonBuild(<Map<String, Object?>>[
        <String, Object?>{'event': 'start', 'formatVersion': 1},
        <String, Object?>{'event': 'progress', 'activity': 'compile'},
        for (final done in <int>[0, 1, 2])
          <String, Object?>{
            'event': 'progress',
            'activity': 'build',
            'builder': 'freezed',
            'done': done,
            'total': 2,
          },
        <String, Object?>{'event': 'from the future'},
        <String, Object?>{'event': 'result', 'success': true, 'errors': <String>[]},
      ]);

      expect(await buildRunner.run(), isTrue);
      expect('Compiling builders'.allMatches(logger.statusText), hasLength(1));
      expect('freezed'.allMatches(logger.statusText), hasLength(1));
      expect(logger.statusText, isNot(contains('event')));
    });

    test('shows warnings', () async {
      expectJsonBuild(<Map<String, Object?>>[
        <String, Object?>{'event': 'log', 'level': 'WARNING', 'message': 'old syntax'},
        <String, Object?>{'event': 'result', 'success': true, 'errors': <String>[]},
      ]);

      expect(await buildRunner.run(), isTrue);
      expect(logger.warningText, contains('old syntax'));
    });

    test('failed build without a result prints everything', () async {
      expectJsonBuild(<Map<String, Object?>>[
        <String, Object?>{
          'event': 'log',
          'level': 'SEVERE',
          'message': 'crashed',
          'error': 'cause',
          'stackTrace': 'at main',
        },
      ], exitCode: 1);

      expect(await buildRunner.run(), isFalse);
      expect(logger.errorText, stringContainsInOrder(<String>['crashed', 'cause', 'at main']));
    });

    test('failed build prints only errors', () async {
      expectJsonBuild(<Map<String, Object?>>[
        <String, Object?>{'event': 'log', 'level': 'INFO', 'message': 'detail'},
        <String, Object?>{
          'event': 'result',
          'success': false,
          'errors': <String>['bad annotation'],
        },
      ], exitCode: 1);

      expect(await buildRunner.run(), isFalse);
      expect(logger.errorText, contains('bad annotation'));
      expect(logger.errorText, isNot(contains('detail')));
    });
  });

  test('leaves building to a running build_runner', () async {
    writePackageGraph(<String, Object?>{
      'devDependencies': <String>['build_runner'],
    });
    heldLocks.add('/app/.dart_tool/build/lock/build_runner.lock');
    final BuildRunner buildRunner = createBuildRunner();

    expect(await buildRunner.run(), isTrue);
    expect(await buildRunner.run(), isTrue);
    expect('already running'.allMatches(logger.statusText), hasLength(1));
  });

  test('leaves building to a running build_runner daemon', () async {
    writePackageGraph(<String, Object?>{
      'devDependencies': <String>['build_runner'],
    });
    heldLocks.add('/app/.dart_tool/build_daemon/.dart_build_lock');

    expect(await createBuildRunner().run(), isTrue);
    expect(logger.statusText, contains('already running'));
  });

  test('leaves building to a running workspace build_runner', () async {
    writePackageGraph(<String, Object?>{
      'devDependencies': <String>['build_runner'],
    }, root: '/');
    heldLocks.add('/.dart_tool/build/lock/build_runner.workspace.lock');

    expect(await createBuildRunner(root: '').run(), isTrue);
    expect(logger.statusText, contains('already running'));
  });
}
