// What a FEA_EVIDENCE line says about Google's GPU_ARTISAN library: the
// release, the asset and the sha256 the hook verified, per host.
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/internal.dart'
    show gpuArtisanPublishedLibraries, gpuArtisanReleaseTag;

import '../integration_test/registry_evidence.dart';

void main() {
  test('each bundled host names its library; iOS says it was relabelled', () {
    for (final host in [
      'android_arm64',
      'linux_arm64',
      'linux_x64',
      'macos_arm64',
      'windows_x64',
    ]) {
      expect(gpuArtisanLibraryOf(host), {
        'release': gpuArtisanReleaseTag,
        'asset': 'litert_lm_c_api-1.1.0.zip',
        'sha256': gpuArtisanPublishedLibraries[host]!.sha256,
      }, reason: host);
    }
    expect(gpuArtisanLibraryOf('ios_arm64'), {
      'release': 'v0.20.1',
      'asset': 'CLiteRTLM.xcframework.zip',
      'sha256': gpuArtisanPublishedLibraries['ios_arm64']!.sha256,
      'minos_relabelled': '13.0',
    });
    expect(
      gpuArtisanLibraryOf('ios_arm64', simulator: true)!['sha256'],
      gpuArtisanPublishedLibraries['ios_sim_arm64']!.sha256,
    );
  });

  test('a host it is not bundled for has none', () {
    expect(gpuArtisanLibraryOf('android_x64'), isNull);
    expect(gpuArtisanLibraryOf('fuchsia_arm64'), isNull);
  });
}
