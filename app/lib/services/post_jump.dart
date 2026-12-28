import 'package:flutter/foundation.dart';

/// A post to show in the saved page, asked for by a page on top of it. The
/// shell closes those pages and passes the request on (v1.20 build 218).
class PostJump {
  PostJump._();

  static final ValueNotifier<({String platform, String postId})?> request =
      ValueNotifier(null);

  static void to(String platform, String postId) =>
      request.value = (platform: platform, postId: postId);
}
