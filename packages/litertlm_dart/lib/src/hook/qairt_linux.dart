// Opt-in Qualcomm NPU stack for Linux arm64, for hook/build.dart.
//
// Same licence as on Android (Qualcomm's AI Stack License: redistribution only
// inside an application), so the same rule: this package never ships the QNN
// runtime; an app that sets `qualcomm_npu: true` gets it at build time. Linux
// has no Maven artifact, so the source is Qualcomm's public QAIRT SDK zip —
// 3.0 GB (2.52.1.261105). The zip is read with HTTP range requests (its
// central directory, then the entries of the fourteen libraries a Linux app
// needs and two notices: 33.8 MB, measured on 2.52.1 2026-12-07), never
// downloaded whole, and every library is checked against a SHA-256 pinned
// here.
//
// Everything here works on bytes, files and an injected reader, with no hook
// types, so it can be unit-tested without running a build.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'package:litertlm_dart/src/hook/download.dart';
import 'package:litertlm_dart/src/hook/qnn_runtime.dart';
import 'package:litertlm_dart/src/runtime/npu_stacks.dart';

/// The QAIRT SDK build the Linux libraries come from.
///
/// Its own release, not [qnnRuntimeVersion]: Linux has no Maven artifact, so
/// it can take the exact QAIRT LiteRT pins (`third_party/qairt/workspace.bzl`
/// at `a5d835ce`, the LiteRT-LM 0.21 pin: 2.52.1.261105; 2.52.0.261104 at
/// `28e1e805`), which Maven Central does not carry for Android. The Linux dispatch is built against the header slice
/// `fetch_qairt_sdk_slim.py` reads from this same zip, and
/// `build_qualcomm_dispatch.sh TARGET=linux_arm64` refuses an SDK of any other
/// release.
const qairtBuild = '2.52.1.261105';

/// Qualcomm's public download of [qairtBuild] (no login). Redirects once to
/// an API gateway that serves byte ranges.
final qairtZipUrl = Uri.parse(
  'https://softwarecenter.qualcomm.com/api/download/software/sdks/'
  'Qualcomm_AI_Runtime_Community/All/$qairtBuild/v$qairtBuild.zip',
);

/// Size of `v2.52.1.261105.zip` (read from a range response, 2026-12-07). A
/// range response for any other total is a different file, and is refused.
const qairtZipLength = 3037973051;

/// SHA-256 of each library as it sits in the zip, measured from the zip by
/// range reads on 2026-12-07: the exact QAIRT LiteRT a5d835ce pins. Not run
/// on a Qualcomm Linux board (QCS8275) yet.
const qairtLinuxSha256 = {
  'libQnnHtp.so':
      '0b5a3c0fb138661baa9ef21f081c667efdb0169f53e6cd83f4668254c7dae96a',
  'libQnnSystem.so':
      '759f9c13247d73e1c7e20108b29e396c7a624240b6571173fe00050619835d32',
  'libQnnHtpV68Stub.so':
      '61c2d5db1e73abb71c6f135c85216f82c938a7b2864569d93ec6dc401884c069',
  'libQnnHtpV68Skel.so':
      '50f1a9078a06b4b853e830307b374041d9735981057a35cdab9aa4e414c9b697',
  'libQnnHtpV69Stub.so':
      'a832277b0e793ab2499bdb9ae2acc6e9e47103c3b2d0f24e4cc322e4eecfe3be',
  'libQnnHtpV69Skel.so':
      '5a427fccc7b36ebe9b4ba7d7625afcee2ea32df1ab73bcdaf78b01fd3660a1ca',
  'libQnnHtpV73Stub.so':
      'b5c95fbc91124f8f4626dc8b7f183a6aa876e6abffa79edfd0a9613bfc6d3253',
  'libQnnHtpV73Skel.so':
      '75bb3c44b98f54d2cdc8f09404944bd8ba4b64f86f426d0c27a18286744cf4f1',
  'libQnnHtpV75Stub.so':
      'be79bcf56b68dac5251d25203b5b3c415ee6b3a8aebd2a59056c5db120733331',
  'libQnnHtpV75Skel.so':
      '8eba32caa0d42eef793639b883e24c287c446dc50687606fed6f6033c70b8d8c',
  'libQnnHtpV79Stub.so':
      'f5fb2fc684c0d9a0b2915a06ee1acc6b77c53fd33d73c66eb7730d42aa6ee360',
  'libQnnHtpV79Skel.so':
      '6b43879dfc7b36bac0f3805459b28549f9f822435742f59e03a42820e12b66a3',
  'libQnnHtpV81Stub.so':
      'c7cceebe511703b26038ddbb283893790c9c9f84100f40336acacc474578b808',
  'libQnnHtpV81Skel.so':
      '3d997b549976d2305342377b3536bc5cacb3d61bcc9eec4a77604d9dd3e884f2',
};

