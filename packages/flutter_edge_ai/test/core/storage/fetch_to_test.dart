// Install storage v2, C3: a file's bytes into its deterministic part
// (`installs/<hex>/<file>.part`), through the handlers' fetchTo. A completion
// held for the part's path (#873) is used instead of a download.
//
// Run: flutter test test/core/storage/fetch_to_test.dart

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/handlers/network_source_handler.dart';
import 'package:flutter_edge_ai/src/infrastructure/platform_file_system_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/services/asset_loader.dart';
import 'package:flutter_edge_ai/src/services/completed_downloads.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_edge_ai/src/model_management/v2/asset_fetch.dart';

import '../../support/temp_path_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late String part;
  late _Downloads downloads;
  late _Completed completed;
  late NetworkSourceHandler network;

  setUp(() async {
    await useTempPathProvider();
    temp = await Directory.systemTemp.createTemp('fea_v2_fetch_');
    part = p.join(temp.path, 'installs', '0123456789abcdef', 'model.task.part');
    await Directory(p.dirname(part)).create(recursive: true);
    downloads = _Downloads(Uint8List(1500));
    completed = _Completed();
    network = NetworkSourceHandler(
      downloadService: downloads,
      fileSystem: PlatformFileSystemService(),
      repository: InMemoryModelRepository(),
      completedDownloads: completed,
    );
  });

  tearDown(() => temp.delete(recursive: true));

  const url = 'https://example.com/m/model.task';

  test('a network file downloads into the part, with progress, and writes no '
      'record', () async {
    final progress = <int>[];
    final fetched = await network.fetchTo(
      NetworkSource(url),
      part,
      onProgress: progress.add,
    );

    expect(downloads.targets, [part]);
    expect(File(part).lengthSync(), 1500);
    expect(fetched.sizeBytes, 1500);
    expect(progress.last, 100);
    expect(await network.repository.listInstalled(), isEmpty);
  });

  test('a completion held for the part is used instead of a download, and '
      'used up only when the install says so', () async {
    File(part).writeAsBytesSync(Uint8List(1500));
    completed.completion = _Completion(1500);

    final fetched = await network.fetchTo(NetworkSource(url), part);

    expect(downloads.targets, isEmpty, reason: 'nothing downloaded again');
    expect(completed.asked, [(url, part)]);
    expect(fetched.sizeBytes, 1500);
    expect(completed.consumed, isEmpty);

    await fetched.recorded();
    expect(completed.consumed.single.$1, part);
  });

  test('a held completion of another size is dropped and the file '
      'downloaded', () async {
    File(part).writeAsBytesSync(Uint8List(10));
    completed.completion = _Completion(1500);

    await network.fetchTo(NetworkSource(url), part);

    expect(downloads.targets, [part]);
    expect(completed.consumed, hasLength(1));
  });

  test('a download that reports success but leaves no file fails the '
      'fetch', () async {
    downloads.writesNothing = true;
    await expectLater(
      network.fetchTo(NetworkSource(url), part),
      throwsA(anything),
    );
  });

  test('a cancelled download ends the fetch with its error', () async {
    final token = CancelToken()..cancel();
    await expectLater(
      network.fetchTo(NetworkSource(url), part, cancelToken: token),
      throwsA(isA<DownloadCancelledException>()),
    );
  });

  test('the 2.8 install still records the file it fetched', () async {
    final target = await network.fileSystem.getWriteTargetPath('model.task');
    await Directory(p.dirname(target)).create(recursive: true);
    await network.install(NetworkSource(url));
    expect(downloads.targets, [target]);
    expect(await network.repository.isInstalled('model.task'), isTrue);
  });

  test('an asset is written into the part', () async {
    final assetPart = p.join(p.dirname(part), 'gemma.task.part');
    final progress = <int>[];

    final fetched = await fetchAssetTo(
      AssetSource('assets/models/gemma.task'),
      assetPart,
      assetLoader: _Assets(Uint8List(2048)),
      fileSystem: PlatformFileSystemService(),
      onProgress: progress.add,
    );

    expect(File(assetPart).lengthSync(), 2048);
    expect(fetched.sizeBytes, 2048);
    expect(progress, [100]);
  });
}

final class _Downloads implements DownloadService {
  _Downloads(this.bytes);

  final Uint8List bytes;
  final targets = <String>[];

  /// Reports success without writing a file.
  bool writesNothing = false;

  @override
  Future<void> download(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) async {
    await downloadWithProgress(
      url,
      targetPath,
      token: token,
      cancelToken: cancelToken,
    ).drain<void>();
  }

  @override
  Stream<int> downloadWithProgress(
    String url,
    String targetPath, {
    String? token,
    int maxRetries = 10,
    CancelToken? cancelToken,
    bool? foreground,
  }) async* {
    cancelToken?.throwIfCancelled();
    targets.add(targetPath);
    if (!writesNothing) await File(targetPath).writeAsBytes(bytes);
    yield 50;
    yield 100;
  }
}

final class _Completion implements CompletedDownload {
  _Completion(this.totalBytes);

  @override
  final int totalBytes;
  @override
  String get statedBy => 'Content-Length';
}

final class _Completed implements CompletedDownloads {
  _Completion? completion;
  final asked = <(String, String)>[];
  final consumed = <(String, CompletedDownload)>[];

  @override
  Future<CompletedDownload?> completedWhileAway(
    String url,
    String targetPath, {
    CancelToken? cancelToken,
  }) async {
    asked.add((url, targetPath));
    return completion;
  }

  @override
  Future<void> consume(String targetPath, CompletedDownload completion) async {
    consumed.add((targetPath, completion));
  }
}

final class _Assets implements AssetLoader {
  _Assets(this.bytes);

  final Uint8List bytes;

  @override
  Future<Uint8List> loadAsset(String path) async => bytes;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
