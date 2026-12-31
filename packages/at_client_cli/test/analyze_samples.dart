import 'dart:io';

/// `dart analyze` over [samples], each its own library in a directory inside
/// this package, so they resolve against its dependencies.
ProcessResult analyze(List<String> samples, String dirName) {
  final dir = Directory('.dart_tool/$dirName');
  if (dir.existsSync()) dir.deleteSync(recursive: true);
  dir.createSync(recursive: true);
  for (var i = 0; i < samples.length; i++) {
    File('${dir.path}/sample_$i.dart').writeAsStringSync(samples[i]);
  }
  try {
    return Process.runSync(
        Platform.resolvedExecutable, ['analyze', '--fatal-warnings', dir.path]);
  } finally {
    dir.deleteSync(recursive: true);
  }
}