/// Qualcomm's licence and notices, kept beside the libraries in the cache.
const qairtNoticeFiles = ['LICENSE.pdf', 'QNN_NOTICE.txt'];

/// Bumped whenever what this file writes into the cache changes for the same
/// [qairtBuild].
const qairtCacheFormat = 1;

/// File names of the libraries a complete Linux cache entry holds.
List<String> get qairtLinuxFileNames => [
  for (final n in qairtLinuxLibs) androidLibFileName(n),
];

/// Directory name of the Linux cache entry.
String qairtCacheEntryName() => 'qairt-$qairtBuild-p$qairtCacheFormat';

/// Path of [fileName] inside the zip: arm64 host libraries from the
/// OpenEmbedded set (the Ubuntu set stops at V68), Skels from the Hexagon
/// version's unsigned directory.
String qairtEntryPath(String fileName) {
  final root = 'qairt/$qairtBuild';
  final skel = RegExp(r'^libQnnHtpV(\d+)Skel\.so$').firstMatch(fileName);
  if (skel != null) {
    return '$root/lib/hexagon-v${skel.group(1)}/unsigned/$fileName';
  }
  if (qairtNoticeFiles.contains(fileName)) return '$root/$fileName';
  return '$root/lib/aarch64-oe-linux-gcc11.2/$fileName';
}

/// The Linux libraries and notices from [entries] (zip path → bytes), each
/// library checked against [qairtLinuxSha256].
({Map<String, Uint8List> libraries, Map<String, Uint8List> notices})
qairtFilesFrom(
  Map<String, Uint8List> entries, {
  Map<String, String> pins = qairtLinuxSha256,
}) {
  final libraries = <String, Uint8List>{};
  for (final f in qairtLinuxFileNames) {
    final bytes = entries[qairtEntryPath(f)];
    if (bytes == null) throw FormatException('$f is missing from QAIRT');
    final actual = sha256.convert(bytes).toString();
    if (actual != pins[f]) {
      throw StateError(
        '$f from QAIRT $qairtBuild has sha256 $actual, expected '
        '${pins[f]} — not the release this package pins',
      );
    }
    libraries[f] = bytes;
  }
  return (
    libraries: libraries,
    notices: {for (final f in qairtNoticeFiles) f: ?entries[qairtEntryPath(f)]},
  );
}

/// Every zip entry the Linux stack takes.
Set<String> get qairtEntryPaths => {
  for (final f in [...qairtLinuxFileNames, ...qairtNoticeFiles])
    qairtEntryPath(f),
};

/// Reads the Linux stack out of a local copy of the QAIRT zip.
({Map<String, Uint8List> libraries, Map<String, Uint8List> notices})
qairtFilesFromZip(File zip) {
  final length = zip.lengthSync();
  if (length != qairtZipLength) {
    throw StateError(
      '${zip.path} is $length bytes; v$qairtBuild.zip is $qairtZipLength',
    );
  }
  return qairtFilesFrom(extractZipEntriesFromFile(zip, qairtEntryPaths));
}

