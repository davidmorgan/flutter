// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';

import 'package:process/process.dart';
import 'package:pub_semver/pub_semver.dart';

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
  });

  final String appName;
  final String dartBinary;
  bool enabled;
  final bool Function(File) isLocked;
  final Logger logger;
  final File packageConfig;
  final ProcessManager processManager;
  final Directory projectDirectory;

  var _reportedAlreadyRunning = false;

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

  /// The version of `build_runner` that the app uses, or `null` if unknown.
  late final Version? _version = _readVersion();

  Version? _readVersion() {
    try {
      final Object? graph = json.decode(
        packageConfig.parent.childFile('package_graph.json').readAsStringSync(),
      );
      if (graph case {'packages': final List<Object?> packages}) {
        for (final package in packages) {
          if (package case {'name': 'build_runner', 'version': final String version}) {
            return Version.parse(version);
          }
        }
      }
    } on FileSystemException {
      // Unknown.
    } on FormatException {
      // Unknown.
    }
    return null;
  }

  /// Whether `build` has `--json`.
  bool get _hasJson => switch (_version) {
    final Version version => version >= Version(2, 18, 0, pre: 'wip'),
    null => false,
  };

  /// Turns builds on or off for the rest of the session.
  void toggle() {
    enabled = !enabled;
    logger.printStatus(
      enabled
          ? 'build_runner is on: builds run before each reload and restart.'
          : 'build_runner is off. Press "G" to turn it on.',
    );
  }

  /// Builds if the app uses `build_runner` and builds are on or [evenIfOff].
  ///
  /// Returns `false` if the build failed.
  Future<bool> run({bool evenIfOff = false}) async {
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

    final stopwatch = Stopwatch()..start();
    final String? failure = await _build();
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
    final warnings = <String>[];
    Status status = logger.startProgress('Running build_runner ("G" turns it off)...');
    try {
      final Process process = await processManager.start(<String>[
        dartBinary,
        'run',
        'build_runner',
        'build',
        if (_hasJson) '--json',
      ], workingDirectory: projectDirectory.path);
      final output = StringBuffer();
      final errors = <String>[];
      String? activity;
      void showActivity(String newActivity) {
        if (activity == newActivity) {
          return;
        }
        activity = newActivity;
        status.cancel();
        status = logger.startProgress(newActivity);
      }

      const compiling =
          'Compiling builders for build_runner. This is slow, but only needed when they change...';
      void onLine(String line) {
        if (_hasJson) {
          switch (_decode(line)) {
            case {'event': 'progress', 'activity': 'compile'}:
              showActivity(compiling);
            case {'event': 'progress', 'activity': 'build', 'builder': final String builder}:
              showActivity('Running build_runner: $builder...');
            case {'event': 'log', 'message': final String message} &&
                final Map<String, Object?> log:
              if (log['level'] == 'WARNING') {
                warnings.add(message);
              }
              output.writeln(message);
              for (final detail in <String>['error', 'stackTrace']) {
                if (log[detail] case final String value) {
                  output.writeln(value);
                }
              }
            case {'event': 'result', 'errors': final List<Object?> resultErrors}:
              errors.addAll(resultErrors.map((Object? e) => '$e'));
            case {'event': String()}:
              // Not needed, or from a later version.
              break;
            default:
              output.writeln(line);
          }
        } else {
          output.writeln(line);
          if (line.contains(_compilingBuilders)) {
            showActivity(compiling);
          }
        }
      }

      await Future.wait(<Future<void>>[
        for (final Stream<List<int>> stream in <Stream<List<int>>>[process.stdout, process.stderr])
          stream.transform(utf8.decoder).transform(const LineSplitter()).forEach(onLine),
      ]);
      if (await process.exitCode == 0) {
        return null;
      }
      // If it didn't report errors then show everything.
      return errors.isEmpty ? '$output' : errors.join('\n');
    } finally {
      status.stop();
      warnings.forEach(logger.printWarning);
    }
  }

  static Object? _decode(String line) {
    try {
      return json.decode(line);
    } on FormatException {
      return null;
    }
  }

  /// In the output of versions of `build_runner` without `--json`, from 2.10.5,
  /// when they start to compile builders.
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
