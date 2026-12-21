import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:share_plus/share_plus.dart';

import 'package:snapmon/analytics/analytics_events.dart';
import 'package:snapmon/audio/game_audio.dart';
import 'package:snapmon/domain/master/master_data.dart';
import 'package:snapmon/features/battle/battle_screen.dart';
import 'package:snapmon/features/capture/generation_screen.dart';
import 'package:snapmon/features/capture/monster_generator.dart';
import 'package:snapmon/features/dex/dex_store.dart';
import 'package:snapmon/features/opponent/pvp_client.dart';
import 'package:snapmon/features/result/result_screen.dart';
import 'package:snapmon/l10n/l10n.dart';
import 'package:snapmon/theme/snapmon_theme.dart';

import '../../battle_recorder_fixture.dart';
import '../../card_sharer_fixture.dart';
import '../../game_audio_fixture.dart';
import '../../monster_generator_fixture.dart';
import '../../pvp_battle_fixture.dart';
import '../../pvp_client_fixture.dart';
import '../../sample_data_fixture.dart';

void main() {
  final sampleData = loadSampleDataFixture();
  late DexStore dexStore;
  late RecordedGenerationCalls calls;
  late RecordedBattleCalls battleCalls;

  /// [generator] の生成の画面を、閉じた時の [ResultScreenAction] を [closedActions] に残す画面から開く。
  /// [startsFirstBattle] が true なら初回の導線 (生まれたらそのまま戦う) にする。初回の導線は相手を探す表示が止まらないため、
  /// 開いた後は pumpAndSettle ではなく時間を指定して進める。[sourcePhoto]・[photoSource]・[letsUserChooseSubjectRange] は
  /// 生成の画面にそのまま渡す (範囲を決める画面を確かめるテストだけが、画像として読める写真を渡す)。
  /// [letsUserChooseSubjectRange] の既定は false (範囲を決める操作を挟まずに生成まで通す)。範囲を決める画面は「被写体の範囲」の
  /// テストが true を渡して確かめる。
  /// [pvpClient] が null ならログインが無い時の [PvpClient] を渡す (プロフィールを確かめるテストだけが渡す)。
  /// [settlesAfterOpening] が false なら、開いた直後で止める (人が写っている注意のダイアログや、途中の状態の結果を取り直している間の
  /// 表示を確かめるテストが渡す。裏の生成中の表示が動き続けて settle しない・settle を待つと取り直しの 40 秒が過ぎるため)。
  Future<List<ResultScreenAction?>> pumpGenerationScreen({
    required WidgetTester tester,
    required MonsterGenerator generator,
    required bool startsFirstBattle,
    bool settlesAfterOpening = true,
    PvpClient? pvpClient,
    Uint8List? sourcePhoto,
    GenerationPhotoSource photoSource = GenerationPhotoSource.album,
    bool letsUserChooseSubjectRange = false,
  }) async {
    tester.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final closedActions = <ResultScreenAction?>[];
    await tester.pumpWidget(
      GameAudioScope(
        gameAudio: fakeGameAudio(
          calls: RecordedAudioCalls(),
          isBackgroundMusicEnabled: true,
          isSoundEffectsEnabled: true,
          waitsForUserInteractionBeforeBackgroundMusic: false,
        ),
        child: MaterialApp(
          theme: snapmonThemeData(),
          locale: const Locale('ja'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () async => closedActions.add(
                    await Navigator.of(context).push(
                      MaterialPageRoute<ResultScreenAction>(
                        builder: (context) => GenerationScreen(
                          sourcePhoto: sourcePhoto ?? testPhotoBytes,
                          photoSource: photoSource,
                          letsUserChooseSubjectRange:
                              letsUserChooseSubjectRange,
                          monsterGenerator: generator,
                          dexStore: dexStore,
                          cardSharer: fakeCardSharer(
                            calls: RecordedShareCalls(),
                            artImage: null,
                            shareResultStatus: ShareResultStatus.success,
                          ),
                          startsFirstBattle: startsFirstBattle,
                          sampleData: sampleData,
                          pvpClient:
                              pvpClient ??
                              signedOutPvpClient(calls: RecordedPvpCalls()),
                          battleRecorder: fakeBattleRecorder(
                            calls: battleCalls,
                            startBattleRecord: () async => null,
                            recordedLevels: const {},
                          ),
                        ),
                      ),
                    ),
                  ),
                  child: const Text('開く'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('開く'));
    if (startsFirstBattle || !settlesAfterOpening) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    } else {
      await tester.pumpAndSettle();
    }
    return closedActions;
  }

  /// 計測の `first_experience` の `step` (送った順)。
  List<Object?> firstExperienceSteps() => [
    for (final logged in [...calls.loggedEvents, ...battleCalls.loggedEvents])
      if (logged.event == AnalyticsEvent.firstExperience)
        logged.parameters?['step'],
  ];

  /// サーバーが [monsterID] のモンスターを保存して図鑑に届けた後に、[result] を返す生成。
  Future<GenerationResult> Function({required String requestID})
  savedGeneration({
    required String monsterID,
    required GenerationStatus status,
    required String? resultRequestID,
  }) => ({required requestID}) async {
    dexStore.applyServerSnapshot(
      monsters: [generatedWaxMonster(monsterID: monsterID)],
      partyMonsterIDs: null,
      definitions: definitionsWithWax(base: sampleData.definitions),
    );
    return GenerationResult(
      requestID: resultRequestID ?? requestID,
      status: status,
      monsterID: monsterID,
      rejectionReason: null,
      personDetected: false,
    );
  };

  Future<GenerationResult> unexpectedFetch({required String requestID}) =>
      throw StateError('fetchGeneration は呼ばない');

  /// サーバーが判定を待っている (途中の状態の) 生成。
  Future<GenerationResult> pendingGeneration({
    required String requestID,
  }) async => GenerationResult(
    requestID: requestID,
    status: GenerationStatus.pendingJudge,
    monsterID: null,
    rejectionReason: null,
    personDetected: false,
  );

  /// サーバーが段階をやり直している (途中の状態の) 生成。
  Future<GenerationResult> processingGeneration({
    required String requestID,
  }) async => GenerationResult(
    requestID: requestID,
    status: GenerationStatus.processing,
    monsterID: null,
    rejectionReason: null,
    personDetected: false,
  );

  /// 呼ばれるたびに [fetches] を順に呼び、使い切った後は最後のものを呼び続ける読み直し。
  Future<GenerationResult> Function({required String requestID})
  fetchesInOrder({
    required List<
      Future<GenerationResult> Function({required String requestID})
    >
    fetches,
  }) {
    var fetchCount = 0;
    return ({required requestID}) =>
        fetches[(fetchCount++).clamp(0, fetches.length - 1)](
          requestID: requestID,
        );
  }

  setUp(() {
    dexStore = DexStore(definitions: sampleData.definitions);
    calls = RecordedGenerationCalls();
    battleCalls = RecordedBattleCalls();
  });

  testWidgets('新しく保存された時は生まれた画面を開き、生成完了のイベントを 1 回送る', (tester) async {
    await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        requestGeneration: savedGeneration(
          monsterID: 'm1',
          status: GenerationStatus.saved,
          resultRequestID: null,
        ),
        fetchGeneration: unexpectedFetch,
      ),
    );
    expect(find.text('あたらしい なかま'), findsOneWidget);
    // 属性と最初の技は図鑑の定義 (その場で作った定義) にだけあり、見本の定義では引けない
    // ろう はモンスターの属性の札と、ろうアタックの属性の札の 2 つ
    expect(find.text('ろう'), findsNWidgets(2));
    expect(find.text('ろうアタック'), findsOneWidget);
    expect(calls.uploadedRequestIDs, ['request-1']);
    expect(calls.requestedRequestIDs, ['request-1']);
    expect(calls.loggedEvents, hasLength(1));
    expect(calls.loggedEvents.single.event, AnalyticsEvent.monsterGenerated);
    expect(calls.loggedEvents.single.parameters, {'source': 'album'});
  });

  testWidgets('人が写っている写真から生まれた時は、注意を出してから生まれた画面を開く', (tester) async {
    await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      settlesAfterOpening: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        requestGeneration: ({required requestID}) async {
          dexStore.applyServerSnapshot(
            monsters: [generatedWaxMonster(monsterID: 'm1')],
            partyMonsterIDs: null,
            definitions: definitionsWithWax(base: sampleData.definitions),
          );
          return GenerationResult(
            requestID: requestID,
            status: GenerationStatus.saved,
            monsterID: 'm1',
            rejectionReason: null,
            personDetected: true,
          );
        },
        fetchGeneration: unexpectedFetch,
      ),
    );
    expect(find.text('人が写っています'), findsOneWidget);
    expect(
      find.text('モンスターの画像は対戦で他の人にも見えます\n自分以外の人が写っている時は\nその人の同意を得てから使ってください'),
      findsOneWidget,
    );
    expect(find.text('あたらしい なかま'), findsNothing);
    await tester.tap(find.byKey(const Key('person-notice-close')));
    await tester.pumpAndSettle();
    expect(find.text('人が写っています'), findsNothing);
    expect(find.text('あたらしい なかま'), findsOneWidget);
    expect(calls.loggedEvents, hasLength(1));
  });

  testWidgets('同じ被写体 (duplicate) で終わった時は、人が写っていても注意を出さない', (tester) async {
    await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        requestGeneration: ({required requestID}) async {
          dexStore.applyServerSnapshot(
            monsters: [generatedWaxMonster(monsterID: 'm1')],
            partyMonsterIDs: null,
            definitions: definitionsWithWax(base: sampleData.definitions),
          );
          return GenerationResult(
            requestID: requestID,
            status: GenerationStatus.duplicate,
            monsterID: 'm1',
            rejectionReason: null,
            personDetected: true,
          );
        },
        fetchGeneration: unexpectedFetch,
      ),
    );
    expect(find.text('人が写っています'), findsNothing);
    expect(find.text('もう図鑑にいます'), findsOneWidget);
  });

  testWidgets('人が写っていない写真から生まれた時は注意を出さない', (tester) async {
    await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        requestGeneration: savedGeneration(
          monsterID: 'm1',
          status: GenerationStatus.saved,
          resultRequestID: null,
        ),
        fetchGeneration: unexpectedFetch,
      ),
    );
    expect(find.text('人が写っています'), findsNothing);
    expect(find.text('あたらしい なかま'), findsOneWidget);
  });

  group('被写体の範囲', () {
    /// 幅 40・高さ 30 の画像として読める写真 (範囲を決める画面は写真の大きさを読むため)。
    final readablePhoto = Uint8List.fromList(
      img.encodePng(img.Image(width: 40, height: 30)),
    );

    MonsterGenerator generatorWithSubjectMask({
      required Future<Uint8List?> Function({required Uint8List photo})
      createSubjectMask,
    }) => fakeMonsterGenerator(
      calls: calls,
      albumPhoto: null,
      uploadError: null,
      createSubjectMask: createSubjectMask,
      requestGeneration: savedGeneration(
        monsterID: 'm1',
        status: GenerationStatus.saved,
        resultRequestID: null,
      ),
      fetchGeneration: unexpectedFetch,
    );

    testWidgets(
      'OS の切り出しが被写体を見つけても自動では送らず、範囲を決める画面に被写体だけを切り抜く切り替えを切った状態で出す (#345)',
      (tester) async {
        await pumpGenerationScreen(
          tester: tester,
          startsFirstBattle: false,
          letsUserChooseSubjectRange: true,
          sourcePhoto: readablePhoto,
          generator: generatorWithSubjectMask(
            createSubjectMask: ({required photo}) async => testSubjectMaskBytes,
          ),
        );
        expect(find.text('モンスターにする範囲'), findsOneWidget);
        expect(find.byKey(const Key('square-crop-area')), findsOneWidget);
        expect(
          tester
              .widget<SwitchListTile>(
                find.byKey(const Key('subject-cutout-switch')),
              )
              .value,
          isFalse,
        );
        expect(find.text('被写体だけを切り抜く'), findsOneWidget);
        expect(find.text('この範囲で作る'), findsOneWidget);
        expect(find.text('切り抜いた絵で作る'), findsNothing);
        expect(find.textContaining('自動の切り出しを使えませんでした'), findsNothing);
        expect(calls.uploadedRequestIDs, isEmpty);
        expect(calls.uploadedMasks, isEmpty);
        expect(calls.requestedMaskSources, isEmpty);
      },
    );

    testWidgets(
      '被写体だけを切り抜く切り替えを入れると枠の代わりに切り抜いた絵を見せ、OS の切り出しのマスクを置いて ios_subject で生成する',
      (tester) async {
        await pumpGenerationScreen(
          tester: tester,
          startsFirstBattle: false,
          letsUserChooseSubjectRange: true,
          sourcePhoto: readablePhoto,
          generator: generatorWithSubjectMask(
            createSubjectMask: ({required photo}) async => testSubjectMaskBytes,
          ),
        );
        await tester.tap(find.byKey(const Key('subject-cutout-switch')));
        await tester.pump();
        expect(find.byKey(const Key('square-crop-area')), findsNothing);
        expect(find.byKey(const Key('cutout-preview')), findsOneWidget);
        expect(find.text('背景を消して被写体だけの絵で作ります'), findsOneWidget);
        expect(find.text('この範囲で作る'), findsNothing);
        expect(calls.uploadedRequestIDs, isEmpty);
        await tester.tap(find.text('切り抜いた絵で作る'));
        await tester.pumpAndSettle();
        expect(find.text('あたらしい なかま'), findsOneWidget);
        expect(calls.squareMaskCrops, isEmpty);
        expect(calls.uploadedMasks, [
          (requestID: 'request-1', mask: testSubjectMaskBytes),
        ]);
        expect(calls.requestedMaskSources, [GenerationMaskSource.iosSubject]);
      },
    );

    testWidgets('被写体が見つかっても切り替えを入れなければ、OS の切り出しのマスクではなく決めた枠を crop で生成する', (
      tester,
    ) async {
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        letsUserChooseSubjectRange: true,
        sourcePhoto: readablePhoto,
        generator: generatorWithSubjectMask(
          createSubjectMask: ({required photo}) async => testSubjectMaskBytes,
        ),
      );
      await tester.tap(find.text('この範囲で作る'));
      await tester.pumpAndSettle();
      expect(calls.squareMaskCrops, [(left: 5.0, top: 0.0, side: 30.0)]);
      expect(calls.uploadedMasks, [
        (requestID: 'request-1', mask: testSquareMaskBytes),
      ]);
      expect(calls.requestedMaskSources, [GenerationMaskSource.crop]);
      expect(find.text('あたらしい なかま'), findsOneWidget);
    });

    testWidgets('切り替えを入れてから切ると、枠で範囲を決める表示に戻り、決めた枠を crop で生成する', (tester) async {
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        letsUserChooseSubjectRange: true,
        sourcePhoto: readablePhoto,
        generator: generatorWithSubjectMask(
          createSubjectMask: ({required photo}) async => testSubjectMaskBytes,
        ),
      );
      await tester.tap(find.byKey(const Key('subject-cutout-switch')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('subject-cutout-switch')));
      await tester.pump();
      expect(find.byKey(const Key('square-crop-area')), findsOneWidget);
      expect(find.text('切り抜いた絵で作る'), findsNothing);
      await tester.tap(find.text('この範囲で作る'));
      await tester.pumpAndSettle();
      expect(calls.uploadedMasks, [
        (requestID: 'request-1', mask: testSquareMaskBytes),
      ]);
      expect(calls.requestedMaskSources, [GenerationMaskSource.crop]);
    });

    testWidgets('切り抜いた絵で作った後の失敗からもう一度試す時は、範囲を決める画面に戻さず同じマスクで送り直す', (
      tester,
    ) async {
      var requestCount = 0;
      var subjectMaskCount = 0;
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        letsUserChooseSubjectRange: true,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          createSubjectMask: ({required photo}) async {
            subjectMaskCount++;
            return testSubjectMaskBytes;
          },
          requestGeneration: ({required requestID}) async {
            if (++requestCount == 1) {
              throw const GenerationPhotoMissingException(
                message: '写真が見つかりません',
              );
            }
            return savedGeneration(
              monsterID: 'm1',
              status: GenerationStatus.saved,
              resultRequestID: null,
            )(requestID: requestID);
          },
          fetchGeneration: unexpectedFetch,
        ),
      );
      await tester.tap(find.byKey(const Key('subject-cutout-switch')));
      await tester.pump();
      await tester.tap(find.text('切り抜いた絵で作る'));
      await tester.pumpAndSettle();
      expect(find.text('写真が見つかりません'), findsOneWidget);
      await tester.tap(find.text('もう一度試す'));
      await tester.pumpAndSettle();
      expect(find.text('モンスターにする範囲'), findsNothing);
      expect(subjectMaskCount, 1);
      expect(calls.uploadedMasks, [
        (requestID: 'request-1', mask: testSubjectMaskBytes),
        (requestID: 'request-1', mask: testSubjectMaskBytes),
      ]);
      expect(calls.requestedMaskSources, [
        GenerationMaskSource.iosSubject,
        GenerationMaskSource.iosSubject,
      ]);
      expect(find.text('あたらしい なかま'), findsOneWidget);
    });

    testWidgets('初回の導線でも、範囲を決めるまでは相手を探さず、切り抜いた絵で作ると相手を探す表示に進む', (tester) async {
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: true,
        letsUserChooseSubjectRange: true,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          createSubjectMask: ({required photo}) async => testSubjectMaskBytes,
          // 生成を待っている間の表示を確かめるため、終わらせない (初回のバトルのタイマーを残さないため)
          requestGeneration: ({required requestID}) =>
              Completer<GenerationResult>().future,
          fetchGeneration: unexpectedFetch,
        ),
      );
      expect(find.text('モンスターにする範囲'), findsOneWidget);
      expect(find.text('相手を探しています'), findsNothing);
      expect(calls.requestedMaskSources, isEmpty);
      await tester.tap(find.byKey(const Key('subject-cutout-switch')));
      await tester.pump();
      await tester.tap(find.text('切り抜いた絵で作る'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('モンスターにする範囲'), findsNothing);
      expect(find.text('相手を探しています'), findsOneWidget);
      expect(calls.requestedMaskSources, [GenerationMaskSource.iosSubject]);
    });

    testWidgets(
      '範囲を決めない設定 (開発者メニューの見本の写真) で被写体が見つかった時は、選ばずに ios_subject で生成する',
      (tester) async {
        await pumpGenerationScreen(
          tester: tester,
          startsFirstBattle: false,
          photoSource: GenerationPhotoSource.sample,
          generator: generatorWithSubjectMask(
            createSubjectMask: ({required photo}) async => testSubjectMaskBytes,
          ),
        );
        expect(find.text('モンスターにする範囲'), findsNothing);
        expect(calls.uploadedMasks, [
          (requestID: 'request-1', mask: testSubjectMaskBytes),
        ]);
        expect(calls.requestedMaskSources, [GenerationMaskSource.iosSubject]);
        expect(find.text('あたらしい なかま'), findsOneWidget);
      },
    );

    testWidgets('OS の切り出しが被写体を見つけない時は範囲を決める画面を出し、決めた枠をマスクにして crop で生成する', (
      tester,
    ) async {
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        letsUserChooseSubjectRange: true,
        sourcePhoto: readablePhoto,
        generator: generatorWithSubjectMask(
          createSubjectMask: ({required photo}) async => null,
        ),
      );
      expect(find.text('モンスターにする範囲'), findsOneWidget);
      expect(find.text('被写体だけを切り抜く'), findsNothing);
      expect(find.textContaining('自動の切り出しを使えませんでした'), findsNothing);
      expect(calls.uploadedRequestIDs, isEmpty);

      // 枠 (初めは中央の 30 × 30) を左へ動かすと、写真の左端で止まる
      await tester.drag(
        find.byKey(const Key('square-crop-area')),
        const Offset(-200, 0),
      );
      await tester.pump();
      await tester.tap(find.text('この範囲で作る'));
      await tester.pumpAndSettle();
      expect(calls.squareMaskCrops, [(left: 0.0, top: 0.0, side: 30.0)]);
      expect(calls.uploadedMasks, [
        (requestID: 'request-1', mask: testSquareMaskBytes),
      ]);
      expect(calls.requestedMaskSources, [GenerationMaskSource.crop]);
      expect(find.text('あたらしい なかま'), findsOneWidget);
    });

    // Web の compute は同じスレッドで動くため、マスクを作り始める前に待ちの表示を描いていないと、押した後に画面が止まって見える (#302)
    testWidgets('「この範囲で作る」を押すと、マスクを作り始める前に待ちの表示を出し終えている', (tester) async {
      final shownOnSquareMaskStart = <({bool rangeButton, bool progress})>[];
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        letsUserChooseSubjectRange: true,
        sourcePhoto: readablePhoto,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          createSubjectMask: ({required photo}) async => null,
          createSquareMask: ({required photo, required crop}) async {
            shownOnSquareMaskStart.add((
              rangeButton: tester.any(find.text('この範囲で作る')),
              progress: tester.any(find.byType(CircularProgressIndicator)),
            ));
            return testSquareMaskBytes;
          },
          requestGeneration: savedGeneration(
            monsterID: 'm1',
            status: GenerationStatus.saved,
            resultRequestID: null,
          ),
          fetchGeneration: unexpectedFetch,
        ),
      );
      await tester.tap(find.text('この範囲で作る'));
      await tester.pumpAndSettle();
      expect(shownOnSquareMaskStart, [(rangeButton: false, progress: true)]);
      expect(find.text('あたらしい なかま'), findsOneWidget);
    });

    testWidgets('crop のマスクを作れずにもう一度試す時は、OS の切り出しをやり直さず決めた枠のまま範囲を決める画面に戻す', (
      tester,
    ) async {
      var subjectMaskCount = 0;
      var squareMaskCount = 0;
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        letsUserChooseSubjectRange: true,
        sourcePhoto: readablePhoto,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          createSubjectMask: ({required photo}) async {
            subjectMaskCount++;
            return null;
          },
          createSquareMask: ({required photo, required crop}) async {
            if (++squareMaskCount == 1) {
              throw const FormatException('マスクを作れません');
            }
            return testSquareMaskBytes;
          },
          requestGeneration: savedGeneration(
            monsterID: 'm1',
            status: GenerationStatus.saved,
            resultRequestID: null,
          ),
          fetchGeneration: unexpectedFetch,
        ),
      );
      await tester.drag(
        find.byKey(const Key('square-crop-area')),
        const Offset(-200, 0),
      );
      await tester.pump();
      await tester.tap(find.text('この範囲で作る'));
      await tester.pumpAndSettle();
      expect(find.textContaining('マスクを作れません'), findsOneWidget);
      await tester.tap(find.text('もう一度試す'));
      await tester.pumpAndSettle();
      expect(find.text('モンスターにする範囲'), findsOneWidget);
      expect(subjectMaskCount, 1);
      await tester.tap(find.text('この範囲で作る'));
      await tester.pumpAndSettle();
      expect(calls.squareMaskCrops, [
        (left: 0.0, top: 0.0, side: 30.0),
        (left: 0.0, top: 0.0, side: 30.0),
      ]);
      expect(calls.requestedMaskSources, [GenerationMaskSource.crop]);
      expect(find.text('あたらしい なかま'), findsOneWidget);
    });

    testWidgets('OS の切り出しが失敗した時は、そのエラーを出して範囲を決める画面にする', (tester) async {
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        letsUserChooseSubjectRange: true,
        sourcePhoto: readablePhoto,
        generator: generatorWithSubjectMask(
          createSubjectMask: ({required photo}) async =>
              throw PlatformException(
                code: 'subject_mask_failed',
                message: 'Vision のエラー',
              ),
        ),
      );
      expect(find.text('モンスターにする範囲'), findsOneWidget);
      expect(find.textContaining('Vision のエラー'), findsOneWidget);
    });

    testWidgets('範囲を決めない設定 (開発者メニューの見本の写真) で被写体が無い時は、マスクを置かずに none で生成する', (
      tester,
    ) async {
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        photoSource: GenerationPhotoSource.sample,
        letsUserChooseSubjectRange: false,
        generator: generatorWithSubjectMask(
          createSubjectMask: ({required photo}) async => null,
        ),
      );
      expect(find.text('モンスターにする範囲'), findsNothing);
      expect(calls.uploadedMasks, isEmpty);
      expect(calls.requestedMaskSources, [GenerationMaskSource.none]);
      expect(find.text('あたらしい なかま'), findsOneWidget);
    });

    testWidgets('写真が見つからず置き直す時は、マスクも置き直し、範囲は決め直させない', (tester) async {
      var requestCount = 0;
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        letsUserChooseSubjectRange: true,
        sourcePhoto: readablePhoto,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          createSubjectMask: ({required photo}) async => null,
          requestGeneration: ({required requestID}) async {
            if (++requestCount == 1) {
              throw const GenerationPhotoMissingException(
                message: '写真が見つかりません',
              );
            }
            return savedGeneration(
              monsterID: 'm1',
              status: GenerationStatus.saved,
              resultRequestID: null,
            )(requestID: requestID);
          },
          fetchGeneration: unexpectedFetch,
        ),
      );
      await tester.tap(find.text('この範囲で作る'));
      await tester.pumpAndSettle();
      expect(find.text('写真が見つかりません'), findsOneWidget);
      await tester.tap(find.text('もう一度試す'));
      await tester.pumpAndSettle();
      expect(find.text('モンスターにする範囲'), findsNothing);
      expect(calls.squareMaskCrops, hasLength(1));
      expect(calls.uploadedRequestIDs, ['request-1', 'request-1']);
      expect(calls.uploadedMasks, hasLength(2));
      expect(calls.requestedMaskSources, [
        GenerationMaskSource.crop,
        GenerationMaskSource.crop,
      ]);
      expect(find.text('あたらしい なかま'), findsOneWidget);
    });
  });

  testWidgets('同じ写真の別の要求の結果を使い回した時は、図鑑にいるモンスターを開きイベントを送らない', (tester) async {
    await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        requestGeneration: savedGeneration(
          monsterID: 'm1',
          status: GenerationStatus.saved,
          resultRequestID: 'earlier-request',
        ),
        fetchGeneration: unexpectedFetch,
      ),
    );
    expect(find.text('もう図鑑にいます'), findsOneWidget);
    expect(find.text('ロウソクン'), findsOneWidget);
    expect(calls.loggedEvents, isEmpty);
  });

  testWidgets('同じ被写体 (duplicate) の時は、二重に登録せず図鑑にいるモンスターを開く', (tester) async {
    final closedActions = await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        requestGeneration: savedGeneration(
          monsterID: 'm1',
          status: GenerationStatus.duplicate,
          resultRequestID: null,
        ),
        fetchGeneration: unexpectedFetch,
      ),
    );
    expect(find.text('もう図鑑にいます'), findsOneWidget);
    expect(dexStore.monsters, hasLength(1));
    expect(calls.loggedEvents, isEmpty);

    // 「手持ちを増やす」で生まれた画面と生成の画面を閉じ、撮る画面に戻る
    await tester.tap(find.text('手持ちを増やす'));
    await tester.pumpAndSettle();
    expect(find.text('開く'), findsOneWidget);
    expect(closedActions, [null]);
  });

  testWidgets(
    '途中の状態が続いた時はローディングのまま 5 秒ごとに同じ要求 ID で読み直し、生まれたらボタンを押さずに生まれた画面を開く',
    (tester) async {
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        settlesAfterOpening: false,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          requestGeneration: pendingGeneration,
          fetchGeneration: fetchesInOrder(
            fetches: [
              pendingGeneration,
              processingGeneration,
              savedGeneration(
                monsterID: 'm1',
                status: GenerationStatus.saved,
                resultRequestID: null,
              ),
            ],
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('もう少し待ってね'), findsNothing);
      expect(calls.fetchedRequestIDs, isEmpty);

      await tester.pump(const Duration(seconds: 5));
      expect(calls.fetchedRequestIDs, ['request-1']);
      await tester.pump(const Duration(seconds: 5));
      expect(calls.fetchedRequestIDs, ['request-1', 'request-1']);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('もう少し待ってね'), findsNothing);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(calls.fetchedRequestIDs, ['request-1', 'request-1', 'request-1']);
      expect(find.text('あたらしい なかま'), findsOneWidget);
      expect(calls.loggedEvents, hasLength(1));
    },
  );

  testWidgets('途中の状態が 40 秒続いたらもう少し待ってねを出し、もう一度確かめると読み直してまたローディングで待つ', (
    tester,
  ) async {
    await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      settlesAfterOpening: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        requestGeneration: pendingGeneration,
        fetchGeneration: pendingGeneration,
      ),
    );
    await tester.pump(const Duration(seconds: 39));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('もう少し待ってね'), findsNothing);
    expect(calls.fetchedRequestIDs, hasLength(7));

    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(calls.fetchedRequestIDs, hasLength(8));
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('もう少し待ってね'), findsOneWidget);
    expect(find.text('もう一度確かめる'), findsOneWidget);
    expect(find.text('あとで見る'), findsOneWidget);

    await tester.tap(find.text('もう一度確かめる'));
    await tester.pump();
    await tester.pump();
    expect(calls.fetchedRequestIDs, hasLength(9));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('もう少し待ってね'), findsNothing);
    await tester.pump(const Duration(seconds: 5));
    expect(calls.fetchedRequestIDs, hasLength(10));
    expect(calls.fetchedRequestIDs, everyElement('request-1'));

    await tester.pump(const Duration(seconds: 35));
    await tester.pump();
    expect(find.text('もう少し待ってね'), findsOneWidget);
  });

  testWidgets('読み直している間に画面を閉じたら、読み直しをやめる', (tester) async {
    await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      settlesAfterOpening: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        requestGeneration: pendingGeneration,
        fetchGeneration: pendingGeneration,
      ),
    );
    await tester.pump(const Duration(seconds: 6));
    expect(calls.fetchedRequestIDs, hasLength(1));

    await tester.tap(find.byIcon(Icons.close));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const Key('close-confirmation-close')));
    await tester.pumpAndSettle();
    expect(find.text('開く'), findsOneWidget);
    await tester.pump(const Duration(seconds: 40));
    expect(calls.fetchedRequestIDs, hasLength(1));
  });

  testWidgets(
    '読み直しの応答を待っている間に閉じ、その応答で新しく生まれていた時は生成完了のイベントを 1 回送る (issue #475)',
    (tester) async {
      final fetchReply = Completer<GenerationResult>();
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        settlesAfterOpening: false,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          requestGeneration: pendingGeneration,
          fetchGeneration: ({required requestID}) => fetchReply.future,
        ),
      );
      await tester.pump(const Duration(seconds: 6));
      expect(calls.fetchedRequestIDs, hasLength(1));

      await tester.tap(find.byIcon(Icons.close));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const Key('close-confirmation-close')));
      await tester.pumpAndSettle();
      expect(find.byType(GenerationScreen), findsNothing);
      expect(calls.loggedEvents, isEmpty);

      fetchReply.complete(
        const GenerationResult(
          requestID: 'request-1',
          status: GenerationStatus.saved,
          monsterID: 'm1',
          rejectionReason: null,
          personDetected: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(calls.loggedEvents, hasLength(1));
      expect(calls.loggedEvents.single.event, AnalyticsEvent.monsterGenerated);
      expect(find.text('開く'), findsOneWidget);
      expect(find.text('あたらしい なかま'), findsNothing);
    },
  );

  testWidgets('使い回した別の要求が判定待ちの時は、使い回し先の要求 ID で読み直す', (tester) async {
    // 開く時の pumpAndSettle が、読み直しで生まれた後の画面まで進める
    await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        requestGeneration: ({required requestID}) async =>
            const GenerationResult(
              requestID: 'earlier-request',
              status: GenerationStatus.pendingJudge,
              monsterID: null,
              rejectionReason: null,
              personDetected: false,
            ),
        fetchGeneration: savedGeneration(
          monsterID: 'm1',
          status: GenerationStatus.saved,
          resultRequestID: null,
        ),
      ),
    );
    expect(calls.fetchedRequestIDs, ['earlier-request']);
    // 読み直した結果は使い回し先の要求のもので、この写真から新しく生まれたのではない
    expect(find.text('もう図鑑にいます'), findsOneWidget);
    expect(calls.loggedEvents, isEmpty);
  });

  testWidgets('生成しなかった時は理由を出す', (tester) async {
    await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        requestGeneration: ({required requestID}) async => GenerationResult(
          requestID: requestID,
          status: GenerationStatus.rejected,
          monsterID: null,
          rejectionReason: GenerationRejectionReason.faceDetected,
          personDetected: false,
        ),
        fetchGeneration: unexpectedFetch,
      ),
    );
    expect(find.text('生まれませんでした'), findsOneWidget);
    expect(find.text('人が写っている写真からは作れません\n物だけを撮ってください'), findsOneWidget);
    expect(calls.loggedEvents, isEmpty);
  });

  testWidgets('失敗した時は失敗を出す', (tester) async {
    await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        requestGeneration: ({required requestID}) async => GenerationResult(
          requestID: requestID,
          status: GenerationStatus.failed,
          monsterID: null,
          rejectionReason: null,
          personDetected: false,
        ),
        fetchGeneration: unexpectedFetch,
      ),
    );
    expect(find.text('生成に失敗しました\nもう一度撮ってみてください'), findsOneWidget);
  });

  testWidgets('呼び出しが例外で終わったらエラーをそのまま出し、もう一度試すと写真を送り直さず同じ要求 ID で呼ぶ', (
    tester,
  ) async {
    var remainingFailureCount = 1;
    await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        requestGeneration: ({required requestID}) async {
          if (remainingFailureCount > 0) {
            remainingFailureCount--;
            throw Exception('deadline-exceeded');
          }
          return savedGeneration(
            monsterID: 'm1',
            status: GenerationStatus.saved,
            resultRequestID: null,
          )(requestID: requestID);
        },
        fetchGeneration: unexpectedFetch,
      ),
    );
    expect(find.text('Exception: deadline-exceeded'), findsOneWidget);
    await tester.tap(find.text('もう一度試す'));
    await tester.pumpAndSettle();
    expect(calls.uploadedRequestIDs, ['request-1']);
    expect(calls.requestedRequestIDs, ['request-1', 'request-1']);
    expect(find.text('あたらしい なかま'), findsOneWidget);
  });

  testWidgets(
    '新しく保存されたのに図鑑の反映を待てなかった時も生成完了のイベントを送り、もう一度試して生まれた画面を開いても二重に送らない (issue #475)',
    (tester) async {
      var requestCount = 0;
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        settlesAfterOpening: false,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          // 1 回目はサーバーが保存を返すが図鑑に届かず、2 回目 (同じ要求 ID の再送) で図鑑に届く
          requestGeneration: ({required requestID}) async {
            requestCount++;
            if (requestCount == 1) {
              return GenerationResult(
                requestID: requestID,
                status: GenerationStatus.saved,
                monsterID: 'm1',
                rejectionReason: null,
                personDetected: false,
              );
            }
            return savedGeneration(
              monsterID: 'm1',
              status: GenerationStatus.saved,
              resultRequestID: null,
            )(requestID: requestID);
          },
          fetchGeneration: unexpectedFetch,
        ),
      );
      await tester.pump(const Duration(seconds: 31));
      await tester.pump();
      expect(find.text('もう一度試す'), findsOneWidget);
      expect(calls.loggedEvents, hasLength(1));
      expect(calls.loggedEvents.single.event, AnalyticsEvent.monsterGenerated);

      await tester.tap(find.text('もう一度試す'));
      await tester.pumpAndSettle();
      expect(calls.requestedRequestIDs, ['request-1', 'request-1']);
      expect(find.text('あたらしい なかま'), findsOneWidget);
      expect(calls.loggedEvents, hasLength(1));
    },
  );

  // Web の compute は同じスレッドで動くため、写真を整え直す前に待ちの表示を描いていないと、押した後に画面が止まって見える (#312)
  testWidgets('写真を整えられずにもう一度試すと、整え直す前に待ちの表示を出し終えている', (tester) async {
    final shownOnPreparePhotoStart = <({bool retryButton, bool progress})>[];
    await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        preparePhoto: ({required sourceBytes}) async {
          shownOnPreparePhotoStart.add((
            retryButton: tester.any(find.text('もう一度試す')),
            progress: tester.any(find.byType(CircularProgressIndicator)),
          ));
          if (shownOnPreparePhotoStart.length == 1) {
            throw const FormatException('写真を読めませんでした');
          }
          return sourceBytes;
        },
        requestGeneration: savedGeneration(
          monsterID: 'm1',
          status: GenerationStatus.saved,
          resultRequestID: null,
        ),
        fetchGeneration: unexpectedFetch,
      ),
    );
    expect(find.text('FormatException: 写真を読めませんでした'), findsOneWidget);
    await tester.tap(find.text('もう一度試す'));
    await tester.pumpAndSettle();
    expect(shownOnPreparePhotoStart.last, (retryButton: false, progress: true));
    expect(shownOnPreparePhotoStart, hasLength(2));
    expect(find.text('あたらしい なかま'), findsOneWidget);
  });

  testWidgets('サーバーが写真を見つけられなかった時は、もう一度試すと同じ要求 ID で写真を置き直して呼ぶ', (tester) async {
    var remainingFailureCount = 1;
    await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        requestGeneration: ({required requestID}) async {
          if (remainingFailureCount > 0) {
            remainingFailureCount--;
            throw const GenerationPhotoMissingException(
              message: '写真が見つかりません。写真を上げ直してください',
            );
          }
          return savedGeneration(
            monsterID: 'm1',
            status: GenerationStatus.saved,
            resultRequestID: null,
          )(requestID: requestID);
        },
        fetchGeneration: unexpectedFetch,
      ),
    );
    expect(find.text('写真が見つかりません。写真を上げ直してください'), findsOneWidget);
    await tester.tap(find.text('もう一度試す'));
    await tester.pumpAndSettle();
    expect(calls.uploadedRequestIDs, ['request-1', 'request-1']);
    expect(calls.requestedRequestIDs, ['request-1', 'request-1']);
    expect(find.text('あたらしい なかま'), findsOneWidget);
  });

  testWidgets('ログインしていない時 (DEBUG でログインを飛ばした) は送る前のエラーをそのまま出し、生成を呼ばない', (
    tester,
  ) async {
    await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: StateError('ログインしていないため生成できません'),
        requestGeneration: ({required requestID}) =>
            throw StateError('requestGeneration は呼ばない'),
        fetchGeneration: unexpectedFetch,
      ),
    );
    expect(find.text('Bad state: ログインしていないため生成できません'), findsOneWidget);
    expect(find.text('もう一度試す'), findsOneWidget);
    expect(calls.requestedRequestIDs, isEmpty);
  });

  testWidgets('生まれた画面で手持ちに入れると、図鑑を開くよう閉じる', (tester) async {
    final closedActions = await pumpGenerationScreen(
      tester: tester,
      startsFirstBattle: false,
      generator: fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        requestGeneration: savedGeneration(
          monsterID: 'm1',
          status: GenerationStatus.saved,
          resultRequestID: null,
        ),
        fetchGeneration: unexpectedFetch,
      ),
    );
    await tester.tap(find.text('手持ちに入れる'));
    await tester.pumpAndSettle();
    expect(closedActions, [ResultScreenAction.openDex]);
    expect(dexStore.isInParty(monsterID: 'm1'), isTrue);
  });

  group('モンスターを作っている途中で閉じる (issue #458)', () {
    /// [reply] が完了するまで結果を返さない生成。
    MonsterGenerator generatorWaitingForReply({
      required Completer<GenerationResult> reply,
    }) => fakeMonsterGenerator(
      calls: calls,
      albumPhoto: null,
      uploadError: null,
      requestGeneration: ({required requestID}) => reply.future,
      fetchGeneration: unexpectedFetch,
    );

    /// サーバーが m1 を保存して図鑑に届けた後の結果。
    GenerationResult savedM1Result({required bool personDetected}) {
      dexStore.applyServerSnapshot(
        monsters: [generatedWaxMonster(monsterID: 'm1')],
        partyMonsterIDs: null,
        definitions: definitionsWithWax(base: sampleData.definitions),
      );
      return GenerationResult(
        requestID: 'request-1',
        status: GenerationStatus.saved,
        monsterID: 'm1',
        rejectionReason: null,
        personDetected: personDetected,
      );
    }

    /// 画面の切り替えとダイアログの演出が終わるまで進める (待つ表示の進捗は止まらないため、時間を指定して進める)。
    Future<void> pumpTransition({required WidgetTester tester}) async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    /// 左上の「閉じる」を押す。
    Future<void> tapClose({required WidgetTester tester}) async {
      await tester.tap(find.byIcon(Icons.close));
      await pumpTransition(tester: tester);
    }

    /// Android の戻る操作をする。
    Future<void> pressAndroidBack({required WidgetTester tester}) async {
      await tester.binding.handlePopRoute();
      await pumpTransition(tester: tester);
    }

    /// 閉じてよいかの確認が出ていることを確かめる。
    void expectCloseConfirmation() {
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('モンスターを作成中'), findsOneWidget);
      expect(find.text('閉じても作り続けて\n生まれたら図鑑に入ります'), findsOneWidget);
    }

    /// [operate] (左上の「閉じる」か戻る操作) をすると、確認を出さずに前の画面へ戻ることを確かめる。
    Future<void> expectClosesWithoutConfirmation({
      required WidgetTester tester,
      required Future<void> Function({required WidgetTester tester}) operate,
      required List<ResultScreenAction?> closedActions,
    }) async {
      await operate(tester: tester);
      expect(find.byType(AlertDialog), findsNothing);
      await tester.pumpAndSettle();
      expect(find.byType(GenerationScreen), findsNothing);
      expect(closedActions, [null]);
    }

    for (final (operationName, operate) in [
      ('左上の「閉じる」', tapClose),
      ('Android の戻る操作', pressAndroidBack),
    ]) {
      testWidgets('$operationName で確認を出し、「待つ」を選ぶと残って、生まれたら生まれた画面を開く', (
        tester,
      ) async {
        final reply = Completer<GenerationResult>();
        final closedActions = await pumpGenerationScreen(
          tester: tester,
          startsFirstBattle: false,
          settlesAfterOpening: false,
          generator: generatorWaitingForReply(reply: reply),
        );
        await operate(tester: tester);
        expectCloseConfirmation();

        await tester.tap(find.byKey(const Key('close-confirmation-wait')));
        await pumpTransition(tester: tester);
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.byType(GenerationScreen), findsOneWidget);
        expect(closedActions, isEmpty);

        reply.complete(savedM1Result(personDetected: false));
        await tester.pumpAndSettle();
        expect(find.text('あたらしい なかま'), findsOneWidget);
      });

      testWidgets('$operationName で確認を出し、「閉じる」を選ぶと前の画面に戻る', (tester) async {
        final closedActions = await pumpGenerationScreen(
          tester: tester,
          startsFirstBattle: false,
          settlesAfterOpening: false,
          generator: generatorWaitingForReply(
            reply: Completer<GenerationResult>(),
          ),
        );
        await operate(tester: tester);
        expectCloseConfirmation();

        await tester.tap(find.byKey(const Key('close-confirmation-close')));
        await tester.pumpAndSettle();
        expect(find.byType(GenerationScreen), findsNothing);
        expect(find.text('開く'), findsOneWidget);
        expect(closedActions, [null]);
      });
    }

    /// 生成の画面を開き、結果が届く前に確認を出して「閉じる」を選び、前の画面に戻ったところで止める。
    Future<void> closeBeforeReply({
      required WidgetTester tester,
      required Completer<GenerationResult> reply,
    }) async {
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        settlesAfterOpening: false,
        generator: generatorWaitingForReply(reply: reply),
      );
      await tapClose(tester: tester);
      expectCloseConfirmation();
      await tester.tap(find.byKey(const Key('close-confirmation-close')));
      await tester.pumpAndSettle();
      expect(find.byType(GenerationScreen), findsNothing);
    }

    testWidgets('閉じた後に自分の要求で新しく生まれた時は、表示を変えずに生成完了のイベントを 1 回送る (issue #475)', (
      tester,
    ) async {
      final reply = Completer<GenerationResult>();
      await closeBeforeReply(tester: tester, reply: reply);
      expect(calls.loggedEvents, isEmpty);

      reply.complete(savedM1Result(personDetected: true));
      await tester.pumpAndSettle();
      expect(calls.loggedEvents, hasLength(1));
      expect(calls.loggedEvents.single.event, AnalyticsEvent.monsterGenerated);
      expect(calls.loggedEvents.single.parameters, {'source': 'album'});
      expect(find.text('開く'), findsOneWidget);
      expect(find.text('あたらしい なかま'), findsNothing);
      expect(find.text('人が写っています'), findsNothing);
    });

    for (final (situation, resultRequestID, status) in [
      ('同じ被写体 (duplicate) だった', 'request-1', GenerationStatus.duplicate),
      ('同じ写真の別の要求の結果を使い回した', 'earlier-request', GenerationStatus.saved),
    ]) {
      testWidgets('閉じた後に届いた結果が$situation時は、生成完了のイベントを送らない', (tester) async {
        final reply = Completer<GenerationResult>();
        await closeBeforeReply(tester: tester, reply: reply);

        dexStore.applyServerSnapshot(
          monsters: [generatedWaxMonster(monsterID: 'm1')],
          partyMonsterIDs: null,
          definitions: definitionsWithWax(base: sampleData.definitions),
        );
        reply.complete(
          GenerationResult(
            requestID: resultRequestID,
            status: status,
            monsterID: 'm1',
            rejectionReason: null,
            personDetected: false,
          ),
        );
        await tester.pumpAndSettle();
        expect(calls.loggedEvents, isEmpty);
        expect(find.text('開く'), findsOneWidget);
      });
    }

    testWidgets('確認の外を押した時と、確認を戻る操作で閉じた時は、待つ方として画面に残る', (tester) async {
      final closedActions = await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        settlesAfterOpening: false,
        generator: generatorWaitingForReply(
          reply: Completer<GenerationResult>(),
        ),
      );
      await tapClose(tester: tester);
      expectCloseConfirmation();
      await tester.tapAt(const Offset(195, 20));
      await pumpTransition(tester: tester);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(GenerationScreen), findsOneWidget);

      await tapClose(tester: tester);
      expectCloseConfirmation();
      await pressAndroidBack(tester: tester);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(GenerationScreen), findsOneWidget);
      expect(closedActions, isEmpty);
    });

    testWidgets('写真を送っている間に閉じても、送り終えたら生成をサーバーに頼む', (tester) async {
      final photoUpload = Completer<void>();
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        settlesAfterOpening: false,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          photoUpload: photoUpload.future,
          requestGeneration: pendingGeneration,
          fetchGeneration: unexpectedFetch,
        ),
      );
      expect(calls.uploadedRequestIDs, isEmpty);
      await tapClose(tester: tester);
      expectCloseConfirmation();
      await tester.tap(find.byKey(const Key('close-confirmation-close')));
      await tester.pumpAndSettle();
      expect(find.byType(GenerationScreen), findsNothing);
      expect(calls.requestedRequestIDs, isEmpty);

      photoUpload.complete();
      await tester.pumpAndSettle();
      expect(calls.requestedRequestIDs, ['request-1']);
    });

    testWidgets('確認を出している間に生まれたら、確認を閉じて、人が写っている注意と生まれた画面に進む', (tester) async {
      final reply = Completer<GenerationResult>();
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        settlesAfterOpening: false,
        generator: generatorWaitingForReply(reply: reply),
      );
      await tapClose(tester: tester);
      expectCloseConfirmation();

      reply.complete(savedM1Result(personDetected: true));
      await pumpTransition(tester: tester);
      expect(find.text('モンスターを作成中'), findsNothing);
      expect(find.text('人が写っています'), findsOneWidget);
      await tester.tap(find.byKey(const Key('person-notice-close')));
      await tester.pumpAndSettle();
      expect(find.text('あたらしい なかま'), findsOneWidget);
    });

    testWidgets('確認を出している間に失敗したら、確認を閉じてエラーを出し、もう一度試した後に閉じるとまた確認を出す', (
      tester,
    ) async {
      final firstReply = Completer<GenerationResult>();
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        settlesAfterOpening: false,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          requestGeneration: ({required requestID}) =>
              calls.requestedRequestIDs.length == 1
              ? firstReply.future
              : Completer<GenerationResult>().future,
          fetchGeneration: unexpectedFetch,
        ),
      );
      await tapClose(tester: tester);
      expectCloseConfirmation();

      firstReply.completeError(Exception('deadline-exceeded'));
      await pumpTransition(tester: tester);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Exception: deadline-exceeded'), findsOneWidget);

      await tester.tap(find.text('もう一度試す'));
      await pumpTransition(tester: tester);
      expect(calls.requestedRequestIDs, hasLength(2));
      await tapClose(tester: tester);
      expectCloseConfirmation();
    });

    testWidgets('確認を出している間に 40 秒が過ぎたら、確認を閉じて「もう少し待ってね」を出し、そこからは確認なしで閉じる', (
      tester,
    ) async {
      final closedActions = await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        settlesAfterOpening: false,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          requestGeneration: pendingGeneration,
          fetchGeneration: pendingGeneration,
        ),
      );
      await tapClose(tester: tester);
      expectCloseConfirmation();
      await tester.pump(const Duration(seconds: 38));
      expectCloseConfirmation();

      await tester.pump(const Duration(seconds: 2));
      await pumpTransition(tester: tester);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('もう少し待ってね'), findsOneWidget);
      await expectClosesWithoutConfirmation(
        tester: tester,
        operate: tapClose,
        closedActions: closedActions,
      );
    });

    testWidgets('「もう一度確かめる」の後に確認を出している間に失敗したら、確認を閉じて失敗の表示に進む', (tester) async {
      final secondReply = Completer<GenerationResult>();
      var isCheckingAgain = false;
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        settlesAfterOpening: false,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          requestGeneration: pendingGeneration,
          fetchGeneration: ({required requestID}) => isCheckingAgain
              ? secondReply.future
              : pendingGeneration(requestID: requestID),
        ),
      );
      await tester.pump(const Duration(seconds: 40));
      await pumpTransition(tester: tester);
      isCheckingAgain = true;
      await tester.tap(find.text('もう一度確かめる'));
      await pumpTransition(tester: tester);
      await tapClose(tester: tester);
      expectCloseConfirmation();

      secondReply.completeError(Exception('deadline-exceeded'));
      await pumpTransition(tester: tester);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Exception: deadline-exceeded'), findsOneWidget);
    });

    testWidgets('写真を整えている間 (送る前) は確認なしで閉じる', (tester) async {
      final closedActions = await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        settlesAfterOpening: false,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          preparePhoto: ({required sourceBytes}) =>
              Completer<Uint8List>().future,
          requestGeneration: pendingGeneration,
          fetchGeneration: unexpectedFetch,
        ),
      );
      expect(find.text('写真を整えています'), findsOneWidget);
      await expectClosesWithoutConfirmation(
        tester: tester,
        operate: tapClose,
        closedActions: closedActions,
      );
    });

    testWidgets('範囲を決める画面と、決めた範囲を切り出している間 (送る前) は確認なしで閉じる', (tester) async {
      final generator = fakeMonsterGenerator(
        calls: calls,
        albumPhoto: null,
        uploadError: null,
        createSubjectMask: ({required photo}) async => null,
        createSquareMask: ({required photo, required crop}) =>
            Completer<Uint8List>().future,
        requestGeneration: pendingGeneration,
        fetchGeneration: unexpectedFetch,
      );
      await expectClosesWithoutConfirmation(
        tester: tester,
        operate: tapClose,
        closedActions: await pumpGenerationScreen(
          tester: tester,
          startsFirstBattle: false,
          letsUserChooseSubjectRange: true,
          generator: generator,
        ),
      );

      final closedActions = await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        letsUserChooseSubjectRange: true,
        generator: generator,
      );
      await tester.tap(find.text('この範囲で作る'));
      await pumpTransition(tester: tester);
      expect(find.text('範囲を切り出しています'), findsOneWidget);
      await expectClosesWithoutConfirmation(
        tester: tester,
        operate: tapClose,
        closedActions: closedActions,
      );
      expect(calls.uploadedRequestIDs, isEmpty);
    });

    for (final (operationName, operate) in [
      ('左上の「閉じる」', tapClose),
      ('Android の戻る操作', pressAndroidBack),
    ]) {
      testWidgets('生まれなかった時と、失敗した時の表示は、$operationName で確認なしで閉じる', (
        tester,
      ) async {
        for (final (requestGeneration, shownText) in [
          (
            ({required String requestID}) async => GenerationResult(
              requestID: requestID,
              status: GenerationStatus.rejected,
              monsterID: null,
              rejectionReason: GenerationRejectionReason.explicitContent,
              personDetected: false,
            ),
            '生まれませんでした',
          ),
          (
            ({required String requestID}) async =>
                throw Exception('deadline-exceeded'),
            '生成できませんでした',
          ),
        ]) {
          final closedActions = await pumpGenerationScreen(
            tester: tester,
            startsFirstBattle: false,
            generator: fakeMonsterGenerator(
              calls: calls,
              albumPhoto: null,
              uploadError: null,
              requestGeneration: requestGeneration,
              fetchGeneration: unexpectedFetch,
            ),
          );
          expect(find.text(shownText), findsOneWidget);
          await expectClosesWithoutConfirmation(
            tester: tester,
            operate: operate,
            closedActions: closedActions,
          );
        }
      });
    }

    testWidgets('初回の導線で「もう図鑑にいます」が出た時は確認なしで閉じる', (tester) async {
      final closedActions = await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: true,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          requestGeneration: savedGeneration(
            monsterID: 'm1',
            status: GenerationStatus.duplicate,
            resultRequestID: null,
          ),
          fetchGeneration: unexpectedFetch,
        ),
      );
      await pumpTransition(tester: tester);
      expect(find.text('もう図鑑にいます'), findsOneWidget);
      await expectClosesWithoutConfirmation(
        tester: tester,
        operate: tapClose,
        closedActions: closedActions,
      );
    });

    for (final (situation, choosesToWait) in [
      ('確認で「待つ」を選んだ後に生まれたら', true),
      ('確認を出している間に生まれたら、確認を閉じて', false),
    ]) {
      testWidgets('初回の導線で、$situation 最初のバトルが始まる', (tester) async {
        final reply = Completer<GenerationResult>();
        await pumpGenerationScreen(
          tester: tester,
          startsFirstBattle: true,
          generator: generatorWaitingForReply(reply: reply),
        );
        await tapClose(tester: tester);
        expectCloseConfirmation();
        if (choosesToWait) {
          await tester.tap(find.byKey(const Key('close-confirmation-wait')));
          await pumpTransition(tester: tester);
        }

        reply.complete(savedM1Result(personDetected: false));
        await pumpTransition(tester: tester);
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.textContaining(RegExp(r'^CPU .+ があらわれた$')), findsOneWidget);
        await tester.pump(const Duration(seconds: 2));
        await tester.pump(const Duration(seconds: 1));
        expect(find.byType(BattleScreen), findsOneWidget);
        expect(dexStore.isInParty(monsterID: 'm1'), isTrue);
      });
    }

    testWidgets('結果が届いた後に、生まれたモンスターが図鑑に届くのを待っている間は確認なしで閉じる', (tester) async {
      final closedActions = await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        settlesAfterOpening: false,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          requestGeneration: ({required requestID}) async => GenerationResult(
            requestID: requestID,
            status: GenerationStatus.saved,
            monsterID: 'm1',
            rejectionReason: null,
            personDetected: false,
          ),
          fetchGeneration: unexpectedFetch,
        ),
      );
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      await expectClosesWithoutConfirmation(
        tester: tester,
        operate: tapClose,
        closedActions: closedActions,
      );
      // 図鑑に届くのを待つタイマーを残さない
      savedM1Result(personDetected: false);
      await tester.pumpAndSettle();
    });

    testWidgets('送り始めてから画面が描き直されるまでの間に閉じようとしても、確認を出す', (tester) async {
      final closedActions = await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        letsUserChooseSubjectRange: true,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          createSubjectMask: ({required photo}) async => testSubjectMaskBytes,
          requestGeneration: ({required requestID}) =>
              Completer<GenerationResult>().future,
          fetchGeneration: unexpectedFetch,
        ),
      );
      await tester.tap(find.byKey(const Key('subject-cutout-switch')));
      await tester.pump();
      // 画面を描き直さずに、送り始めた直後の閉じる操作をする
      await tester.tap(find.text('切り抜いた絵で作る'));
      await tapClose(tester: tester);
      expectCloseConfirmation();
      expect(closedActions, isEmpty);
    });

    testWidgets('結果が届いてから画面が描き直されるまでの間に閉じても、確認を出さずに閉じる', (tester) async {
      final reply = Completer<GenerationResult>();
      final closedActions = await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: false,
        settlesAfterOpening: false,
        generator: generatorWaitingForReply(reply: reply),
      );
      reply.complete(
        GenerationResult(
          requestID: 'request-1',
          status: GenerationStatus.saved,
          monsterID: 'm1',
          rejectionReason: null,
          personDetected: false,
        ),
      );
      // 画面を描き直さずに、結果を受け取る処理だけを進める
      await tester.idle();
      await expectClosesWithoutConfirmation(
        tester: tester,
        operate: tapClose,
        closedActions: closedActions,
      );
      // 図鑑に届くのを待つタイマーを残さない
      savedM1Result(personDetected: false);
      await tester.pumpAndSettle();
    });
  });

  group('初回の導線 (手持ちが空の時)', () {
    /// 生成の結果の表示まで進める (相手を探す表示の進捗は止まらないため、時間を指定して進める)。
    Future<void> pumpUntilResult({required WidgetTester tester}) async {
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets('生成しなかった時 (rejected) は相手を探す表示をやめ、初回でない時と同じ理由を出す', (
      tester,
    ) async {
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: true,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          requestGeneration: ({required requestID}) async => GenerationResult(
            requestID: requestID,
            status: GenerationStatus.rejected,
            monsterID: null,
            rejectionReason: GenerationRejectionReason.explicitContent,
            personDetected: false,
          ),
          fetchGeneration: unexpectedFetch,
        ),
      );
      await pumpUntilResult(tester: tester);
      expect(find.text('相手を探しています'), findsNothing);
      expect(find.text('生まれませんでした'), findsOneWidget);
      expect(find.text('この写真からはモンスターを作れません'), findsOneWidget);
      expect(find.byType(BattleScreen), findsNothing);
      expect(dexStore.party, isEmpty);
      expect(firstExperienceSteps(), ['photo_selected', 'generation_failed']);
    });

    testWidgets('判定待ち (pending_judge) の間は相手を探す表示を続け、40 秒続いたら「もう少し待ってね」に戻す', (
      tester,
    ) async {
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: true,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          requestGeneration: pendingGeneration,
          fetchGeneration: pendingGeneration,
        ),
      );
      await pumpUntilResult(tester: tester);
      expect(find.text('相手を探しています'), findsOneWidget);
      expect(find.text('もう少し待ってね'), findsNothing);
      // 読み直している間は、まだ生成に失敗していない
      expect(firstExperienceSteps(), ['photo_selected']);

      await tester.pump(const Duration(seconds: 40));
      await tester.pump();
      expect(find.text('相手を探しています'), findsNothing);
      expect(find.text('もう少し待ってね'), findsOneWidget);
      expect(find.text('もう一度確かめる'), findsOneWidget);
      expect(find.byType(BattleScreen), findsNothing);
      expect(firstExperienceSteps(), ['photo_selected', 'generation_failed']);
    });

    testWidgets('呼び出しが例外で終わった時はエラーを出し、generation_failed を送る', (tester) async {
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: true,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          requestGeneration: ({required requestID}) async =>
              throw Exception('deadline-exceeded'),
          fetchGeneration: unexpectedFetch,
        ),
      );
      await pumpUntilResult(tester: tester);
      expect(find.text('生成できませんでした'), findsOneWidget);
      expect(find.text('Exception: deadline-exceeded'), findsOneWidget);
      expect(firstExperienceSteps(), ['photo_selected', 'generation_failed']);
    });

    testWidgets(
      '同じ被写体 (duplicate) の時は「もう図鑑にいます」を出し、「このモンスターで戦う」でそのモンスターを手持ちに入れてバトルに進む',
      (tester) async {
        await pumpGenerationScreen(
          tester: tester,
          startsFirstBattle: true,
          generator: fakeMonsterGenerator(
            calls: calls,
            albumPhoto: null,
            uploadError: null,
            requestGeneration: savedGeneration(
              monsterID: 'm1',
              status: GenerationStatus.duplicate,
              resultRequestID: null,
            ),
            fetchGeneration: unexpectedFetch,
          ),
        );
        await pumpUntilResult(tester: tester);
        expect(find.text('相手を探しています'), findsNothing);
        expect(find.text('もう図鑑にいます'), findsOneWidget);
        expect(
          find.text('この被写体は ロウソクン として図鑑にいます\nこのモンスターで戦えます'),
          findsOneWidget,
        );
        expect(dexStore.monsters, hasLength(1));
        // 新しく生まれていないため、生成完了のイベントは送らない
        expect(
          calls.loggedEvents.map((logged) => logged.event),
          isNot(contains(AnalyticsEvent.monsterGenerated)),
        );
        expect(firstExperienceSteps(), ['photo_selected', 'generation_failed']);

        await tester.tap(find.text('このモンスターで戦う'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(dexStore.isInParty(monsterID: 'm1'), isTrue);
        // ログインが無い時の PvP の候補は null のため、CPU トレーナーが相手になる
        expect(find.textContaining(RegExp(r'^CPU .+ があらわれた$')), findsOneWidget);
        await tester.pump(const Duration(seconds: 2));
        await tester.pump(const Duration(seconds: 1));
        expect(find.byType(BattleScreen), findsOneWidget);
        expect(find.byKey(const Key('first-battle-hint')), findsOneWidget);
        expect(firstExperienceSteps(), [
          'photo_selected',
          'generation_failed',
          'matchmaking',
          'battle_started',
        ]);
      },
    );

    testWidgets('判定待ちから「もう一度確かめる」で生まれた時は、手持ちに入れてバトルに進む', (tester) async {
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: true,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          requestGeneration: pendingGeneration,
          // 40 秒の読み直し (8 回) の間は判定待ちのまま、「もう一度確かめる」の読み直しで生まれる
          fetchGeneration: fetchesInOrder(
            fetches: [
              ...List.filled(8, pendingGeneration),
              savedGeneration(
                monsterID: 'm1',
                status: GenerationStatus.saved,
                resultRequestID: null,
              ),
            ],
          ),
        ),
      );
      await pumpUntilResult(tester: tester);
      await tester.pump(const Duration(seconds: 40));
      await tester.pump();
      expect(find.text('もう少し待ってね'), findsOneWidget);

      await tester.tap(find.text('もう一度確かめる'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(calls.fetchedRequestIDs, hasLength(9));
      expect(dexStore.isInParty(monsterID: 'm1'), isTrue);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(BattleScreen), findsOneWidget);
      expect(firstExperienceSteps(), [
        'photo_selected',
        'generation_failed',
        'matchmaking',
        'battle_started',
      ]);
    });

    testWidgets('生成を待つ間に手持ちが届いて空でなくなった時は、バトルに進まず生まれた画面を開く', (tester) async {
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: true,
        generator: fakeMonsterGenerator(
          calls: calls,
          albumPhoto: null,
          uploadError: null,
          // Firestore の手持ち (前の端末で入れた m0) が、生成の結果より先に届く
          requestGeneration: ({required requestID}) async {
            dexStore.applyServerSnapshot(
              monsters: [
                generatedWaxMonster(monsterID: 'm0'),
                generatedWaxMonster(monsterID: 'm1'),
              ],
              partyMonsterIDs: ['m0'],
              definitions: definitionsWithWax(base: sampleData.definitions),
            );
            return GenerationResult(
              requestID: requestID,
              status: GenerationStatus.saved,
              monsterID: 'm1',
              rejectionReason: null,
              personDetected: false,
            );
          },
          fetchGeneration: unexpectedFetch,
        ),
      );
      await pumpUntilResult(tester: tester);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('あたらしい なかま'), findsOneWidget);
      expect(find.byType(BattleScreen), findsNothing);
      expect(dexStore.isInParty(monsterID: 'm1'), isFalse);
      expect(firstExperienceSteps(), isNot(contains('matchmaking')));
    });

    /// [fetchProfile] だけを差し替えた、ログインが無い時の [PvpClient]。
    PvpClient pvpClientFetchingProfile({
      required Future<PlayerProfile?> Function() fetchProfile,
    }) {
      final signedOutClient = signedOutPvpClient(calls: RecordedPvpCalls());
      return PvpClient(
        battleClient: signedOutClient.battleClient,
        openContact: signedOutClient.openContact,
        fetchOpponents: signedOutClient.fetchOpponents,
        fetchDefinitions: signedOutClient.fetchDefinitions,
        reportMonster: signedOutClient.reportMonster,
        blockUser: signedOutClient.blockUser,
        fetchBattleRecord: signedOutClient.fetchBattleRecord,
        fetchProfile: fetchProfile,
        updateDisplayName: signedOutClient.updateDisplayName,
        updateIcon: signedOutClient.updateIcon,
      );
    }

    /// サーバーが m1 を保存して返す生成。
    MonsterGenerator savedM1Generator() => fakeMonsterGenerator(
      calls: calls,
      albumPhoto: null,
      uploadError: null,
      requestGeneration: savedGeneration(
        monsterID: 'm1',
        status: GenerationStatus.saved,
        resultRequestID: null,
      ),
      fetchGeneration: unexpectedFetch,
    );

    testWidgets('プロフィールは相手を決める間に並べて読み、読めたらバトルの画面に自分と CPU トレーナーの名前を渡す', (
      tester,
    ) async {
      final profileReply = Completer<PlayerProfile?>();
      var refreshedDefinitionsCount = 0;
      dexStore.connectServer(
        savePartyMonsterIDs: ({required monsterIDs}) async {},
        saveSelectedMoveIDs: ({required monsterID, required moveIDs}) async {},
        refreshDefinitions: () async => refreshedDefinitionsCount++,
      );
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: true,
        pvpClient: pvpClientFetchingProfile(
          fetchProfile: () => profileReply.future,
        ),
        generator: savedM1Generator(),
      );
      await pumpUntilResult(tester: tester);
      // プロフィールの応答を待たずに定義の読み直しが済み、両方そろうまでは相手を出さない
      expect(refreshedDefinitionsCount, 1);
      expect(find.textContaining(RegExp(r'あらわれた$')), findsNothing);

      profileReply.complete((displayName: 'ばんざい', iconPath: null));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining(RegExp(r'^CPU .+ があらわれた$')), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(seconds: 1));
      final battleScreen = tester.widget<BattleScreen>(
        find.byType(BattleScreen),
      );
      expect(battleScreen.playerProfile, (displayName: 'ばんざい', iconPath: null));
      expect(battleScreen.opponentDisplayName, startsWith('CPU '));
    });

    testWidgets('プロフィールを読めない時は札を出さずにバトルに進む', (tester) async {
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: true,
        pvpClient: pvpClientFetchingProfile(
          fetchProfile: () async => throw Exception('unavailable'),
        ),
        generator: savedM1Generator(),
      );
      await pumpUntilResult(tester: tester);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(seconds: 1));
      expect(
        tester.widget<BattleScreen>(find.byType(BattleScreen)).playerProfile,
        isNull,
      );
    });

    testWidgets('もう一度試した後に前の準備のプロフィールの失敗が届いても、読めたプロフィールをバトルの画面に渡す', (
      tester,
    ) async {
      final staleProfileReply = Completer<PlayerProfile?>();
      var fetchProfileCount = 0;
      var refreshDefinitionsCount = 0;
      dexStore.connectServer(
        savePartyMonsterIDs: ({required monsterIDs}) async {},
        saveSelectedMoveIDs: ({required monsterID, required moveIDs}) async {},
        refreshDefinitions: () async {
          refreshDefinitionsCount += 1;
          if (refreshDefinitionsCount == 1) {
            throw Exception('master-unavailable');
          }
        },
      );
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: true,
        pvpClient: pvpClientFetchingProfile(
          fetchProfile: () {
            fetchProfileCount += 1;
            return fetchProfileCount == 1
                ? staleProfileReply.future
                : Future.value((displayName: 'ばんざい', iconPath: null));
          },
        ),
        generator: savedM1Generator(),
      );
      await pumpUntilResult(tester: tester);
      await tester.tap(find.text('もう一度試す'));
      await pumpUntilResult(tester: tester);
      expect(find.textContaining(RegExp(r'^CPU .+ があらわれた$')), findsOneWidget);

      staleProfileReply.completeError(Exception('late'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(seconds: 1));
      expect(
        tester.widget<BattleScreen>(find.byType(BattleScreen)).playerProfile,
        (displayName: 'ばんざい', iconPath: null),
      );
    });

    testWidgets('相手を決められない時はプロフィールの応答を待たずに元の例外の文言をそのまま出す', (tester) async {
      final profileReply = Completer<PlayerProfile?>();
      dexStore.connectServer(
        savePartyMonsterIDs: ({required monsterIDs}) async {},
        saveSelectedMoveIDs: ({required monsterID, required moveIDs}) async {},
        refreshDefinitions: () async => throw Exception('master-unavailable'),
      );
      await pumpGenerationScreen(
        tester: tester,
        startsFirstBattle: true,
        pvpClient: pvpClientFetchingProfile(
          fetchProfile: () => profileReply.future,
        ),
        generator: savedM1Generator(),
      );
      await pumpUntilResult(tester: tester);
      expect(find.text('Exception: master-unavailable'), findsOneWidget);
      expect(find.byType(BattleScreen), findsNothing);
    });

    group('人との対戦の相手を 5 秒だけ探す (issue #386)', () {
      late AppLocalizations l10n;
      late FakePvpBattleServer server;

      setUp(() async {
        l10n = await AppLocalizations.delegate.load(const Locale('ja'));
        // 相手が先に待っていて、生まれたばかりの m1 の利用者が後から来る
        server = FakePvpBattleServer(
          host: pvpTrainerFixture(
            uid: 'opponent-uid',
            displayName: 'あいて',
            monsters: [sampleData.monsterByID(monsterID: 'sample-noton')],
          ),
          guest: pvpTrainerFixture(
            uid: 'player-uid',
            displayName: 'じぶん',
            monsters: [generatedWaxMonster(monsterID: 'm1')],
          ),
          randomSeed: 1,
          turnSeconds: 60,
        );
      });

      /// ログインしていて、[server] で人との対戦の相手を探せる利用者 (player-uid) の [PvpClient]。
      PvpClient signedInPvpClient() => fakePvpClient(
        calls: RecordedPvpCalls(),
        battleClient: server.clientOf(uid: 'player-uid'),
        fetchOpponents: () async => [],
        extraDefinitions: null,
        battleRecord: null,
        profile: (displayName: 'じぶん', iconPath: null),
        reportMonster: () async {},
        blockUser: () async {},
        updateDisplayName: ({required displayName}) async => displayName,
        updateIcon: ({required photo}) async =>
            'users/player-uid/icons/upload.png',
      );

      /// 初回の導線の生成の画面を開き、m1 が生まれて人との対戦の相手を探し始めた直後 (探し始めてから 100 ミリ秒以内) まで進める。
      Future<void> pumpUntilSearchStarted({
        required WidgetTester tester,
      }) async {
        await pumpGenerationScreen(
          tester: tester,
          startsFirstBattle: true,
          pvpClient: signedInPvpClient(),
          generator: savedM1Generator(),
        );
        // 100 回 (10 秒): 生成の結果が届くまでの見本の待ちより十分長く、探し始めない不具合でテストが止まらない上限
        for (var count = 0; count < 100 && server.joinCalls.isEmpty; count++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(server.joinCalls, hasLength(1));
      }

      testWidgets('5 秒の間に他の利用者と組み合わされたら、その利用者との対戦に進み、「あらわれた」には相手の表示名を出さない', (
        tester,
      ) async {
        await pumpUntilSearchStarted(tester: tester);
        expect(
          server.joinCalls.single.rulesVersion,
          '1.${dexStore.definitions.version}',
        );
        expect(find.text(l10n.generationSearchingOpponent), findsOneWidget);

        await tester.pump(const Duration(seconds: 2));
        expect(find.textContaining(RegExp(r'あらわれた$')), findsNothing);
        server.match();
        // 探し始めてから 3 秒後の、次の相手を探す呼び出しが対戦の ID を受け取る
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();

        expect(find.text(l10n.generationTrainerAppeared), findsOneWidget);
        expect(find.textContaining('あいて'), findsNothing);
        expect(find.textContaining(RegExp(r'^CPU .+ があらわれた$')), findsNothing);
        expect(server.leaveCalls, isEmpty);

        await tester.pump(const Duration(seconds: 2));
        await tester.pump(const Duration(seconds: 1));
        final battleScreen = tester.widget<BattleScreen>(
          find.byType(BattleScreen),
        );
        expect(battleScreen.opponentKind, BattleOpponentKind.pvp);
        expect(battleScreen.pvpSession!.opponent.uid, 'opponent-uid');
        expect(battleScreen.opponentDisplayName, 'あいて');
        expect(battleScreen.firstBattleBornMonster!.definition.id, 'm1');
        expect(
          [
            for (final monster in battleScreen.opponentParty)
              monster.definition.id,
          ],
          ['sample-noton'],
        );
        expect(find.byKey(const Key('opponent-safety-menu')), findsOneWidget);
        expect(firstExperienceSteps(), [
          'photo_selected',
          'matchmaking',
          'battle_started',
        ]);
      });

      testWidgets('5 秒の前は探し続け、5 秒組み合わされなければ探すのをやめて CPU トレーナーとの対戦に進む', (
        tester,
      ) async {
        await pumpUntilSearchStarted(tester: tester);

        // 探し始めてから 4.8〜4.9 秒
        await tester.pump(const Duration(milliseconds: 4800));
        expect(find.text(l10n.generationSearchingOpponent), findsOneWidget);
        expect(find.textContaining(RegExp(r'あらわれた$')), findsNothing);
        expect(server.leaveCalls, isEmpty);
        // 0 秒と 3 秒の 2 回探している
        expect(server.joinCalls, hasLength(2));

        // 探し始めてから 5.0〜5.1 秒
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump();
        expect(server.leaveCalls, [
          (uid: 'player-uid', searchID: server.joinCalls.first.searchID),
        ]);
        expect(find.textContaining(RegExp(r'^CPU .+ があらわれた$')), findsOneWidget);
        expect(find.text(l10n.generationTrainerAppeared), findsNothing);

        await tester.pump(const Duration(seconds: 2));
        await tester.pump(const Duration(seconds: 1));
        final battleScreen = tester.widget<BattleScreen>(
          find.byType(BattleScreen),
        );
        expect(battleScreen.opponentKind, BattleOpponentKind.cpu);
        expect(battleScreen.pvpSession, isNull);
        expect(find.byKey(const Key('opponent-safety-menu')), findsNothing);
        // やめた後は探さない
        await tester.pump(const Duration(seconds: 10));
        expect(server.joinCalls, hasLength(2));
      });

      testWidgets('探すのをやめる時に既に組み合わされていたら、その利用者との対戦に進む', (tester) async {
        await pumpUntilSearchStarted(tester: tester);
        // 3 秒の相手を探す呼び出しの後、5 秒でやめる前に組み合わされた
        await tester.pump(const Duration(seconds: 4));
        server.match();
        await tester.pump(const Duration(milliseconds: 1100));
        await tester.pump();

        expect(server.leaveCalls, hasLength(1));
        expect(find.text(l10n.generationTrainerAppeared), findsOneWidget);
        await tester.pump(const Duration(seconds: 2));
        await tester.pump(const Duration(seconds: 1));
        expect(
          tester.widget<BattleScreen>(find.byType(BattleScreen)).opponentKind,
          BattleOpponentKind.pvp,
        );
      });

      testWidgets('相手を探す呼び出しが失敗した時は、待たずに CPU トレーナーとの対戦に進む', (tester) async {
        server.joinError = StateError('通信に失敗');
        await pumpUntilSearchStarted(tester: tester);
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.textContaining(RegExp(r'^CPU .+ があらわれた$')), findsOneWidget);
        expect(find.text('Bad state: 通信に失敗'), findsNothing);
        await tester.pump(const Duration(seconds: 2));
        await tester.pump(const Duration(seconds: 1));
        expect(
          tester.widget<BattleScreen>(find.byType(BattleScreen)).opponentKind,
          BattleOpponentKind.cpu,
        );
        await tester.pump(const Duration(seconds: 10));
        expect(server.joinCalls, hasLength(1));
      });

      testWidgets('組み合わされた対戦を読めない時は、エラーをそのまま出して CPU の対戦に進めない', (tester) async {
        await pumpUntilSearchStarted(tester: tester);
        server
          ..match()
          ..deleteBattle();
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();

        expect(find.text('Bad state: 対戦を読み込めませんでした'), findsOneWidget);
        expect(find.textContaining(RegExp(r'あらわれた$')), findsNothing);
        await tester.pump(const Duration(seconds: 5));
        expect(find.byType(BattleScreen), findsNothing);
      });

      testWidgets('組み合わされた対戦を読めなかった後の「もう一度試す」は、探し直さずに同じ対戦に進む', (tester) async {
        await pumpUntilSearchStarted(tester: tester);
        server
          ..match()
          ..deleteBattle();
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();
        expect(find.text('Bad state: 対戦を読み込めませんでした'), findsOneWidget);
        final joinCountAtFailure = server.joinCalls.length;

        // 対戦を読めるようになってからやり直す
        server.match();
        await tester.tap(find.text(l10n.commonRetry));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text(l10n.generationTrainerAppeared), findsOneWidget);
        expect(server.joinCalls, hasLength(joinCountAtFailure));
        expect(server.leaveCalls, isEmpty);
        await tester.pump(const Duration(seconds: 2));
        await tester.pump(const Duration(seconds: 1));
        final battleScreen = tester.widget<BattleScreen>(
          find.byType(BattleScreen),
        );
        expect(battleScreen.opponentKind, BattleOpponentKind.pvp);
        expect(battleScreen.pvpSession!.battleID, FakePvpBattleServer.battleID);
      });

      testWidgets('探している間に図鑑の定義が新しい版に替わっても、相手に版を伝えた時の定義で対戦する', (tester) async {
        await pumpUntilSearchStarted(tester: tester);
        final searchedDefinitions = dexStore.definitions;
        expect(
          server.joinCalls.single.rulesVersion,
          '1.${searchedDefinitions.version}',
        );
        // 探している間に、新しい master の定義が図鑑に届く
        dexStore.applyServerSnapshot(
          monsters: null,
          partyMonsterIDs: null,
          definitions: MasterData(
            version: searchedDefinitions.version + 1,
            elementTypes: searchedDefinitions.elementTypes,
            typeChart: searchedDefinitions.typeChart,
            moves: searchedDefinitions.moves,
            effects: searchedDefinitions.effects,
            statGrades: searchedDefinitions.statGrades,
            elementSelection: searchedDefinitions.elementSelection,
          ),
        );
        server.match();
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        await tester.pump(const Duration(seconds: 1));

        expect(
          tester
              .widget<BattleScreen>(find.byType(BattleScreen))
              .definitions
              .version,
          searchedDefinitions.version,
        );
      });

      testWidgets('相手を決める準備の間に画面を閉じたら、準備が終わっても相手を探し始めない', (tester) async {
        final profile = Completer<PlayerProfile?>();
        final signedInClient = signedInPvpClient();
        await pumpGenerationScreen(
          tester: tester,
          startsFirstBattle: true,
          pvpClient: PvpClient(
            battleClient: signedInClient.battleClient,
            openContact: signedInClient.openContact,
            fetchOpponents: signedInClient.fetchOpponents,
            fetchDefinitions: signedInClient.fetchDefinitions,
            reportMonster: signedInClient.reportMonster,
            blockUser: signedInClient.blockUser,
            fetchBattleRecord: signedInClient.fetchBattleRecord,
            // プロフィールの読み込みを止めて、相手を決める準備を終わらせない
            fetchProfile: () => profile.future,
            updateDisplayName: signedInClient.updateDisplayName,
            updateIcon: signedInClient.updateIcon,
          ),
          generator: savedM1Generator(),
        );
        // m1 が生まれて準備に入るまで進める (生成の結果の表示までと同じ長さ)
        await pumpUntilResult(tester: tester);
        await tester.pump(const Duration(seconds: 1));
        expect(server.joinCalls, isEmpty);

        Navigator.of(tester.element(find.byType(GenerationScreen))).pop();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        profile.complete((displayName: 'じぶん', iconPath: null));
        await tester.pump();
        await tester.pump(const Duration(seconds: 10));

        expect(server.joinCalls, isEmpty);
        expect(server.leaveCalls, isEmpty);
      });

      testWidgets('探している間に画面を閉じたら、探すのをやめる', (tester) async {
        await pumpUntilSearchStarted(tester: tester);
        await tester.pump(const Duration(seconds: 1));

        Navigator.of(tester.element(find.byType(GenerationScreen))).pop();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        expect(server.leaveCalls, hasLength(1));
        await tester.pump(const Duration(seconds: 10));
        expect(server.joinCalls, hasLength(1));
        expect(find.byType(BattleScreen), findsNothing);
      });
    });
  });
}
