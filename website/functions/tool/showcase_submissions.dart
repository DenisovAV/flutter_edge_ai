/// Reads and reviews the showcase submissions in Firestore.
///
/// Runs on the owner's machine with gcloud's Application Default
/// Credentials (`gcloud auth application-default login`):
///
/// ```sh
/// dart run tool/showcase_submissions.dart              # pending ones
/// dart run tool/showcase_submissions.dart --all        # every status
/// dart run tool/showcase_submissions.dart approve play:rw.flipper
/// dart run tool/showcase_submissions.dart reject play:rw.flipper
/// ```
///
/// Approving only records the decision: the app goes on the page as a
/// `ShowcaseApp` in `website/lib/showcase/showcase_apps.dart`, through a PR.
library;

import 'dart:io';

import 'package:firebase_admin_sdk/firebase_admin_sdk.dart';
import 'package:google_cloud_firestore/google_cloud_firestore.dart' hide Credential;
import 'package:showcase_functions/src/review.dart';

/// The site's project; `GOOGLE_CLOUD_PROJECT` overrides it, e.g. for the
/// emulator together with `FIRESTORE_EMULATOR_HOST`.
final _projectId = Platform.environment['GOOGLE_CLOUD_PROJECT'] ?? 'aichat-c0c27';
const _collection = 'showcaseSubmissions';

Future<void> main(List<String> args) async {
  final app = FirebaseApp.initializeApp(
    options: AppOptions(credential: Credential.fromApplicationDefaultCredentials(), projectId: _projectId),
  );
  final submissions = app.firestore().collection(_collection);
  switch (args) {
    case [] || ['--all']:
      final snapshot = await submissions.get();
      final docs = [
        for (final doc in snapshot.docs)
          if (args.isNotEmpty || doc.data()['status'] == 'pending') doc,
      ]..sort((a, b) => _createdAt(a).compareTo(_createdAt(b)));
      if (docs.isEmpty) stdout.writeln('No ${args.isEmpty ? 'pending ' : ''}submissions.');
      for (final doc in docs) {
        stdout.writeln(describeSubmission(doc.id, doc.data(), _createdAt(doc)));
      }
    case [final verb && ('approve' || 'reject'), final id]:
      final status = verb == 'approve' ? 'approved' : 'rejected';
      await submissions.doc(id).update({'status': status, 'reviewedAt': FieldValue.serverTimestamp});
      stdout.writeln('${clean(id)}: $status');
    default:
      stderr.writeln('Usage: showcase_submissions.dart [--all] | approve <id> | reject <id>');
      exitCode = 64;
  }
  await app.close();
}

DateTime _createdAt(QueryDocumentSnapshot<DocumentData> doc) =>
    (doc.data()['createdAt'] as Timestamp?)?.toDate() ?? DateTime.fromMillisecondsSinceEpoch(0);
