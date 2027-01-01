import 'dart:async';

import '../core/dev_log.dart';

/// Says in the log what the user did in a queue and how it ended, without the
/// ID, title or link of the post (v1.20 build 219).
enum QueueLog {
  upload,
  download;

  void write(String action, String result) => unawaited(
    DevLog.write('QUEUE', 'queue=$name action=$action result=$result'),
  );
}
