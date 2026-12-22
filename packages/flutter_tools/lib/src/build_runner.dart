// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:process/process.dart';

import 'base/error_handling_io.dart';
import 'base/file_system.dart';
import 'base/io.dart';
import 'base/logger.dart';
import 'base/utils.dart';
import 'package_graph.dart';

/// Runs `build_runner` for apps that depend on it.
class BuildRunner {
  BuildRunner({
    required this.appName,
    required this.dartBinary,
    required this.enabled,
    this.isLocked = isLockedByAnotherProcess,
    required this.logger,
    required this.packageConfig,
    required this.processManager,
    required this.projectDirectory,
    this.stopwatchFactory = const StopwatchFactory(),
  });

  final String appName;
  final String dartBinary;
  bool enabled;
  final bool Function(File) isLocked;
  final Logger logger;
  final File packageConfig;
  final ProcessManager processManager;
  final Directory projectDirectory;
  final StopwatchFactory stopwatchFactory;

  /// Whether the user turned builds on, so slow builds don't turn them off.
  var _keepOn = false;

  var _reportedAlreadyRunning = false;

  /// If a build before a reload takes longer than this, turn builds off.
  static const slowBuild = Duration(seconds: 3);

  /// Whether the app depends directly on `build_runner`.
  late final bool isUsed = _computeIsUsed();

  bool _computeIsUsed() {
    final File file = packageConfig.parent.childFile('package_graph.json');
    try {
      final graph = PackageGraph.fromJson(file, json.decode(file.readAsStringSync()));
      return (graph.dependencies[appName]?.contains('build_runner') ?? false) ||
          (graph.devDependencies[appName]?.contains('build_runner') ?? false);
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
  }

  /// Turns builds on or off for the rest of the session.
  void toggle() {
    enabled = !enabled;
    _keepOn = enabled;
    logger.printStatus(
      enabled
          ? 'build_runner is on: builds run before each reload and restart.'
          : 'build_runner is off. Press "G" to turn it on.',
    );
  }

  /// Builds if the app uses `build_runner` and builds are on or [evenIfOff].
  ///
  /// If [isReload] and the build is slow, turns builds off. The user can turn
  /// them on again.
  ///
  /// Returns `false` if the build failed.
  Future<bool> run({bool evenIfOff = false, bool isReload = false}) async {
    if (!(enabled || evenIfOff) || !isUsed) {
      return true;
    }
    // A new `build_runner` makes a running `watch` exit, so don't start one.
    if (_lockFiles.any(isLocked)) {
      if (!_reportedAlreadyRunning) {
        logger.printStatus('build_runner is already running; leaving builds to it.');
        _reportedAlreadyRunning = true;
      }
      return true;
    }
    _reportedAlreadyRunning = false;

    final Stopwatch stopwatch = stopwatchFactory.createStopwatch('buildRunner')..start();
    final String? failure = await _build();
    if (isReload && stopwatch.elapsed > slowBuild && !_keepOn) {
      enabled = false;
      logger.printStatus(
        'build_runner is slow for this app, so it will not run before each reload. '
        'Press "g" to run it, or "G" to run it before each reload anyway.',
      );
    }
    if (failure != null) {
      final String elapsed = getElapsedAsMilliseconds(stopwatch.elapsed);
      logger.printError(
        'build_runner failed after $elapsed. To run without it: $turnOffHelp.\n$failure',
      );
      return false;
    }
    return true;
  }

  /// Ways to turn off builds. An IDE can't send "G".
  static const turnOffHelp =
      'press "G", pass "--no-build-runner", or run '
      '"flutter config --no-enable-build-runner"';

  /// Builds, then returns the output if the build failed or `null` if not.
  Future<String?> _build() async {
    Status status = logger.startProgress('Running build_runner ("G" turns it off)...');
    try {
      final Process process = await processManager.start(<String>[
        dartBinary,
        'run',
        'build_runner',
        'build',
      ], workingDirectory: projectDirectory.path);
      final output = StringBuffer();
      var compilingBuilders = false;
      void onLine(String line) {
        output.writeln(line);
        if (!compilingBuilders && line.contains(_compilingBuilders)) {
          compilingBuilders = true;
          status.cancel();
          status = logger.startProgress(
            'Compiling builders for build_runner. This is slow, but only needed when they change...',
          );
        }
      }

      await Future.wait(<Future<void>>[
        for (final Stream<List<int>> stream in <Stream<List<int>>>[process.stdout, process.stderr])
          stream.transform(utf8.decoder).transform(const LineSplitter()).forEach(onLine),
      ]);
      return await process.exitCode == 0 ? null : '$output';
    } finally {
      status.stop();
    }
  }

  /// In the output of released versions of `build_runner`, from 2.10.5, when
  /// they start to compile builders.
  static const _compilingBuilders = 'compiling builders';

  List<File> get _lockFiles => <File>[
    _lockDirectory(projectDirectory).childFile('build_runner.lock'),
    _lockDirectory(packageConfig.parent.parent).childFile('build_runner.workspace.lock'),
    // `build_runner daemon` has its own lock.
    projectDirectory
        .childDirectory('.dart_tool')
        .childDirectory('build_daemon')
        .childFile('.dart_build_lock'),
  ];

  Directory _lockDirectory(Directory root) =>
      root.childDirectory('.dart_tool').childDirectory('build').childDirectory('lock');

  static bool isLockedByAnotherProcess(File file) {
    final RandomAccessFile openFile;
    try {
      openFile = ErrorHandlingFileSystem.noExitOnFailure(file.openSync);
    } on FileSystemException {
      // Never created, or deleted by a daemon that exited.
      return false;
    }
    try {
      // Shared, because a build of a sibling package holds a shared lock on the
      // workspace and doesn't conflict with a build of this one.
      openFile.lockSync(FileLock.shared);
      return false;
    } on FileSystemException {
      return true;
    } finally {
      openFile.closeSync();
    }
  }
}
