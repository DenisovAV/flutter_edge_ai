/// What the callable does with a submission, apart from Firestore and HTTP,
/// so it runs in tests against fakes.
library;

import 'dart:async';

import 'source_check.dart';
import 'stores.dart';
import 'submission.dart';

/// Where submissions are kept: Firestore's `showcaseSubmissions` in the
/// function.
abstract interface class SubmissionStore {
  Future<bool> exists(String id);

  /// Submissions still waiting for the review, of any kind.
  Future<int> pendingCount();

  /// Submissions still waiting for the review whose app no store or GitHub
  /// Releases confirmed (`verified` false).
  Future<int> pendingUnverifiedCount();

  /// Stores [document] as [id], or throws [AlreadySubmittedException] when
  /// that id exists already.
  Future<void> create(String id, Map<String, Object?> document);
}

/// The app has been submitted before (its [SubmissionStore] id exists).
class AlreadySubmittedException implements Exception {
  @override
  String toString() => 'AlreadySubmittedException';
}

/// [maxPending] unverified submissions wait for the review already, so a
/// new unverified one is turned away until some are reviewed: the links of a
/// web app or a site are not checked, and nothing else bounds what one
/// person can store. An app a store or GitHub Releases confirmed is still
/// taken, so such links cannot crowd it out.
class QueueFullException implements Exception {
  @override
  String toString() => 'QueueFullException';
}

/// Submissions of any kind that may wait for the review at once: past it
/// every submission is turned away, so many confirmed apps (a GitHub
/// repository with a release is cheap to make) are bounded too.
/// Approximate, as [maxPending] is.
const maxPendingAll = 500;

/// Unverified submissions that may wait for the review at once.
///
/// Approximate: the count is read before the document is created, outside a
/// transaction, so requests handled at the same time (the function runs up
/// to two instances) can each find room and overshoot it by one or two.
const maxPending = 100;

/// How long the checks of one submission may take together: Firebase
/// Hosting gives the function 60 s.
const checkDeadline = Duration(seconds: 45);

/// Writes what went wrong to the function's log.
typedef ErrorLog = void Function(String message, Object error, StackTrace stackTrace);

/// Checks [data] and stores it, returning the submission's id. Throws
/// [SubmissionException] (the person's mistake), [AlreadySubmittedException],
/// [QueueFullException] or [StoreUnavailableException].
///
/// The id is looked up before any store or GitHub is asked, so a repeat
/// costs no request; `create` stays the guard against two at once.
Future<String> handleSubmission(
  Object? data, {
  required StoreCheck stores,
  required SourceCheck sources,
  required SubmissionStore store,
  required Object createdAt,
  required ErrorLog log,
  Duration deadline = checkDeadline,
}) async {
  final submission = Submission.parse(data);
  final id = submission.documentId;
  if (await store.exists(id)) throw AlreadySubmittedException();
  if (await store.pendingCount() >= maxPendingAll) throw QueueFullException();
  Future<void> checkRoom() async {
    if (await store.pendingUnverifiedCount() >= maxPending) throw QueueFullException();
  }

  // Only a store or GitHub Releases can confirm the app; without one of
  // their links the room is checked before any request.
  final verifiable =
      submission.googlePlayId != null ||
      submission.appStoreId != null ||
      submission.microsoftStoreId != null ||
      submission.download is GitHubReleases;
  if (!verifiable) await checkRoom();

  final pending = <Service>{};
  Future<T> check<T>(Service service, Future<T> Function() run) async {
    pending.add(service);
    try {
      return await run();
    } on SubmissionException {
      rethrow;
    } on StoreUnavailableException {
      rethrow;
    } on TimeoutException catch (e) {
      throw StoreUnavailableException(service, 'no answer in time: $e');
    } catch (e, stackTrace) {
      // A store that answers in a shape it never had (a number for a name)
      // is the store being unavailable, not a crash of the function.
      log('The ${service.name} check failed', e, stackTrace);
      throw StoreUnavailableException(service, '$e');
    } finally {
      pending.remove(service);
    }
  }

  Future<T?> maybe<T>(Service service, Future<T> Function()? run) =>
      run == null ? Future.value(null) : check(service, run);

  final play = maybe(Service.googlePlay, switch (submission.googlePlayId) {
    final id? => () => stores.googlePlay(id),
    null => null,
  });
  final appStore = maybe(Service.appStore, switch (submission.appStoreId) {
    final id? => () => stores.appStore(id, country: submission.appStoreCountry),
    null => null,
  });
  final microsoft = maybe(Service.microsoftStore, switch (submission.microsoftStoreId) {
    final id? => () => stores.microsoftStore(id),
    null => null,
  });
  final releases = maybe(Service.gitHubReleases, switch (submission.download) {
    GitHubReleases(:final owner, :final repo) => () => stores.gitHubReleases(owner, repo),
    _ => null,
  });
  final source = maybe(Service.gitHubSource, switch (submission.source) {
    final repository? => () => sources.find(repository),
    null => null,
  });
  // The first failure answers the person at once; the other checks are left
  // to finish on their own, bounded by their per-request timeouts (10 s) and
  // the release pages (10), and their results are dropped.
  await Future.wait([play, appStore, microsoft, releases, source], eagerError: true).timeout(
    deadline,
    onTimeout: () => throw StoreUnavailableException(
      pending.isEmpty ? Service.googlePlay : pending.first,
      'the checks took longer than ${deadline.inSeconds} s',
    ),
  );

  final gitHubDownloads = await releases;
  // GitHub's spent rate limit leaves a releases page unconfirmed.
  if (verifiable && !isVerified(submission, gitHubDownloads: gitHubDownloads)) await checkRoom();

  await store.create(
    id,
    submissionDocument(
      submission,
      appStore: await appStore,
      gitHubDownloads: gitHubDownloads,
      source: await source,
      createdAt: createdAt,
    ),
  );
  return id;
}

