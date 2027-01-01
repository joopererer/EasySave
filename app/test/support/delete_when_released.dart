import 'dart:io';

/// Deletes [directory]. Windows refuses while a file in it is still open, and
/// nothing reports when the last late writer is done with it, so this tries
/// again for up to ten seconds and then lets the error through.
Future<void> deleteWhenReleased(Directory directory) async {
  final watch = Stopwatch()..start();
  while (await directory.exists()) {
    try {
      await directory.delete(recursive: true);
    } on FileSystemException {
      if (watch.elapsed > const Duration(seconds: 10)) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
}
