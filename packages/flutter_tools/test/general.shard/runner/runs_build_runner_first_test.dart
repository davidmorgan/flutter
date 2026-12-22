// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'package:file/memory.dart';
import 'package:flutter_tools/src/artifacts.dart';
import 'package:flutter_tools/src/base/file_system.dart';
import 'package:flutter_tools/src/runner/flutter_command.dart';

import '../../src/common.dart';
import '../../src/contexts.dart';
import '../../src/fake_process_manager.dart';
import '../../src/fakes.dart';
import '../../src/package_config.dart';
import '../../src/test_flutter_command_runner.dart';

void main() {
  late FileSystem fileSystem;
  late FakeProcessManager processManager;

  setUp(() {
    fileSystem = MemoryFileSystem.test();
    fileSystem.file('pubspec.yaml').writeAsStringSync('name: app');
    writePackageConfigFiles(
      directory: fileSystem.currentDirectory,
      mainLibName: 'app',
      devDependencies: <String>['build_runner'],
    );
    processManager = FakeProcessManager.empty();
  });

  void expectBuild({int exitCode = 0}) => processManager.addCommand(
    FakeCommand(
      command: const <String>['Artifact.engineDartBinary', 'run', 'build_runner', 'build'],
      exitCode: exitCode,
    ),
  );

  /// Returns whether the command ran.
  Future<bool> run({
    List<String> args = const <String>[],
    bool featureEnabled = true,
    bool onBot = false,
  }) async {
    var ran = false;
    final command = _TestCommand(
      context: TestPubAndToolingCommandContext(
        featureFlags: TestFeatureFlags(isBuildRunnerEnabled: featureEnabled),
        toolContext: FakeToolContext(
          artifacts: Artifacts.test(),
          botDetector: FakeBotDetector(onBot),
          fs: fileSystem,
          processManager: processManager,
        ),
      ),
      onRun: () => ran = true,
    );
    await createTestCommandRunner(command).run(<String>['test_command', '--no-pub', ...args]);
    expect(processManager, hasNoRemainingExpectations);
    return ran;
  }

  test('builds first', () async {
    expectBuild();
    expect(await run(), isTrue);
  });

  test('does not run the command if the build fails', () async {
    expectBuild(exitCode: 1);
    await expectLater(run, throwsToolExit(message: 'build_runner failed'));
  });

  test('does not build on CI', () async {
    expect(await run(onBot: true), isTrue);
  });

  test('does not build with --no-build-runner', () async {
    expect(await run(args: <String>['--no-build-runner']), isTrue);
  });

  test('does not build if turned off by config', () async {
    expect(await run(featureEnabled: false), isTrue);
  });
}

class _TestCommand extends FlutterCommand<PubAndToolingCommandContext>
    with PubAndToolingCommandMixin<PubAndToolingCommandContext> {
  _TestCommand({required super.context, required this.onRun}) {
    CommonOptions.buildRunner.addTo(argParser);
    CommonOptions.pub.addTo(argParser);
  }

  final void Function() onRun;

  @override
  String get description => '';

  @override
  String get name => 'test_command';

  @override
  bool get runsBuildRunnerFirst => runsBuildRunnerByDefault;

  @override
  Future<FlutterCommandResult> runCommand() async {
    onRun();
    return FlutterCommandResult.success();
  }
}
