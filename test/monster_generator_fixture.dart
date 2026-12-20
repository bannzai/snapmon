import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:purchases_flutter/purchases_flutter.dart';
import 'package:snapmon/analytics/analytics_events.dart';
import 'package:snapmon/domain/master/master_data.dart';
import 'package:snapmon/domain/monster/monster_definition.dart';
import 'package:snapmon/domain/monster/monster_stats.dart';
import 'package:snapmon/features/capture/monster_generator.dart';
import 'package:snapmon/features/dex/owned_monster.dart';

/// テスト用の [MonsterGenerator] が受け取った呼び出し。
class RecordedGenerationCalls {
  /// uploadPhoto に渡された要求 ID (呼ばれた順)。
  final List<String> uploadedRequestIDs = [];

  /// uploadMask に渡された要求 ID とマスク (呼ばれた順)。
  final List<({String requestID, Uint8List mask})> uploadedMasks = [];

  /// requestGeneration に渡された要求 ID (呼ばれた順)。
  final List<String> requestedRequestIDs = [];

  /// requestGeneration に渡されたマスクの出どころ (呼ばれた順)。
  final List<GenerationMaskSource> requestedMaskSources = [];

  /// createSquareMask に渡された枠 (呼ばれた順)。
  final List<SquareCrop> squareMaskCrops = [];

  /// fetchGeneration に渡された要求 ID (呼ばれた順)。
  final List<String> fetchedRequestIDs = [];

  /// openAppSettings が呼ばれた回数。
  int openAppSettingsCallCount = 0;

  /// syncTicketPurchases が呼ばれた回数。
  int syncTicketPurchasesCallCount = 0;

  /// logEvent に渡されたイベントとパラメータ (呼ばれた順)。
  final List<({AnalyticsEvent event, Map<String, Object>? parameters})>
  loggedEvents = [];
}

/// テストの package。価格はストアから来る値の見本で、画面がこの値をそのまま出すかを確かめる。
const Package testTicketPackage = Package(
  'ticket10',
  PackageType.custom,
  StoreProduct(
    'snapmon_generationticket10_200yen',
    '',
    '生成チケット 10 回',
    200,
    '¥200',
    'JPY',
  ),
  PresentedOfferingContext('generation_tickets', null, null),
);

/// テストの写真の中身。幅 40・高さ 30 の画像として読める PNG (アルバムから選んだ写真は範囲を決める画面が大きさを読むため。#345)。
final Uint8List testPhotoBytes = Uint8List.fromList(
  img.encodePng(img.Image(width: 40, height: 30)),
);

/// テストの OS の切り出しのマスクの中身 (createCutoutPreview は写真をそのまま返すため、画像として読める必要はない)。
final Uint8List testSubjectMaskBytes = Uint8List.fromList([4, 5, 6]);

/// テストの crop のマスクの中身。
final Uint8List testSquareMaskBytes = Uint8List.fromList([7, 8, 9]);

