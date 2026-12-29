import 'package:flutter/foundation.dart';

import 'queue_log.dart';

/// A post to show in the saved page, asked for by a page on top of it. The
/// shell closes those pages and passes the request on (v1.20 build 218).
class PostJump {
  PostJump._();

  static final ValueNotifier<({String platform, String postId})?> request =
      ValueNotifier(null);

  /// The queue of the latest request.
  static QueueLog from = QueueLog.download;

  static void to(String platform, String postId, {required QueueLog queue}) {
    from = queue;
    request.value = (platform: platform, postId: postId);
  }

  /// The link of a post to open for a download, where the user picks the files.
  static final ValueNotifier<String?> redownload = ValueNotifier(null);
}
