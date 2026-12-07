import 'dart:async';

import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:purchases_flutter/purchases_flutter.dart';
import 'package:share_plus/share_plus.dart';

import 'package:snapmon/analytics/analytics_events.dart';
import 'package:snapmon/features/capture/capture_screen.dart';
import 'package:snapmon/features/capture/monster_generator.dart';
import 'package:snapmon/features/dex/dex_store.dart';
import 'package:snapmon/l10n/l10n.dart';
import 'package:snapmon/theme/snapmon_theme.dart';

import '../../battle_recorder_fixture.dart';
import '../../card_sharer_fixture.dart';
import '../../monster_generator_fixture.dart';
import '../../pvp_client_fixture.dart';
import '../../sample_data_fixture.dart';

/// 端末のカメラの代わり。[initializeCamera] は [initializeError] があればそれを投げ、無ければ開けたことにする。
class _FakeCameraPlatform extends CameraPlatform {
  /// initializeCamera が投げるエラー。null の時は開ける。
  Object? initializeError;

  /// initializeCamera が呼ばれた回数。
  int initializeCallCount = 0;

  @override
  Future<int> createCameraWithSettings(
    CameraDescription cameraDescription,
    MediaSettings mediaSettings,
  ) async => 1;

  @override
  Stream<DeviceOrientationChangedEvent> onDeviceOrientationChanged() =>
      const Stream.empty();

  @override
  Stream<CameraInitializedEvent> onCameraInitialized(int cameraId) =>
      Stream.value(
        CameraInitializedEvent(
          cameraId,
          1920,
          1080,
          ExposureMode.auto,
          false,
          FocusMode.auto,
          false,
        ),
      );

  @override
  // 空のストリームだと CameraController が `.first` で待つ所で StateError になるため、何も流さず閉じないストリームにする
  Stream<CameraErrorEvent> onCameraError(int cameraId) =>
      StreamController<CameraErrorEvent>().stream;

  @override
  Future<void> initializeCamera(
    int cameraId, {
    ImageFormatGroup imageFormatGroup = ImageFormatGroup.unknown,
  }) async {
    initializeCallCount++;
    final error = initializeError;
    if (error != null) {
      throw error;
    }
  }

  @override
  Widget buildPreview(int cameraId) =>
      const SizedBox.expand(key: Key('fake-camera-preview'));

  @override
  Future<void> dispose(int cameraId) async {}
}

/// テストの端末の背面のカメラ。
const CameraDescription _backCamera = CameraDescription(
  name: 'back',
  lensDirection: CameraLensDirection.back,
  sensorOrientation: 90,
);

/// iOS の初回・Android・Web で権限を拒否した時のエラー (camera_avfoundation・camera_android_camerax・camera_web と同じコード)。
final CameraException _accessDenied = CameraException(
  'CameraAccessDenied',
  'The camera cannot be used or the permission to access the camera is not granted.',
);

