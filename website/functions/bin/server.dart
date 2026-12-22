import 'package:firebase_functions/firebase_functions.dart';
import 'package:firebase_functions/logger.dart' as logger;
import 'package:google_cloud_firestore/google_cloud_firestore.dart'
    show CollectionReference, DocumentData, FieldValue, WhereFilter;
import 'package:http/http.dart' as http;
import 'package:showcase_functions/src/handler.dart';
import 'package:showcase_functions/src/source_check.dart';
import 'package:showcase_functions/src/stores.dart';
import 'package:showcase_functions/src/submission.dart';

void main(List<String> args) async {
  final client = http.Client();
  final stores = StoreCheck(client);
  final sources = SourceCheck(client);
  await runFunctions((firebase) {
    // Called from flutteredge.ai/showcase/submit only: App Check refuses a
    // request without a token from the site, and the browser refuses every
    // other origin.
    firebase.https.onCall(
      name: 'submitShowcaseApp',
      options: const CallableOptions(
        region: Region(SupportedRegion.usCentral1),
        enforceAppCheck: EnforceAppCheck(true),
        cors: Cors(['https://flutteredge.ai']),
        maxInstances: Instances(2),
      ),
      (request, response) async {
        try {
          final id = await handleSubmission(
            request.data,
            stores: stores,
            sources: sources,
            store: _FirestoreSubmissions(firebase.adminApp.firestore().collection('showcaseSubmissions')),
            createdAt: FieldValue.serverTimestamp,
            log: (message, error, stackTrace) => logger.error(message, {'error': '$error'}, stackTrace),
          );
          return CallableResult({'id': id});
        } on SubmissionException catch (e) {
          throw HttpResponseException.badRequest(message: e.message);
        } on AlreadySubmittedException {
          throw HttpResponseException.conflict(message: 'This app has already been submitted.');
        } on QueueFullException {
          logger.error('The showcase review queue is full', {'maxPending': maxPending, 'maxPendingAll': maxPendingAll});
          throw HttpResponseException.serviceUnavailable(
            message: 'Too many submissions are waiting for review. Try again in a few days.',
          );
        } on StoreUnavailableException catch (e, stackTrace) {
          logger.error('A submission could not be checked', {'error': '$e'}, stackTrace);
          throw HttpResponseException.serviceUnavailable(message: e.service.unavailableMessage);
        } catch (e, stackTrace) {
          logger.error('A submission could not be checked', {'error': '$e'}, stackTrace);
          throw HttpResponseException.serviceUnavailable(
            message: 'The submission could not be checked. Try again later.',
          );
        }
      },
    );
  });
}

/// The submissions in Firestore.
class _FirestoreSubmissions implements SubmissionStore {
  _FirestoreSubmissions(this._collection);

  final CollectionReference<DocumentData> _collection;

  @override
  Future<bool> exists(String id) async => (await _collection.doc(id).get()).exists;

  @override
  Future<int> pendingCount() async =>
      (await _collection.where('status', WhereFilter.equal, 'pending').count().get()).count ?? 0;

  @override
  Future<int> pendingUnverifiedCount() async =>
      (await _collection
              .where('status', WhereFilter.equal, 'pending')
              .where('verified', WhereFilter.equal, false)
              .count()
              .get())
          .count ??
      0;

  @override
  Future<void> create(String id, Map<String, Object?> document) async {
    final reference = _collection.doc(id);
    try {
      await reference.create(document);
    } catch (e, stackTrace) {
      // `create` refuses a document that exists, but the error is not the
      // same on every backend (ALREADY_EXISTS in Firestore, ABORTED in the
      // emulator), so the document itself says whether this was a repeat.
      logger.error('A submission could not be stored', {'id': id, 'error': '$e'}, stackTrace);
      if ((await reference.get()).exists) throw AlreadySubmittedException();
      rethrow;
    }
  }
}