/// Whether a store or GitHub Releases confirmed [submission]'s app: the
/// stores' checks refuse an app they do not list, and [gitHubDownloads] is
/// null on a releases page GitHub's rate limit kept from being checked.
bool isVerified(Submission submission, {required int? gitHubDownloads}) =>
    submission.googlePlayId != null ||
    submission.appStoreId != null ||
    submission.microsoftStoreId != null ||
    gitHubDownloads != null;

/// The document stored for [submission], as the review script reads it.
/// [gitHubDownloads] null on a GitHub Releases page means GitHub's rate
/// limit kept it from being checked.
Map<String, Object?> submissionDocument(
  Submission submission, {
  AppStoreApp? appStore,
  int? gitHubDownloads,
  SourceFinding? source,
  required Object createdAt,
}) => {
  'status': 'pending',
  // A store or GitHub Releases confirmed the app; [maxPending] counts the
  // others.
  'verified': isVerified(submission, gitHubDownloads: gitHubDownloads),
  'createdAt': createdAt,
  'email': submission.email,
  'appName': submission.appName,
  'packages': submission.packages.toList()..sort(),
  'onDevice': submission.onDevice,
  'googlePlay': switch (submission.googlePlayId) {
    final id? => {'applicationId': id},
    null => null,
  },
  'appStore': switch ((submission.appStoreId, appStore)) {
    (final id?, final app?) => {
      'id': id,
      'country': submission.appStoreCountry,
      'name': app.name,
      'ratings': app.ratings,
      'artworkUrl': app.artworkUrl,
    },
    _ => null,
  },
  'microsoftStore': switch (submission.microsoftStoreId) {
    final id? => {'productId': id},
    null => null,
  },
  // A web app and a download page on the author's own site are not checked
  // here; the review opens them by hand.
  'webApp': switch (submission.webAppUrl) {
    final url? => {'url': '$url'},
    null => null,
  },
  'download': switch (submission.download) {
    GitHubReleases(:final url, :final owner, :final repo) => {
      'url': '$url',
      'gitHub': {'repository': '$owner/$repo', 'downloads': gitHubDownloads},
    },
    DownloadSite(:final url) => {'url': '$url', 'gitHub': null},
    null => null,
  },
  // Set only when the app's own pubspec was found to depend on a showcase
  // package; a closed-source app is checked by hand.
  'source': switch ((submission.source, source)) {
    (final repository?, final found?) => {
      'repository': 'https://github.com/${repository.owner}/${repository.repo}',
      'pubspecPath': found.pubspecPath,
      'packages': found.packages,
    },
    _ => null,
  },
};