void main() {
  late _FakeCameraPlatform cameraPlatform;
  late RecordedGenerationCalls generationCalls;
  late int listCamerasCallCount;
  late int cameraOpenedCallCount;

  setUp(() {
    cameraPlatform = _FakeCameraPlatform();
    CameraPlatform.instance = cameraPlatform;
    generationCalls = RecordedGenerationCalls();
    listCamerasCallCount = 0;
    cameraOpenedCallCount = 0;
  });

  /// 撮る画面を開く。カメラの一覧は [listCameras] が、売っている package は [ticketPackages] が、
  /// 生成チケットの残高は [generationTickets] が返す。
  Future<void> pumpCaptureScreen({
    required WidgetTester tester,
    required bool startsCameraOnOpen,
    required Future<List<CameraDescription>> Function() listCameras,
    List<Package> ticketPackages = const [],
    Stream<int> generationTickets = const Stream.empty(),
  }) async {
    final generator = fakeMonsterGenerator(
      calls: generationCalls,
      albumPhoto: null,
      uploadError: null,
      requestGeneration: ({required requestID}) =>
          throw StateError('requestGeneration は呼ばない'),
      fetchGeneration: ({required requestID}) =>
          throw StateError('fetchGeneration は呼ばない'),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: snapmonThemeData(),
        locale: const Locale('ja'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: CaptureScreen(
            startsCameraOnOpen: startsCameraOnOpen,
            onCameraOpened: () => cameraOpenedCallCount++,
            dexStore: DexStore(
              definitions: loadSampleDataFixture().definitions,
            ),
            cardSharer: fakeCardSharer(
              calls: RecordedShareCalls(),
              artImage: null,
              shareResultStatus: ShareResultStatus.success,
            ),
            monsterGenerator: MonsterGenerator(
              listCameras: () {
                listCamerasCallCount++;
                return listCameras();
              },
              openAppSettings: generator.openAppSettings,
              pickAlbumPhoto: generator.pickAlbumPhoto,
              preparePhoto: generator.preparePhoto,
              createSubjectMask: generator.createSubjectMask,
              createSquareMask: generator.createSquareMask,
              createCutoutPreview: generator.createCutoutPreview,
              createRequestID: generator.createRequestID,
              uploadPhoto: generator.uploadPhoto,
              uploadMask: generator.uploadMask,
              requestGeneration: generator.requestGeneration,
              fetchGeneration: generator.fetchGeneration,
              fetchTicketPackages: () async => ticketPackages,
              purchaseTicketPackage: generator.purchaseTicketPackage,
              syncTicketPurchases: generator.syncTicketPurchases,
              watchGenerationTickets: () => generationTickets,
              logEvent: generator.logEvent,
            ),
            onSelectScene: ({required scene}) {},
            onOpenSettings: () {},
            sampleData: loadSampleDataFixture(),
            pvpClient: signedOutPvpClient(calls: RecordedPvpCalls()),
            battleRecorder: fakeBattleRecorder(
              calls: RecordedBattleCalls(),
              startBattleRecord: () async => null,
              recordedLevels: const {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('売っている間で残高が正の時は 撮るのシーンに枚数を出す', (tester) async {
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: false,
      listCameras: () async => const [],
      ticketPackages: const [testTicketPackage],
      generationTickets: Stream.value(7),
    );
    expect(find.text('チケット 7 枚'), findsOneWidget);
  });

  testWidgets('小さい画面と大きい文字でも 残高を出して撮るのシーンがあふれない', (tester) async {
    tester.view
      ..physicalSize = const Size(320, 568)
      ..devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: false,
      listCameras: () async => const [],
      ticketPackages: const [testTicketPackage],
      generationTickets: Stream.value(7),
    );

    expect(find.text('チケット 7 枚'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('売っている間でも残高が 0 の時は 撮るのシーンに何も出さない', (tester) async {
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: false,
      listCameras: () async => const [],
      ticketPackages: const [testTicketPackage],
      generationTickets: Stream.value(0),
    );
    expect(find.textContaining('チケット'), findsNothing);
  });

  testWidgets('売っていない間は残高が正でも 撮るのシーンに何も出さない', (tester) async {
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: false,
      listCameras: () async => const [],
      ticketPackages: const [],
      generationTickets: Stream.value(7),
    );
    expect(find.textContaining('チケット'), findsNothing);
  });

  /// 送ったカメラの権限の段階 (送った順)。
  List<Object?> loggedCameraPermissionSteps() => [
    for (final logged in generationCalls.loggedEvents)
      if (logged.event == AnalyticsEvent.cameraPermission)
        logged.parameters?['step'],
  ];

  /// アプリが裏に回って戻る (OS の設定から戻った時・iOS の権限のダイアログを閉じた時)。
  Future<void> goToBackgroundAndReturn({required WidgetTester tester}) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
  }

  testWidgets('開いただけではカメラを求めず、「カメラを使う」を押した時にカメラを開く', (tester) async {
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: false,
      listCameras: () async => const [_backCamera],
    );
    expect(listCamerasCallCount, 0);
    expect(cameraPlatform.initializeCallCount, 0);
    expect(find.byKey(const Key('capture-use-camera')), findsOneWidget);

    // 求める前にアプリが裏に回って戻っても、カメラを求めない
    await goToBackgroundAndReturn(tester: tester);
    expect(listCamerasCallCount, 0);
    expect(cameraPlatform.initializeCallCount, 0);

    await tester.tap(find.byKey(const Key('capture-use-camera')));
    await tester.pumpAndSettle();
    expect(listCamerasCallCount, 1);
    expect(cameraPlatform.initializeCallCount, 1);
    expect(find.byKey(const Key('fake-camera-preview')), findsOneWidget);
    expect(find.byKey(const Key('capture-use-camera')), findsNothing);
    expect(cameraOpenedCallCount, 1);
    expect(loggedCameraPermissionSteps(), ['requested', 'granted']);
  });

  // Web の映像 (camera_web の platform view の video) は拡大の変形で枠に合わせると枠の外に出たため (#453)、
  // 映像は変形で拡大せず、枠を覆う大きさで置く
  testWidgets('開いたカメラの映像は、変形で拡大せずに枠を覆う大きさで置く', (tester) async {
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: true,
      listCameras: () async => const [_backCamera],
    );

    final preview = find.byKey(const Key('fake-camera-preview'));
    final viewfinder = find
        .ancestor(of: preview, matching: find.byType(ClipRRect))
        .first;
    final previewSize = tester.getSize(preview);
    final finderSize = tester.getSize(viewfinder);
    expect(previewSize.width, greaterThanOrEqualTo(finderSize.width));
    expect(previewSize.height, greaterThanOrEqualTo(finderSize.height));
    // 覆うのに要る最小の大きさで、縦か横のどちらかは枠とぴったり合う
    expect(
      previewSize.width == finderSize.width ||
          previewSize.height == finderSize.height,
      isTrue,
    );
    // 撮れる範囲 (縦持ちで高さ / 幅が 1920 / 1080) の形を保つ
    expect(
      previewSize.height / previewSize.width,
      moreOrLessEquals(1920 / 1080),
    );
    // 映像は枠の真ん中に置く
    expect(tester.getCenter(preview), tester.getCenter(viewfinder));
  });

  group('viewfinderPreviewSize', () {
    // 1920 x 1080 のカメラ。iOS・Android はセンサーの向き (横長) の幅 / 高さ、Web は video の幅 / 高さ
    const landscapeCameraAspectRatio = 1920 / 1080;

    test('iOS・Android の横長の枠は、幅を合わせて縦長の映像の上下を切る', () {
      final size = viewfinderPreviewSize(
        frameSize: const Size(568, 363),
        cameraAspectRatio: landscapeCameraAspectRatio,
        isWeb: false,
      );
      expect(size.width, 568);
      expect(size.height, moreOrLessEquals(1009.7777777777777));
    });

    test('iOS・Android の映像より細長い枠は、高さを合わせて映像の左右を切る', () {
      final size = viewfinderPreviewSize(
        frameSize: const Size(100, 400),
        cameraAspectRatio: landscapeCameraAspectRatio,
        isWeb: false,
      );
      expect(size.width, moreOrLessEquals(225));
      expect(size.height, 400);
    });

    test('Web の横長の映像を映像より細長い枠に出す時は、高さを合わせて横長のまま左右を切る', () {
      final size = viewfinderPreviewSize(
        frameSize: const Size(568, 363),
        cameraAspectRatio: landscapeCameraAspectRatio,
        isWeb: true,
      );
      expect(size.width, moreOrLessEquals(645.3333333333334));
      expect(size.height, 363);
    });

    test('Web の横長の映像を映像より横長の枠に出す時は、幅を合わせて上下を切る', () {
      final size = viewfinderPreviewSize(
        frameSize: const Size(800, 300),
        cameraAspectRatio: landscapeCameraAspectRatio,
        isWeb: true,
      );
      expect(size.width, 800);
      expect(size.height, moreOrLessEquals(450));
    });

    test('Web の縦長の映像 (スマートフォンのブラウザ) は、縦長のまま枠を覆う', () {
      final size = viewfinderPreviewSize(
        frameSize: const Size(568, 363),
        cameraAspectRatio: 1080 / 1920,
        isWeb: true,
      );
      expect(size.width, 568);
      expect(size.height, moreOrLessEquals(1009.7777777777777));
    });

    test('枠と映像の形が同じ時は、枠と同じ大きさにする', () {
      final size = viewfinderPreviewSize(
        frameSize: const Size(1920, 1080),
        cameraAspectRatio: landscapeCameraAspectRatio,
        isWeb: true,
      );
      expect(size.width, moreOrLessEquals(1920));
      expect(size.height, moreOrLessEquals(1080));
    });
  });

  testWidgets('開いていない時に撮るボタンを押すと、撮らずにカメラを求める', (tester) async {
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: false,
      listCameras: () async => const [_backCamera],
    );
    await tester.tap(find.byTooltip('撮る'));
    await tester.pumpAndSettle();
    expect(cameraPlatform.initializeCallCount, 1);
    expect(find.byKey(const Key('fake-camera-preview')), findsOneWidget);
    expect(generationCalls.uploadedRequestIDs, isEmpty);
  });

  testWidgets('一度カメラを開けた後 (startsCameraOnOpen) は、開いた時に押すのを待たずにカメラを開く', (
    tester,
  ) async {
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: true,
      listCameras: () async => const [_backCamera],
    );
    expect(listCamerasCallCount, 1);
    expect(cameraPlatform.initializeCallCount, 1);
    expect(find.byKey(const Key('fake-camera-preview')), findsOneWidget);
    // 押して求めていないため、許可・拒否は送らない
    expect(loggedCameraPermissionSteps(), isEmpty);
  });

  testWidgets('権限を拒否すると生の例外ではなく設定を開く・もう一度試すを出し、設定で許可して戻ると開き直す', (tester) async {
    cameraPlatform.initializeError = _accessDenied;
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: false,
      listCameras: () async => const [_backCamera],
    );
    await tester.tap(find.byKey(const Key('capture-use-camera')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('capture-camera-permission-denied')),
      findsOneWidget,
    );
    expect(find.text('設定でカメラを許可してください'), findsOneWidget);
    expect(find.textContaining('CameraAccessDenied'), findsNothing);
    expect(find.textContaining('CameraException'), findsNothing);
    expect(cameraOpenedCallCount, 0);

    await tester.tap(find.text('設定を開く'));
    await tester.pumpAndSettle();
    expect(generationCalls.openAppSettingsCallCount, 1);

    // 設定で許可して戻る
    cameraPlatform.initializeError = null;
    await goToBackgroundAndReturn(tester: tester);
    expect(cameraPlatform.initializeCallCount, 2);
    expect(find.byKey(const Key('fake-camera-preview')), findsOneWidget);
    expect(
      find.byKey(const Key('capture-camera-permission-denied')),
      findsNothing,
    );
    expect(cameraOpenedCallCount, 1);
    expect(loggedCameraPermissionSteps(), [
      'requested',
      'denied',
      'open_settings',
      'granted',
    ]);
  });

  testWidgets('ファインダーが低い (横向き) 時も、拒否の後は下の札を出さず「もう一度試す」を押せる', (tester) async {
    tester.view.physicalSize = const Size(844, 390);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    cameraPlatform.initializeError = _accessDenied;
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: false,
      listCameras: () async => const [_backCamera],
    );
    expect(find.text('被写体を枠に入れる'), findsOneWidget);
    await tester.tap(find.byKey(const Key('capture-use-camera')));
    await tester.pumpAndSettle();
    expect(find.text('被写体を枠に入れる'), findsNothing);

    cameraPlatform.initializeError = null;
    await tester.tap(find.text('もう一度試す'));
    await tester.pumpAndSettle();
    expect(cameraPlatform.initializeCallCount, 2);
    expect(find.byKey(const Key('fake-camera-preview')), findsOneWidget);
  });

  testWidgets('拒否した後に「もう一度試す」を押すと、カメラを求め直す', (tester) async {
    cameraPlatform.initializeError = CameraException(
      'CameraAccessDeniedWithoutPrompt',
      'User has previously denied the camera access request.',
    );
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: false,
      listCameras: () async => const [_backCamera],
    );
    await tester.tap(find.byKey(const Key('capture-use-camera')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('capture-camera-permission-denied')),
      findsOneWidget,
    );

    cameraPlatform.initializeError = null;
    await tester.tap(find.text('もう一度試す'));
    await tester.pumpAndSettle();
    expect(cameraPlatform.initializeCallCount, 2);
    expect(find.byKey(const Key('fake-camera-preview')), findsOneWidget);
    expect(loggedCameraPermissionSteps(), [
      'requested',
      'denied',
      'requested',
      'granted',
    ]);
  });

  testWidgets('カメラの一覧で権限を拒否された時 (Web) も、設定を開く・もう一度試すを出す', (tester) async {
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: false,
      listCameras: () => Future.error(_accessDenied),
    );
    await tester.tap(find.byKey(const Key('capture-use-camera')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('capture-camera-permission-denied')),
      findsOneWidget,
    );
    expect(find.text('もう一度試す'), findsOneWidget);
    expect(find.textContaining('CameraAccessDenied'), findsNothing);
  });

  testWidgets('本人が設定で直せるとは限らないエラー (制限) は、今までどおり生の文言を出す', (tester) async {
    cameraPlatform.initializeError = CameraException(
      'CameraAccessRestricted',
      'Camera access is restricted.',
    );
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: false,
      listCameras: () async => const [_backCamera],
    );
    await tester.tap(find.byKey(const Key('capture-use-camera')));
    await tester.pumpAndSettle();
    expect(find.textContaining('CameraAccessRestricted'), findsOneWidget);
    expect(
      find.byKey(const Key('capture-camera-permission-denied')),
      findsNothing,
    );
    expect(loggedCameraPermissionSteps(), ['requested']);
  });

  testWidgets('権限を拒否した後は、設定を開かずに裏に回って戻っても求め直さない', (tester) async {
    cameraPlatform.initializeError = _accessDenied;
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: false,
      listCameras: () async => const [_backCamera],
    );
    await tester.tap(find.byKey(const Key('capture-use-camera')));
    await tester.pumpAndSettle();
    await goToBackgroundAndReturn(tester: tester);
    expect(cameraPlatform.initializeCallCount, 1);
    expect(
      find.byKey(const Key('capture-camera-permission-denied')),
      findsOneWidget,
    );
  });

  testWidgets('開いたカメラは裏に回る間に離し、戻ると開き直す', (tester) async {
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: false,
      listCameras: () async => const [_backCamera],
    );
    await tester.tap(find.byKey(const Key('capture-use-camera')));
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(find.byKey(const Key('fake-camera-preview')), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(cameraPlatform.initializeCallCount, 2);
    expect(find.byKey(const Key('fake-camera-preview')), findsOneWidget);
  });

  testWidgets('権限のダイアログの間 (inactive) も試みを止めず、その答えを出す', (tester) async {
    final listCamerasResult = Completer<List<CameraDescription>>();
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: false,
      listCameras: () => listCamerasResult.future,
    );
    await tester.tap(find.byKey(const Key('capture-use-camera')));
    await tester.pump();
    // 開いている途中の連打では求め直さない
    await tester.tap(find.byTooltip('撮る'));
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(listCamerasCallCount, 1);

    listCamerasResult.completeError(_accessDenied);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('capture-camera-permission-denied')),
      findsOneWidget,
    );
    expect(loggedCameraPermissionSteps(), ['requested', 'denied']);
  });

  testWidgets('権限のダイアログの間 (inactive) に許可された時は、カメラを持たずに前に戻った時に開き直す', (
    tester,
  ) async {
    final listCamerasResult = Completer<List<CameraDescription>>();
    var listCamerasAttemptCount = 0;
    await pumpCaptureScreen(
      tester: tester,
      startsCameraOnOpen: false,
      listCameras: () {
        listCamerasAttemptCount++;
        return listCamerasAttemptCount == 1
            ? listCamerasResult.future
            : Future.value(const [_backCamera]);
      },
    );
    await tester.tap(find.byKey(const Key('capture-use-camera')));
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    listCamerasResult.complete(const [_backCamera]);
    await tester.pump();
    await tester.pump();
    expect(cameraPlatform.initializeCallCount, 1);
    expect(find.byKey(const Key('fake-camera-preview')), findsNothing);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(cameraPlatform.initializeCallCount, 2);
    expect(find.byKey(const Key('fake-camera-preview')), findsOneWidget);
    expect(loggedCameraPermissionSteps(), ['requested', 'granted']);
  });
}
