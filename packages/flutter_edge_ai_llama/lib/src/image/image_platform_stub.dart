import 'image_host.dart';

/// The web: llamadart has no image runtime there.
ImageGenHost currentImageGenHost() => ImageGenHost.web;

/// Never: the web has no image runtime.
bool imageCancelRunsToEnd() => false;
