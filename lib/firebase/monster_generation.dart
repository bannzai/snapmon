import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' show Locale, PlatformDispatcher;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_storage/firebase_storage.dart';

import '../features/capture/monster_generator.dart';
import '../l10n/l10n.dart';
import 'session.dart';

// 生成の呼び出し (functions/src/generation/generate.ts の generate) と、その途中の段階の読み出し。
// 写真の置き場と要求 ID の形は generate.ts の handleGenerateRequest が検査する。

/// callable の待ち時間。生成の Functions のタイムアウト (generate.ts の 300 秒) に、写真の受け渡しと
/// コールドスタートの分を足した。これを過ぎても生成が続いている時は、生成のレコードの終了を待つ。
const Duration _generateCallableTimeout = Duration(seconds: 330);

/// callable が待ち時間を過ぎた後に、生成のレコードの終了を待つ時間。予約の期間 (pipeline.ts の 10 分) を過ぎると
/// 再試行のタスクが引き継ぐため、それまでに終わらなければ失敗として画面に出す。
const Duration _generationRecordWaitTimeout = Duration(minutes: 10);

/// ログイン中のユーザーの uid。ログインしていない時は [StateError] を投げる。
String _signedInUid() {
  final user = FirebaseAuth.instance.currentUser;
  if (user == null) {
    throw StateError('ログインしていないため生成できません');
  }
  return user.uid;
}

DocumentReference<Map<String, dynamic>> _generationDocument({
  required String uid,
  required String requestID,
}) => FirebaseFirestore.instance
    .collection('users')
    .doc(uid)
    .collection('generations')
    .doc(requestID);

/// [photo] (JPEG) を Storage の `users/{uid}/photos/{requestID}` に置く ([MonsterGenerator.uploadPhoto])。
Future<void> uploadGenerationPhotoWithFirebase({
  required String requestID,
  required Uint8List photo,
}) async {
  await FirebaseStorage.instance
      .ref('users/${_signedInUid()}/photos/$requestID')
      .putData(photo, SettableMetadata(contentType: 'image/jpeg'));
}

/// [mask] (PNG) を Storage の `users/{uid}/masks/{requestID}` に置く ([MonsterGenerator.uploadMask])。
Future<void> uploadGenerationMaskWithFirebase({
  required String requestID,
  required Uint8List mask,
}) async {
  await FirebaseStorage.instance
      .ref('users/${_signedInUid()}/masks/$requestID')
      .putData(mask, SettableMetadata(contentType: 'image/png'));
}

/// 端末・ブラウザの優先言語 [preferredLocales] から、画面に使う言語 ([resolveAppLocale]。`lib/app.dart` の
/// MaterialApp と同じ選び方) の言語コードを返す。generate に渡し、サーバーが名前と図鑑の文章の言語を決める
/// (`ja` なら日本語、それ以外は英語。functions/src/generation/generate.ts の `generationLanguageOf`)。
String generationLanguageCode({required List<Locale> preferredLocales}) =>
    resolveAppLocale(
      preferredLocales: preferredLocales,
      supportedLocales: AppLocalizations.supportedLocales,
    ).languageCode;

/// generate に渡す data (形は functions/src/generation/generate.ts の handleGenerateRequest)。
/// `language` は端末・ブラウザの優先言語 [preferredLocales] から [generationLanguageCode] で決める。
Map<String, Object> generateCallableData({
  required String uid,
  required String requestID,
  required GenerationMaskSource maskSource,
  required List<Locale> preferredLocales,
}) => {
  'requestID': requestID,
  'photoPath': 'users/$uid/photos/$requestID',
  if (maskSource != GenerationMaskSource.none)
    'maskPath': 'users/$uid/masks/$requestID',
  'maskSource': maskSource.sourceName,
  'language': generationLanguageCode(preferredLocales: preferredLocales),
};

/// generate を呼んで結果を返す ([MonsterGenerator.requestGeneration])。[maskSource] が [GenerationMaskSource.none] でなければ、
/// [uploadGenerationMaskWithFirebase] で置いたマスクのパスも渡す。呼んでいる間は生成のレコードの段階を
/// [onCompletedStage] に渡す。callable が待ち時間を過ぎたら、生成のレコードが処理中でなくなるのを待って、その結果を返す。
Future<GenerationResult> requestGenerationWithFirebase({
  required String requestID,
  required GenerationMaskSource maskSource,
  required void Function({required GenerationStage completedStage})
  onCompletedStage,
}) async {
  final uid = _signedInUid();
  final generationDocument = _generationDocument(
    uid: uid,
    requestID: requestID,
  );
  final stageSubscription = generationDocument.snapshots().listen((snapshot) {
    final completedStage = snapshot.data()?['completedStage'];
    if (completedStage != null) {
      onCompletedStage(
        completedStage: GenerationStage.values.byName(completedStage as String),
      );
    }
  }, onError: (Object _) {});
  try {
    final result = await FirebaseFunctions.instanceFor(region: functionsRegion)
        .httpsCallable(
          'generate',
          options: HttpsCallableOptions(timeout: _generateCallableTimeout),
        )
        .call<Object?>(
          generateCallableData(
            uid: uid,
            requestID: requestID,
            maskSource: maskSource,
            preferredLocales: PlatformDispatcher.instance.locales,
          ),
        );
    return GenerationResult.fromJson(
      json: Map<String, dynamic>.from(result.data! as Map<Object?, Object?>),
    );
  } on FirebaseFunctionsException catch (error) {
    final details = error.details;
    if (details is Map && details['reason'] == 'photo_not_found') {
      throw GenerationPhotoMissingException(
        message: error.message ?? error.code,
      );
    }
    if (details is Map && details['reason'] == 'daily_limit_per_user') {
      throw GenerationDailyLimitException(message: error.message ?? error.code);
    }
    if (error.code != 'deadline-exceeded') {
      rethrow;
    }
    final finishedSnapshot = await generationDocument
        .snapshots()
        .firstWhere(
          (snapshot) =>
              snapshot.exists &&
              snapshot.data()!['status'] !=
                  GenerationStatus.processing.statusName,
        )
        .timeout(_generationRecordWaitTimeout);
    return GenerationResult.fromJson(
      json: {...finishedSnapshot.data()!, 'requestID': requestID},
    );
  } finally {
    await stageSubscription.cancel();
  }
}

/// [requestID] の生成のレコードを読み直して結果を返す ([MonsterGenerator.fetchGeneration])。
/// レコードが無い時は [StateError] を投げる。
Future<GenerationResult> fetchGenerationWithFirebase({
  required String requestID,
}) async {
  final snapshot = await _generationDocument(
    uid: _signedInUid(),
    requestID: requestID,
  ).get();
  if (!snapshot.exists) {
    throw StateError('生成の記録 $requestID がありません');
  }
  return GenerationResult.fromJson(
    json: {...snapshot.data()!, 'requestID': requestID},
  );
}