/// Reads the Linux stack out of the QAIRT zip through [readAt] — in a build,
/// [httpRangeReader] over [qairtZipUrl].
Future<({Map<String, Uint8List> libraries, Map<String, Uint8List> notices})>
fetchQairtFiles(ReadAtAsync readAt) async => qairtFilesFrom(
  await extractZipEntriesAsync(readAt, qairtZipLength, qairtEntryPaths),
);

/// A [ReadAtAsync] over HTTP range requests to [url], for a file of
/// [expectedLength] bytes.
///
/// Every answer must be `206` with a `Content-Range` naming exactly the
/// requested bytes of a file of [expectedLength] — a server that ignores the
/// range would otherwise start sending 3.0 GB, and one serving a different
/// file must not get as far as a checksum. Redirects are followed here rather
/// than by [HttpClient], once, so every later range goes straight to where the
/// file is. Transient failures (network, 429, 5xx) are retried with backoff.
ReadAtAsync httpRangeReader(
  Uri url, {
  required int expectedLength,
  int attempts = 3,
  int maxRedirects = 5,
  Duration connectTimeout = const Duration(seconds: 30),
  Duration idleTimeout = const Duration(seconds: 60),
  Duration backoff = const Duration(seconds: 2),
}) {
  Uri? resolved;

  Future<Uint8List> once(HttpClient client, int offset, int length) async {
    var target = resolved ?? url;
    for (var hop = 0; ; hop++) {
      final request = await client.getUrl(target).timeout(connectTimeout);
      request
        ..followRedirects = false
        ..headers.set(
          HttpHeaders.rangeHeader,
          'bytes=$offset-${offset + length - 1}',
        );
      final response = await request.close().timeout(connectTimeout);
      final status = response.statusCode;
      if (response.isRedirect) {
        await response.drain<void>().catchError((_) {});
        final location = response.headers.value(HttpHeaders.locationHeader);
        if (location == null || hop >= maxRedirects) {
          throw _Fatal(HttpException('HTTP $status without a usable redirect'));
        }
        target = target.resolve(location);
        continue;
      }
      if (status != 206) {
        // Never read the body: a 200 here is the whole archive. The client is
        // closed with force below, which drops the connection.
        final transient = status == 429 || status >= 500;
        final error = HttpException(
          status == 200
              ? 'HTTP 200 for a range request — the server does not serve '
                    'byte ranges'
              : 'HTTP $status',
        );
        if (!transient) throw _Fatal(error);
        throw error;
      }
      final range = response.headers.value(HttpHeaders.contentRangeHeader);
      final want = 'bytes $offset-${offset + length - 1}/$expectedLength';
      if (range != want) {
        await response.drain<void>().catchError((_) {});
        throw _Fatal(
          StateError(
            'Content-Range "$range", expected "$want" — a different file',
          ),
        );
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(
        idleTimeout,
        onTimeout: (sink) => sink.addError(
          TimeoutException('no data for ${idleTimeout.inSeconds}s'),
        ),
      )) {
        builder.add(chunk);
        if (builder.length > length) break;
      }
      if (builder.length != length) {
        throw HttpException('got ${builder.length} of $length bytes');
      }
      resolved = target;
      return builder.takeBytes();
    }
  }

  return (offset, length) async {
    if (offset < 0 || length <= 0 || offset + length > expectedLength) {
      throw RangeError('bytes $offset+$length of $expectedLength');
    }
    Object? lastError;
    for (var attempt = 1; attempt <= attempts; attempt++) {
      final client = HttpClient()..connectionTimeout = connectTimeout;
      try {
        return await once(client, offset, length);
      } on _Fatal catch (f) {
        throw f.error;
      } on Object catch (e) {
        lastError = e;
        if (attempt < attempts) await Future<void>.delayed(backoff * attempt);
      } finally {
        client.close(force: true);
      }
    }
    throw StateError(
      'could not read bytes $offset+$length of ${redactUserInfo(url)} after '
      '$attempts attempts: ${redactUserInfoIn('$lastError', url)}',
    );
  };
}

class _Fatal {
  _Fatal(this.error);
  final Object error;
}
