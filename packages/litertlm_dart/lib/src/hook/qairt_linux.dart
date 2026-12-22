// Opt-in Qualcomm NPU stack for Linux arm64, for hook/build.dart.
//
// Same licence as on Android (Qualcomm's AI Stack License: redistribution only
// inside an application), so the same rule: this package never ships the QNN
// runtime; an app that sets `qualcomm_npu: true` gets it at build time. Linux
// has no Maven artifact, so the source is Qualcomm's public QAIRT SDK zip —
// 3.1 GB (2.53.0.261127). The zip is read with HTTP range requests (its
// central directory, then the entries of the fourteen libraries a Linux app
// needs and two notices: 34.1 MB, measured on 2.53.0 2026-12-15), never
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
/// at `5d111371`, the LiteRT-LM 0.21 pin d5077e4e: 2.53.0.261127;
/// 2.52.1.261105 at `a5d835ce`, 2.52.0.261104 at `28e1e805`); Android takes
/// the Maven runtime of the same release where Maven carries it (2.53.0).
/// The Linux dispatch is built against the header slice
/// `fetch_qairt_sdk_slim.py` reads from this same zip, and
/// `build_qualcomm_dispatch.sh TARGET=linux_arm64` refuses an SDK of any other
/// release.
const qairtBuild = '2.53.0.261127';

/// Qualcomm's public download of [qairtBuild] (no login). Redirects once to
/// an API gateway that serves byte ranges.
final qairtZipUrl = Uri.parse(
  'https://softwarecenter.qualcomm.com/api/download/software/sdks/'
  'Qualcomm_AI_Runtime_Community/All/$qairtBuild/v$qairtBuild.zip',
);

/// Size of `v2.53.0.261127.zip` (read from a range response, 2026-12-15). A
/// range response for any other total is a different file, and is refused.
const qairtZipLength = 3122799471;

/// SHA-256 of each library as it sits in the zip, measured from the zip by
/// range reads on 2026-12-15: the exact QAIRT LiteRT 5d111371 pins. Not run
/// on a Qualcomm Linux board (QCS8275) yet.
const qairtLinuxSha256 = {
  'libQnnHtp.so':
      'ce31b854df0fdbb5686c9b955aa71e09ae84adb00c0646007d398b435336d9c7',
  'libQnnSystem.so':
      '90c36f10cb3d19c8eb061182b781923e5ec05f0aa95b0972b82e3622c8a91bbf',
  'libQnnHtpV68Stub.so':
      'b1e206c8358fd19bac857cdf7ff84ae2770fa53508e17b698f909d5d40eab385',
  'libQnnHtpV68Skel.so':
      'c0075758d01c282563ae623fec49b8c5f66e9a0ca8929dd5046b0100f1fc1327',
  'libQnnHtpV69Stub.so':
      '64240d517174cfc58c398664935ef097a52232b4c523d79e750a51cc860e17c3',
  'libQnnHtpV69Skel.so':
      '1d0a706eca4eabca9f440d645a793985640ca3155831bed674ccbeb67d86fffb',
  'libQnnHtpV73Stub.so':
      '17884ac9daea4b3319e9e03caf8182715e787fb66b12f049a5889f93a0d1d958',
  'libQnnHtpV73Skel.so':
      'a8f9c7c51721ab9f1479f99108c33e3fd04ffd09a3e3ad5c8fea665ff19bd7cc',
  'libQnnHtpV75Stub.so':
      '65c5c08d0a3a72483da0eb4e56c6989a79e9a4435cc8cf86a16c63925bbca720',
  'libQnnHtpV75Skel.so':
      '47deb869217c150111714dfeebbf79f85972deed3296d523872ba1e35d93997d',
  'libQnnHtpV79Stub.so':
      '97d9939791ee7af451b447cae4a52d542e48b1127521a5946ebb876d773e0586',
  'libQnnHtpV79Skel.so':
      'e53eea7bf1febc87036b6214087ee228a6cca07306574c975b52598d2d7cae94',
  'libQnnHtpV81Stub.so':
      '2f937e3d6f4d63bf50868be24598ce62e311c4063df6bf345abb48180d75fcad',
  'libQnnHtpV81Skel.so':
      'e59942709781ccd0eab53bd0541b8b9319b005c3a59a9620cea873f88c5b955f',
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