/// Firebase と端末の機能を呼ばずに [calls] へ呼び出しを残す [MonsterGenerator] を返す。
/// アルバムは [albumPhotoError] があればそれを投げ、無ければ [albumPhoto] を返す。logEvent は [calls] に残した後、[logEventError] があればそれを投げる。
/// 要求 ID は `request-1`・`request-2`… の順に作る。
/// OS の切り出しは [createSubjectMask] の結果を返す (省くと、被写体を見つけて [testSubjectMaskBytes] を返す)。
/// crop のマスクは [createSquareMask] の結果 (省くと [testSquareMaskBytes])、プレビューは写真をそのまま返す。
/// 写真を整えるのは [preparePhoto] の結果を返す (省くと、受け取った写真をそのまま返す)。
/// uploadPhoto は [uploadError] があればそれを投げる (ログインしていない時の lib/firebase/monster_generation.dart と同じ)。
/// 投げない時は、[photoUpload] が完了してから送り終える (省くとすぐに送り終える)。
/// requestGeneration・fetchGeneration は [requestGeneration]・[fetchGeneration] の結果を返す。
MonsterGenerator fakeMonsterGenerator({
  required RecordedGenerationCalls calls,
  required Uint8List? albumPhoto,
  required Object? uploadError,
  required Future<GenerationResult> Function({required String requestID})
  requestGeneration,
  required Future<GenerationResult> Function({required String requestID})
  fetchGeneration,
  Future<void>? photoUpload,
  Future<Uint8List> Function({required Uint8List sourceBytes})? preparePhoto,
  Future<Uint8List?> Function({required Uint8List photo})? createSubjectMask,
  Future<Uint8List> Function({
    required Uint8List photo,
    required SquareCrop crop,
  })?
  createSquareMask,
  List<Package> ticketPackages = const [],
  Future<List<Package>> Function()? fetchTicketPackages,
  Future<TicketPurchaseResult> Function({required Package package})?
  purchaseTicketPackage,
  Stream<int>? generationTickets,
  Object? albumPhotoError,
  Object? logEventError,
}) {
  var requestIDCount = 0;
  return MonsterGenerator(
    // テストの環境にはカメラが無い (Simulator と同じ)
    listCameras: () async => const [],
    openAppSettings: () async {
      calls.openAppSettingsCallCount++;
      return true;
    },
    pickAlbumPhoto: () async {
      if (albumPhotoError != null) {
        throw albumPhotoError;
      }
      return albumPhoto;
    },
    preparePhoto: preparePhoto ?? ({required sourceBytes}) async => sourceBytes,
    createSubjectMask:
        createSubjectMask ?? ({required photo}) async => testSubjectMaskBytes,
    createSquareMask: ({required photo, required crop}) async {
      calls.squareMaskCrops.add(crop);
      return createSquareMask == null
          ? testSquareMaskBytes
          : createSquareMask(photo: photo, crop: crop);
    },
    createCutoutPreview: ({required photo, required mask}) async => photo,
    createRequestID: () => 'request-${++requestIDCount}',
    uploadPhoto: ({required requestID, required photo}) async {
      if (uploadError != null) {
        throw uploadError;
      }
      await photoUpload;
      calls.uploadedRequestIDs.add(requestID);
    },
    uploadMask: ({required requestID, required mask}) async =>
        calls.uploadedMasks.add((requestID: requestID, mask: mask)),
    requestGeneration:
        ({required requestID, required maskSource, required onCompletedStage}) {
          calls.requestedRequestIDs.add(requestID);
          calls.requestedMaskSources.add(maskSource);
          onCompletedStage(completedStage: GenerationStage.cutout);
          return requestGeneration(requestID: requestID);
        },
    fetchGeneration: ({required requestID}) {
      calls.fetchedRequestIDs.add(requestID);
      return fetchGeneration(requestID: requestID);
    },
    fetchTicketPackages: fetchTicketPackages ?? () async => ticketPackages,
    purchaseTicketPackage:
        purchaseTicketPackage ??
        ({required package}) async => TicketPurchaseResult.cancelled,
    syncTicketPurchases: () async => calls.syncTicketPurchasesCallCount++,
    watchGenerationTickets: () => generationTickets ?? const Stream.empty(),
    logEvent: ({required event, required parameters}) async {
      calls.loggedEvents.add((event: event, parameters: parameters));
      if (logEventError != null) {
        throw logEventError;
      }
    },
  );
}

/// 生成時にその場で作った定義 (`definitions/{definitionID}`) の見本。見本の定義に無い属性と技を 1 つずつ持つ。
const Map<String, dynamic> waxDefinitionJson = {
  'version': 1,
  'elementTypes': [
    {'id': 'dynamic-wax', 'displayName': 'ろう', 'description': 'ろうでできた物'},
  ],
  'moves': [
    {
      'id': 'dynamic-wax-1',
      'displayName': 'ろうアタック',
      'elementTypeID': 'dynamic-wax',
      'power': 40,
      'powerPoints': 30,
      'category': 'attack',
      'effectID': 'steel_particle',
      'learnableLevelMinimum': 1,
      'learnableLevelMaximum': 30,
    },
  ],
};

/// [waxDefinitionJson] の定義の ID。
const String waxDefinitionID = 'definition-wax';

/// [base] (見本の定義) に [waxDefinitionJson] を足した定義。
MasterData definitionsWithWax({required MasterData base}) => mergeMasterData(
  base: base,
  additional: MasterData.fromJson(json: waxDefinitionJson),
);

/// サーバーで生まれたモンスターの見本。属性と最初の技は [waxDefinitionJson] にだけある。
/// 切り出した画像は持たない (widget test で Storage を読ませないため)。
OwnedMonster generatedWaxMonster({required String monsterID}) => OwnedMonster(
  definition: MonsterDefinition(
    id: monsterID,
    sourcePhotoReference: 'users/uid-1/photos/request-1',
    name: 'ロウソクン',
    encyclopediaText: 'あかりをともすと元気になる',
    elementTypeIDs: const ['dynamic-wax'],
    learnset: const [
      LearnsetEntry(moveID: 'dynamic-wax-1', unlockLevel: 1),
      LearnsetEntry(moveID: 'steel_1', unlockLevel: 1),
    ],
    baseStats: const MonsterStats(
      hitPoints: 80,
      attack: 80,
      defense: 80,
      speed: 80,
      accuracy: 80,
    ),
    individualValues: const MonsterStats(
      hitPoints: 10,
      attack: 10,
      defense: 10,
      speed: 10,
      accuracy: 10,
    ),
    statCalculationVersion: 1,
    masterVersion: 1,
  ),
  level: 1,
  actionCardMoveIDs: const [],
  selectedMoveIDs: null,
  artPath: null,
  definitionIDs: const [waxDefinitionID],
  decoration: null,
  decorationVersion: null,
);
