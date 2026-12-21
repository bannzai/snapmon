import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../common_ui/scene_route.dart';

import 'package:flutter/services.dart';

import '../../analytics/analytics_events.dart';
import '../../domain/master/master_data.dart';
import '../../l10n/l10n.dart';
import '../../sample/sample_data.dart';
import '../../theme/snapmon_colors.dart';
import '../../theme/snapmon_radii.dart';
import '../../theme/snapmon_text_styles.dart';
import '../../common_ui/square_icon_button.dart';
import '../battle/battle_recorder.dart';
import '../battle/battle_screen.dart';
import '../dex/dex_store.dart';
import '../dex/owned_monster.dart';
import '../opponent/pvp_battle_start.dart';
import '../opponent/pvp_client.dart';
import '../opponent/pvp_match_search.dart';
import '../opponent/random_cpu_battle.dart';
import '../result/result_screen.dart';
import '../share/card_sharer.dart';
import 'first_battle.dart';
import 'monster_generator.dart';
import 'square_crop_editor.dart';
import 'subject_mask.dart';
import 'ticket_purchase_sheet.dart';

/// 生成の直後に図鑑の反映を待つ時間。Firestore のスナップショットは保存から 1 秒前後で届くため、通信が遅い時の余裕を見た値。
const Duration _monsterArrivalTimeout = Duration(seconds: 30);

/// 初回の導線で「○○ があらわれた」を出してからバトルの画面を開くまでの時間。
/// 相手の名前 (表示名は 12 文字まで) を読み切れ、待たされたと感じない長さにした。
const Duration _opponentRevealDuration = Duration(milliseconds: 1500);

/// 初回の導線で、生まれたモンスターの相手として人との対戦の相手を探す長さ。issue #386 が決めた値
/// (生まれてから 5 秒だけ人を探し、組み合わされなければ CPU と対戦する)。
const Duration firstBattlePvpSearchDuration = Duration(seconds: 5);

/// 生成が途中の状態 (processing・pending_judge) で返った後に、結果を取り直し続ける長さ。
/// owner の指定 (https://github.com/bannzai/snapmon/issues/218)。これを過ぎても終わらない時は「もう少し待ってね」を出す。
/// 取り直した回数で数えるため、実際の経過は取り直しの通信の時間の分だけこれより長くなる。
const Duration _pollingDuration = Duration(seconds: 40);

/// 途中の状態の結果を取り直す間隔。取り直しは Functions の呼び出しではなく生成のレコード 1 件の Firestore の読み取り
/// ([MonsterGenerator.fetchGeneration]) で、40 秒の間に 8 回の読み取りに収まる。サーバーの段階は数秒〜数十秒で進むため、
/// 終わってから画面に出るまでの遅れが 5 秒以内なら待たされたと感じにくい。
const Duration _pollingInterval = Duration(seconds: 5);

/// 直前の setState の表示が画面に出るまで待つ。Web の `compute` は別の isolate を使わず同じスレッドで動くため、
/// ボタンを押した直後に重い画像の処理を始めると、押した後の待ちの表示が描かれないまま画面が止まる (#302)。
/// フレームを描き終えた後もマイクロタスクのうちはブラウザが画面に出さないため、タイマーで 1 回イベントループに戻す。
Future<void> _waitUntilPainted() async {
  await SchedulerBinding.instance.endOfFrame;
  await Future<void>.delayed(Duration.zero);
}

/// 写真 1 枚から生成する画面。写真を整えて送り、段階ごとの待ち時間を出し、結果に応じて生まれた画面を開くか、
/// 判定待ち・生成しなかった理由・エラーを出す。生まれた画面を閉じたら、その画面の [ResultScreenAction] を返して閉じる。
///
/// 送る前に被写体の範囲を決める。[letsUserChooseSubjectRange] なら、どの環境でも正方形の枠で範囲を決める画面を出す。
/// OS の切り出し ([MonsterGenerator.createSubjectMask]) が被写体を見つけた時だけ、その画面に被写体だけを切り抜く切り替えを足し、
/// 入れた時は切り抜いた絵で作る (自動では切り抜かず、切り抜きは任意。#345)。
/// [letsUserChooseSubjectRange] でなければ、操作を挟まず OS の切り出しのマスクで、それも無ければマスク無し (写真全体) で送る。
///
/// 初回の導線 ([startsFirstBattle]) では、生成を待つ間は「相手を探しています」を出し、生まれたら手持ちに入れて相手を決め、
/// 「○○ があらわれた」の後にバトルの画面を開く。相手は、[firstBattlePvpSearchDuration] の間に同じ時に相手を探している
/// 他の利用者と組み合わされたらその利用者、組み合わされなければ CPU の相手にする (issue #386)。
/// バトルの画面を閉じたら、図鑑を見る時は [ResultScreenAction.openDex]、
/// それ以外 (手持ちを増やす) は null を返して閉じる。「もう一回対戦する」で閉じた時は、終えた対戦と同じ種類の相手
/// (人との対戦の後は相手を探し直し、CPU との対戦の後は別の CPU の相手) との対戦を続けて開き、
/// それを閉じた時に同じ規則で閉じる。生まれなかった時は初回でない時と同じ理由の表示に戻る。
class GenerationScreen extends StatefulWidget {
  /// 生成の画面を作る。
  const GenerationScreen({
    super.key,
    required this.sourcePhoto,
    required this.photoSource,
    required this.letsUserChooseSubjectRange,
    required this.monsterGenerator,
    required this.dexStore,
    required this.cardSharer,
    required this.startsFirstBattle,
    required this.sampleData,
    required this.pvpClient,
    required this.battleRecorder,
  });

  /// 初回の導線 (生まれたらそのまま戦う) にするか。呼び出し元が写真を選んだ時点の手持ちが空か ([DexStore.party]) で決める。
  /// 生まれた時に手持ちが空でなくなっていた (Firestore の手持ちが後から届いた) 時は、初回でない時と同じく生まれた画面を開く。
  final bool startsFirstBattle;

  /// 見本データ (初回のバトルの CPU トレーナー)。
  final SampleData sampleData;

  /// 初回のバトルの前の定義の読み直しに渡す。
  final PvpClient pvpClient;

  /// 初回のバトルの記録と計測。
  final BattleRecorder battleRecorder;

  /// 撮った・選んだ写真の中身。
  final Uint8List sourcePhoto;

  /// 写真がどこから来たか。
  final GenerationPhotoSource photoSource;

  /// 被写体の範囲を利用者に決めてもらうか (正方形の枠で範囲を決め、OS の切り出しが被写体を見つけた時は被写体だけを切り抜くことも選べる)。
  /// false なら操作を挟まず、OS の切り出しのマスクか、それも無ければマスク無し (写真全体) で送る
  /// (開発者メニューの見本の写真は、操作を挟まずに生成まで通すため false にする)。
  final bool letsUserChooseSubjectRange;

  /// 生成の呼び出しと計測。
  final MonsterGenerator monsterGenerator;

  /// 図鑑と手持ち。
  final DexStore dexStore;

  /// 生まれた画面からの図鑑のカードの共有に使う関数の組。
  final CardSharer cardSharer;

  @override
  State<GenerationScreen> createState() => _GenerationScreenState();
}

/// 生成の画面の状態。
enum _GenerationPhase {
  /// 写真を整えている・被写体を探している・送っている・サーバーが処理している・途中の状態の結果を取り直している。
  inProgress,

  /// 正方形の枠で範囲を決めてもらっている。OS の切り出しが被写体を見つけた時は、被写体だけを切り抜くかもここで選ぶ。
  choosingRange,

  /// 結果を [_pollingDuration] の間取り直しても、サーバーが判定を待っている (pending_judge) か、まだ処理している。
  waiting,

  /// 写真から生成しなかった・生成に失敗した。
  notGenerated,

  /// 呼び出しが例外で終わった。
  error,

  /// 初回の導線で、写真の被写体のモンスターがもう図鑑にいた (同じ被写体・同じ写真の撮り直し)。
  alreadyInDex,

  /// 初回の導線で、対戦相手が決まった (「○○ があらわれた」)。
  opponentFound,
}

class _GenerationScreenState extends State<GenerationScreen> {
  /// 写真 1 枚に 1 つの要求 ID。送り直し・読み直しにも同じ ID を使う ([MonsterGenerator.createRequestID])。
  late final String _requestID = widget.monsterGenerator.createRequestID();

  Uint8List? _preparedPhoto;

  /// 決めたマスクの出どころ。決まるまでは null (もう一度試す時に、範囲を決め直させないための目印)。
  GenerationMaskSource? _maskSource;

  /// 送るマスク。[GenerationMaskSource.none] の時は null。
  Uint8List? _mask;

  /// マスクで切り出した絵のプレビュー。マスクが無い時は null (写真をそのまま出す)。
  Uint8List? _cutoutPreview;

  /// OS の切り出しが見つけた被写体のマスクと、それで切り出した絵のプレビュー。範囲を決める画面
  /// ([_GenerationPhase.choosingRange]) の被写体だけを切り抜く切り替えに使い、切り抜いた絵で作る時に [_mask]・[_cutoutPreview] に移す。
  /// 見つけていない時は null (切り替えを出さない)。
  ({Uint8List mask, Uint8List cutoutPreview})? _subjectCutout;

  /// 範囲を決める画面で、被写体だけを切り抜く切り替えを入れているか。
  /// 初めは false (#345。owner「ユーザー任意に選ばせよう。背景をそのまま入れたい人もいると思う」。自動では切り抜かない #242 とも揃う)。
  bool _usesSubjectCutout = false;

  /// 範囲を決めている写真の画素の大きさ ([_GenerationPhase.choosingRange] の間だけ使う)。
  ({int width, int height})? _photoSize;

  /// 範囲を決める画面の今の枠。範囲を決める画面を出す前は null。
  SquareCrop? _crop;

  /// OS の切り出しが失敗した時のエラー。範囲を決める画面に出す。
  Object? _subjectMaskError;

  /// 写真とマスクを送り終えたか。
  bool _isUploaded = false;

  /// 購入画面を出す処理の途中か (package の取得中と購入画面を出している間)。
  bool _isOfferingTicketPurchase = false;
  GenerationStage? _completedStage;
  _GenerationPhase _phase = _GenerationPhase.inProgress;
  GenerationResult? _result;
  Object? _error;

  /// 画面を開いた時の [GenerationScreen.startsFirstBattle]。呼び出し元は手持ちの有無から決めて渡し、経路が作り直されると
  /// 手持ちに入れた後の値で渡し直されるため、開いた時の値で固定する。
  late final bool _startsFirstBattle = widget.startsFirstBattle;

  /// 初回の導線で、写真の被写体のモンスターがもう図鑑にいた時のそのモンスター ([_GenerationPhase.alreadyInDex])。
  OwnedMonster? _alreadyInDexMonster;

  /// 初回の導線で戦うと決めたモンスター。決まるまでは null (例外の後の「もう一度試す」を、生成ではなく対戦の準備のやり直しにする目印)。
  OwnedMonster? _firstBattleMonster;

  /// 初回の導線の CPU の対戦相手。決まるまでは null。人との対戦の相手と組み合わされた時 ([_firstPvpBattleScreen]) は使わない。
  FirstBattleOpponent? _firstBattleOpponent;

  /// 初回の導線で他の利用者と組み合わされた対戦の ID と、相手を探した時に版を伝えた定義。探す前と、組み合わされなかった時は null。
  ({String battleID, MasterData definitions})? _firstPvpMatch;

  /// 初回の導線で他の利用者と組み合わされた時の、その対戦の画面。組み合わされなかった時 (CPU と対戦する) は null。
  BattleScreen? _firstPvpBattleScreen;

  /// 初回の導線で人との対戦の相手を探している操作。探す前は null。画面を閉じた時に探すのをやめるため State に持つ。
  PvpMatchSearch? _firstBattlePvpSearch;

  /// 初回のバトルの画面に出す自分のアイコンと表示名。読む前・ログインが無い時・読めなかった時は null で、バトルの画面に出さない。
  PlayerProfile? _playerProfile;

  /// 最新の初回のバトルの準備の番号。「もう一度試す」の前の準備のプロフィールが後から届いても反映しないために照合する。
  int _latestFirstBattlePreparationNumber = 0;

  /// 初回のバトルの画面を開いたか (「○○ があらわれた」の演出の終わりで 1 回だけ開くため)。
  bool _hasOpenedFirstBattle = false;

  /// 「○○ があらわれた」を出してからバトルの画面を開くまでの待ち。演出の進捗バーは ListView の中にあり、
  /// 端末の文字が大きいと画面外で作られず終わりを知らせないため、バトルを開くきっかけは State に持つ。
  Timer? _openFirstBattleTimer;

  /// 途中の状態の結果を取り直すまでの待ち。画面を閉じた時に止めるため State に持つ。
  Timer? _pollingTimer;

  /// 閉じてよいかの確認 ([_confirmClose]) を出しているか。結果が届いた時に、出したままの確認を閉じるため State に持つ。
  bool _isConfirmingClose = false;

  /// この要求で新しく生まれたことを計測のイベント `monster_generated` で送ったか。図鑑の反映を待てなかった後の
  /// 「もう一度試す」で、同じ要求 ID の saved をもう一度受け取っても二重に送らないため State に持つ。
  bool _hasLoggedMonsterGenerated = false;

  /// 写真を送り始めてから、サーバーの結果が届くまでの間か。この間に画面だけを閉じても、送る処理とサーバーの生成は続き、
  /// 生まれたら図鑑に入る。送り終える前にアプリを終えた時と、送信や受け付けに失敗した時は生まれない。
  bool get _isWaitingForResult =>
      _phase == _GenerationPhase.inProgress &&
      _maskSource != null &&
      switch (_result?.status) {
        null ||
        GenerationStatus.processing ||
        GenerationStatus.pendingJudge => true,
        GenerationStatus.saved ||
        GenerationStatus.duplicate ||
        GenerationStatus.rejected ||
        GenerationStatus.failed => false,
      };

  @override
  void dispose() {
    _openFirstBattleTimer?.cancel();
    _pollingTimer?.cancel();
    // 探している途中で閉じた時に探すのをやめる。結果は _searchFirstBattlePvpMatch が受け取るため、ここでは捨てる
    _firstBattlePvpSearch?.stop().ignore();
    super.dispose();
  }

  /// 初回のバトルの乱数の seed (相手の選び方とバトルの展開)。値の範囲は DeterministicRandom の状態 (32 bit) に合わせた。
  /// Web (JavaScript) ではシフトが 32 bit に切り詰められ `1 << 32` が 0 になるため、上限は整数リテラルで書く
  final int _firstBattleRandomSeed = math.Random().nextInt(0x100000000);

  @override
  void initState() {
    super.initState();
    if (_startsFirstBattle) {
      _logFirstExperience(step: FirstExperienceStep.photoSelected);
    }
    // 画面に入る前に setState を呼ばないため、最初のフレームの後に始める
    WidgetsBinding.instance.addPostFrameCallback((_) => _generate());
  }

  /// 初回の導線の段階 [step] を送る。計測の失敗は画面の進み方に影響させない。
  void _logFirstExperience({required FirstExperienceStep step}) => unawaited(
    widget.monsterGenerator
        .logEvent(
          event: AnalyticsEvent.firstExperience,
          parameters: {'step': step.stepName},
        )
        .catchError((Object _) {}),
  );

  /// 済んでいない手順 (写真を整える・範囲を決める・送る) から生成を進める。もう一度試す時も同じ要求 ID で呼び直す。
  /// 範囲を決めてもらう時は [_GenerationPhase.choosingRange] にして止まり、決まったら [_confirmCrop] か、
  /// 被写体だけを切り抜くと選んでいれば [_useSubjectCutout] から呼び直される。
  Future<void> _generate() async {
    setState(() {
      _phase = _GenerationPhase.inProgress;
      _error = null;
    });
    try {
      final preparedPhoto =
          _preparedPhoto ??
          await widget.monsterGenerator.preparePhoto(
            sourceBytes: widget.sourcePhoto,
          );
      if (!mounted) {
        return;
      }
      setState(() => _preparedPhoto = preparedPhoto);
      if (_maskSource == null && !await _decideMask(photo: preparedPhoto)) {
        return;
      }
      if (!mounted) {
        return;
      }
      if (!_isUploaded) {
        await widget.monsterGenerator.uploadPhoto(
          requestID: _requestID,
          photo: preparedPhoto,
        );
        if (_mask case final mask?) {
          await widget.monsterGenerator.uploadMask(
            requestID: _requestID,
            mask: mask,
          );
        }
        _isUploaded = true;
      }
      await _handleResult(
        result: await widget.monsterGenerator.requestGeneration(
          requestID: _requestID,
          maskSource: _maskSource!,
          onCompletedStage: ({required completedStage}) {
            if (mounted) {
              setState(() => _completedStage = completedStage);
            }
          },
        ),
      );
    } catch (error) {
      if (mounted) {
        _logFirstExperienceFailureIfNeeded();
        setState(() {
          _phase = _GenerationPhase.error;
          _error = error;
          // サーバーが写真を見つけられなかった (受け付けを断られた写真を消した) 時は、次に試す時に置き直す
          if (error is GenerationPhotoMissingException ||
              error is GenerationDailyLimitException) {
            _isUploaded = false;
          }
        });
        _dismissCloseConfirmation();
        if (error is GenerationDailyLimitException) {
          unawaited(_offerTicketPurchaseAndRetry());
        }
      }
    }
  }

  /// エラーの表示の「もう一度試す」から生成をやり直す。やり直しは写真を整える・被写体を切り出すといった重い画像の処理から
  /// 始まることがあるため、待ちの表示を描いてから [_generate] を呼ぶ (#312)。
  Future<void> _retryGeneration() async {
    setState(() {
      _phase = _GenerationPhase.inProgress;
      _error = null;
    });
    await _waitUntilPainted();
    if (!mounted) {
      return;
    }
    await _generate();
  }

  /// 上限に当たった時に、売っていれば購入画面を出し、利用者が続けると決めたら同じ写真で生成をやり直す。
  /// 売っていない間は何もしない (上限のエラーの表示のまま)。
  Future<void> _offerTicketPurchaseAndRetry() async {
    // package の取得中に「もう一度試す」でまた上限に当たっても、購入画面を重ねない
    if (_isOfferingTicketPurchase) {
      return;
    }
    _isOfferingTicketPurchase = true;
    final bool continuesGeneration;
    try {
      continuesGeneration = await offerTicketPurchase(
        context: context,
        monsterGenerator: widget.monsterGenerator,
        isDailyLimitShown: () =>
            _phase == _GenerationPhase.error &&
            _error is GenerationDailyLimitException,
      );
    } finally {
      _isOfferingTicketPurchase = false;
    }
    if (continuesGeneration && mounted) {
      await _generate();
    }
  }

  /// OS の切り出しで [photo] のマスクを決める。決まった (範囲を決めてもらわない設定で、被写体が見つかった・マスク無しにした) 時は true、
  /// 範囲を決めてもらう画面にした時は false を返す。
  Future<bool> _decideMask({required Uint8List photo}) async {
    // 範囲を決めた後の失敗 (crop のマスクを作れなかった) からもう一度試す時は、OS の切り出しをやり直さず決めた枠のまま範囲を決める画面に戻す
    if (_crop != null) {
      setState(() => _phase = _GenerationPhase.choosingRange);
      return false;
    }
    Uint8List? subjectMask;
    Object? subjectMaskError;
    try {
      subjectMask = await widget.monsterGenerator.createSubjectMask(
        photo: photo,
      );
    } on PlatformException catch (error) {
      subjectMaskError = error;
    } on MissingPluginException catch (error) {
      subjectMaskError = error;
    }
    if (subjectMask case final foundSubjectMask?) {
      final cutoutPreview = await widget.monsterGenerator.createCutoutPreview(
        photo: photo,
        mask: foundSubjectMask,
      );
      if (!mounted) {
        return false;
      }
      if (!widget.letsUserChooseSubjectRange) {
        setState(() {
          _maskSource = GenerationMaskSource.iosSubject;
          _mask = foundSubjectMask;
          _cutoutPreview = cutoutPreview;
        });
        return true;
      }
      setState(
        () => _subjectCutout = (
          mask: foundSubjectMask,
          cutoutPreview: cutoutPreview,
        ),
      );
      _startChoosingRange(photo: photo, subjectMaskError: null);
      return false;
    }
    if (!widget.letsUserChooseSubjectRange) {
      if (mounted) {
        setState(() => _maskSource = GenerationMaskSource.none);
      }
      return true;
    }
    if (mounted) {
      _startChoosingRange(photo: photo, subjectMaskError: subjectMaskError);
    }
    return false;
  }

  /// [photo] の上で正方形の枠で範囲を決めてもらう画面にする。[subjectMaskError] (OS の切り出しが失敗した時のエラー) があれば画面に出す。
  /// [photo] が読めない形式なら [FormatException] を投げる。
  void _startChoosingRange({
    required Uint8List photo,
    required Object? subjectMaskError,
  }) {
    final photoSize = photoPixelSize(photo: photo);
    setState(() {
      _photoSize = photoSize;
      _crop = initialSquareCrop(
        photoWidth: photoSize.width,
        photoHeight: photoSize.height,
      );
      _subjectMaskError = subjectMaskError;
      _phase = _GenerationPhase.choosingRange;
    });
  }

  /// OS の切り出しで切り抜いた絵 ([_subjectCutout]) で生成を続ける。
  Future<void> _useSubjectCutout() {
    final subjectCutout = _subjectCutout!;
    setState(() {
      _maskSource = GenerationMaskSource.iosSubject;
      _mask = subjectCutout.mask;
      _cutoutPreview = subjectCutout.cutoutPreview;
    });
    return _generate();
  }

  /// 決めた枠 ([_crop]) をマスクにして、生成を続ける。
  Future<void> _confirmCrop() async {
    final photo = _preparedPhoto!;
    setState(() => _phase = _GenerationPhase.inProgress);
    try {
      await _waitUntilPainted();
      final mask = await widget.monsterGenerator.createSquareMask(
        photo: photo,
        crop: _crop!,
      );
      final cutoutPreview = await widget.monsterGenerator.createCutoutPreview(
        photo: photo,
        mask: mask,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _maskSource = GenerationMaskSource.crop;
        _mask = mask;
        _cutoutPreview = cutoutPreview;
      });
    } catch (error) {
      if (mounted) {
        _logFirstExperienceFailureIfNeeded();
        setState(() {
          _phase = _GenerationPhase.error;
          _error = error;
        });
      }
      return;
    }
    await _generate();
  }

  /// 初回の導線で、戦うモンスターが決まる前に生成が終わらなかった時に `generation_failed` を送る。
  void _logFirstExperienceFailureIfNeeded() {
    if (_startsFirstBattle && _firstBattleMonster == null) {
      _logFirstExperience(step: FirstExperienceStep.generationFailed);
    }
  }

  /// 初回の導線で [monster] を手持ちに入れ、対戦相手を決めて「○○ があらわれた」を出す。
  /// 例外の後の「もう一度試す」もここからやり直す (生成は済んでいるため呼び直さない)。
  Future<void> _prepareFirstBattle({required OwnedMonster monster}) async {
    _latestFirstBattlePreparationNumber += 1;
    setState(() {
      _firstBattleMonster = monster;
      _phase = _GenerationPhase.inProgress;
      _error = null;
    });
    try {
      await widget.dexStore.addToParty(monsterID: monster.definition.id);
      // 手持ちの保存が済んでから相手を決める (CPU トレーナーの手持ちのレベルは手持ちに入れた後の平均に合わせるため)
      if (!widget.dexStore.isInParty(monsterID: monster.definition.id)) {
        throw StateError('${monster.definition.name} を手持ちに入れられませんでした');
      }
      // 相手を決める間に並べて読む。レコードの .wait は例外を ParallelWaitError に包み、画面に出す文言が変わるため、
      // 元の例外をそのまま投げる Future.wait を使う。eagerError: 札にだけ使うプロフィールの応答を待たずにエラーを出すため
      await Future.wait<void>([
        _loadPlayerProfile(
          preparationNumber: _latestFirstBattlePreparationNumber,
        ),
        prepareFirstBattleOpponent(
          dexStore: widget.dexStore,
          pvpClient: widget.pvpClient,
          sampleData: widget.sampleData,
          randomSeed: _firstBattleRandomSeed,
        ).then((opponent) => _firstBattleOpponent = opponent),
      ], eagerError: true);
      // 準備の間に画面を閉じた時は、相手を探し始めない (閉じた画面は、組み合わされた対戦を開けないため)
      if (!mounted) {
        return;
      }
      // 同じ版の master の利用者と組み合わせるため、相手を決める準備 (定義の読み直し) の後に探す。
      // 組み合わされた対戦は探した時の定義と一緒に持ち続け、この後の読み込みが失敗した時の「もう一度試す」でも同じ対戦を開く
      // (探し直すと、相手が入っている対戦を置いていくことになるため)
      _firstPvpMatch ??= await _searchFirstBattlePvpMatch();
      if (!mounted) {
        return;
      }
      final pvpMatch = _firstPvpMatch;
      _firstPvpBattleScreen = pvpMatch == null
          ? null
          : await preparePvpBattleScreen(
              battleID: pvpMatch.battleID,
              definitions: pvpMatch.definitions,
              dexStore: widget.dexStore,
              pvpClient: widget.pvpClient,
              battleRecorder: widget.battleRecorder,
              cardSharer: widget.cardSharer,
              firstBattleBornMonster: monster,
              firstBattleMonsterIsNewlyBorn:
                  monster.definition.id != _alreadyInDexMonster?.definition.id,
            );
      if (!mounted) {
        return;
      }
      _logFirstExperience(step: FirstExperienceStep.matchmaking);
      setState(() => _phase = _GenerationPhase.opponentFound);
      _openFirstBattleTimer?.cancel();
      _openFirstBattleTimer = Timer(_opponentRevealDuration, _openFirstBattle);
    } catch (error) {
      if (mounted) {
        setState(() {
          _phase = _GenerationPhase.error;
          _error = error;
        });
      }
    }
  }

  /// 初回のバトルの相手として、人との対戦の相手を [firstBattlePvpSearchDuration] の間だけ探し、組み合わされた対戦の ID と、
  /// 相手に版を伝えた定義 (対戦でもこの定義を使う。探している間に図鑑の定義が替わっても、伝えた版で計算するため) を返す。
  /// 組み合わされなかった時・ログインが無い時 (DEBUG ビルドでログインを飛ばした時)・探す呼び出しが失敗した時は null を返す
  /// (CPU と対戦する。人を探すのは見つかれば人と戦わせるためで、探せないことで初回のバトルを止めない)。
  Future<({String battleID, MasterData definitions})?>
  _searchFirstBattlePvpMatch() async {
    if (widget.pvpClient.battleClient.signedInUID() == null) {
      return null;
    }
    final definitions = widget.dexStore.definitions;
    final search = PvpMatchSearch(
      client: widget.pvpClient.battleClient,
      rulesVersion: pvpMatchRulesVersion(definitions: definitions),
    )..start();
    _firstBattlePvpSearch = search;
    final searchLimitTimer = Timer(
      firstBattlePvpSearchDuration,
      () => search.stop().ignore(),
    );
    try {
      return switch (await search.matchedBattleID) {
        null => null,
        final battleID => (battleID: battleID, definitions: definitions),
      };
    } catch (error) {
      debugPrint('人との対戦の相手を探せませんでした: $error');
      return null;
    } finally {
      searchLimitTimer.cancel();
    }
  }

  /// 自分のプロフィールを読んで [_playerProfile] に置く。バトルの画面の札にだけ使うため、読めない時は例外を投げずに null を置く
  /// (バトルは止めない)。[preparationNumber] が最新の準備でなくなった後に届いた結果は置かない。
  Future<void> _loadPlayerProfile({required int preparationNumber}) async {
    PlayerProfile? playerProfile;
    try {
      playerProfile = await widget.pvpClient.fetchProfile();
    } catch (error) {
      debugPrint('プロフィールを読めませんでした: $error');
    }
    if (preparationNumber == _latestFirstBattlePreparationNumber) {
      _playerProfile = playerProfile;
    }
  }

  /// 決まった相手との初回のバトルの画面を開き、閉じたらこの画面も閉じる (「もう一回対戦する」の対戦を続けた時は、その後に閉じる)。
  Future<void> _openFirstBattle() async {
    final opponent = _firstBattleOpponent;
    final monster = _firstBattleMonster;
    // 演出の終わりまでに閉じられた (閉じている途中の) 画面からはバトルを開かない
    if (_hasOpenedFirstBattle ||
        opponent == null ||
        monster == null ||
        !mounted ||
        !(ModalRoute.of(context)?.isCurrent ?? false)) {
      return;
    }
    _hasOpenedFirstBattle = true;
    _logFirstExperience(step: FirstExperienceStep.battleStarted);
    final dexStore = widget.dexStore;
    // 経路が作り直されると builder が呼び直されるため、決着の後にレベルが上がった手持ちを渡し直さないよう、開く時の手持ちで固定する
    final playerParty = List.of(dexStore.party);
    final navigator = Navigator.of(context);
    final pvpBattleScreen = _firstPvpBattleScreen;
    var battleRoute = sceneRoute<BattleScreenAction>(
      builder: (context) =>
          pvpBattleScreen ??
          BattleScreen(
            playerParty: playerParty,
            opponentParty: opponent.cpuOpponent.opponentParty,
            opponentKind: BattleOpponentKind.cpu,
            pvpSession: null,
            opponentSafetyMenuBuilder: null,
            definitions: opponent.definitions,
            randomSeed: _firstBattleRandomSeed,
            battleRecorder: widget.battleRecorder,
            onPlayerLevelsChanged: dexStore.updateLevels,
            cardSharer: widget.cardSharer,
            firstBattleBornMonster: monster,
            firstBattleMonsterIsNewlyBorn:
                monster.definition.id != _alreadyInDexMonster?.definition.id,
            playerProfile: _playerProfile,
            opponentDisplayName: opponent.cpuOpponent.opponentName,
          ),
    );
    var action = await navigator.push(battleRoute);
    // 「もう一回対戦する」は終えた対戦と同じ種類の相手と戦う (人との対戦の後は相手を探し直す)
    var matchesPlayerNext = pvpBattleScreen != null;
    // 2 戦目からは初回の導線の計測 (first_experience) を送らない (2 戦目の対戦の画面は firstBattleBornMonster を null にする)
    while (action == BattleScreenAction.rematch) {
      // 準備の間に前の相手の「○○ があらわれた」を出したままにすると、選び直す次の相手と食い違うため、相手を探す表示に戻す
      if (mounted) {
        setState(() => _phase = _GenerationPhase.inProgress);
      }
      final BattleScreen battleScreen;
      try {
        final preparedBattleScreen = matchesPlayerNext
            ? await prepareMatchedBattleScreen(
                navigator: navigator,
                dexStore: dexStore,
                pvpClient: widget.pvpClient,
                sampleData: widget.sampleData,
                battleRecorder: widget.battleRecorder,
                cardSharer: widget.cardSharer,
                playerProfile: _playerProfile,
              )
            : await prepareRandomCpuBattleScreen(
                dexStore: dexStore,
                pvpClient: widget.pvpClient,
                sampleData: widget.sampleData,
                battleRecorder: widget.battleRecorder,
                cardSharer: widget.cardSharer,
                playerProfile: _playerProfile,
              );
        // 人との対戦の待つ画面を「やめる」で閉じた
        if (preparedBattleScreen == null) {
          break;
        }
        battleScreen = preparedBattleScreen;
      } catch (error) {
        // 定義を読み直せない時はエラーをそのまま出し、この画面を閉じる (撮る画面に戻り、対戦のシーンから挑み直せる)
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(error.toString())));
        }
        break;
      }
      // 前のバトルの画面が閉じる演出を終えて破棄されるまで待つ。待たずに開くと、新しいバトルの画面が BGM を流した後に
      // 前の画面の破棄がホームの BGM に戻し、2 戦目でホームの BGM が流れるため
      await battleRoute.completed;
      // 最初のバトルを開く時と同じく、準備を待つ間に閉じられた (閉じる演出の途中の) 画面からはバトルを開かない
      if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) {
        return;
      }
      battleRoute = sceneRoute<BattleScreenAction>(
        builder: (context) => battleScreen,
      );
      action = await navigator.push(battleRoute);
      matchesPlayerNext = battleScreen.pvpSession != null;
    }
    // 再戦の準備の間に閉じられた (閉じる演出の途中の) 画面からもう一度 pop すると、下の画面まで閉じてしまうため、前面にある時だけ閉じる
    if (mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
      Navigator.of(context).pop(
        action == BattleScreenAction.openDex
            ? ResultScreenAction.openDex
            : null,
      );
    }
  }

  /// 人が写っている写真から生まれた時の注意 (モンスターの画像は対戦で他の人にも見える・他人が写る時は同意を得る) を出し、閉じるまで待つ。
  /// 人が写る写真は拒否せず注意で許容する (documents/DIRECTION.md「決めたこと」2026-11-07 の #198 の行)。
  Future<void> _showPersonNotice() => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(context.l10n.generationPersonNoticeTitle),
      content: Text(context.l10n.generationPersonNoticeMessage),
      actions: [
        FilledButton(
          key: const Key('person-notice-close'),
          onPressed: () => Navigator.of(context).pop(),
          child: Text(context.l10n.commonClose),
        ),
      ],
    ),
  );

  /// モンスターを作っている途中であることと、閉じても生まれたら図鑑に入ることを伝え、「閉じる」が選ばれたらこの画面を閉じる。
  /// 「待つ」・確認の外を押した時・戻る操作・[_dismissCloseConfirmation] では、この画面に残る。
  Future<void> _confirmClose() async {
    _isConfirmingClose = true;
    if (await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                title: Text(context.l10n.generationCloseConfirmationTitle),
                content: Text(context.l10n.generationCloseConfirmationMessage),
                actions: [
                  TextButton(
                    key: const Key('close-confirmation-close'),
                    onPressed: () => Navigator.of(context).pop(true),
                    child: Text(context.l10n.commonClose),
                  ),
                  FilledButton(
                    key: const Key('close-confirmation-wait'),
                    // テーマの幅いっぱいの最小の幅を外し、「閉じる」の隣に並べる
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(96, 48),
                    ),
                    onPressed: () => Navigator.of(context).pop(false),
                    child: Text(context.l10n.generationCloseConfirmationWait),
                  ),
                ],
              ),
            ) ==
            true &&
        mounted) {
      Navigator.of(context).pop();
    }
    _isConfirmingClose = false;
  }

  /// 出している閉じてよいかの確認 ([_confirmClose]) を閉じて、この画面に残る。出していない時は何もしない。
  /// 確認を残したまま結果に進むと、この画面が前面に無いため最初のバトルを開けず ([_openFirstBattle])、確認の文も事実と食い違う。
  void _dismissCloseConfirmation() {
    if (_isConfirmingClose) {
      _isConfirmingClose = false;
      // showDialog は root の Navigator に確認を出すため
      Navigator.of(context, rootNavigator: true).pop(false);
    }
  }

  /// 判定待ちの生成の結果を読み直す。まだ途中の状態なら、もう一度 [_pollingDuration] の間取り直す。
  Future<void> _fetchAgain() async {
    setState(() {
      _phase = _GenerationPhase.inProgress;
      _error = null;
    });
    try {
      await _handleResult(
        // 同じ写真の別の要求の結果を使い回した時は、送った ID のレコードは無く、使い回し先の ID のレコードを読む
        result: await widget.monsterGenerator.fetchGeneration(
          requestID: _result?.requestID ?? _requestID,
        ),
      );
    } catch (error) {
      if (mounted) {
        _logFirstExperienceFailureIfNeeded();
        setState(() {
          _phase = _GenerationPhase.error;
          _error = error;
        });
        _dismissCloseConfirmation();
      }
    }
  }

  /// 途中の状態 ([_result]) を受け取った後、処理中の表示のまま [_pollingInterval] ごとに結果を取り直し、終了状態になったら
  /// [_handleResult] に渡す。[_pollingDuration] の間に終わらなければ「もう少し待ってね」([_GenerationPhase.waiting]) にする。
  /// 取り直しの例外はそのまま投げる (呼び出し元がエラーの表示にする)。画面を閉じたら取り直しをやめる。
  Future<void> _pollUntilFinished() async {
    setState(() => _phase = _GenerationPhase.inProgress);
    for (
      var pollingCount = 0;
      pollingCount < _pollingDuration.inSeconds ~/ _pollingInterval.inSeconds;
      pollingCount++
    ) {
      await _waitPollingInterval();
      if (!mounted) {
        return;
      }
      // 同じ写真の別の要求の結果を使い回した時は、送った ID のレコードは無く、使い回し先の ID のレコードを読む
      final polledResult = await widget.monsterGenerator.fetchGeneration(
        requestID: _result?.requestID ?? _requestID,
      );
      // 取り直しの最中に閉じても、届いた終了状態は _handleResult に渡す (閉じた後に生まれた分を数えるため。issue #475)
      if (polledResult.status != GenerationStatus.processing &&
          polledResult.status != GenerationStatus.pendingJudge) {
        await _handleResult(result: polledResult);
        return;
      }
      if (!mounted) {
        return;
      }
      setState(() => _result = polledResult);
    }
    _logFirstExperienceFailureIfNeeded();
    setState(() => _phase = _GenerationPhase.waiting);
    _dismissCloseConfirmation();
  }

  /// [_pollingInterval] だけ待つ。画面を閉じて [_pollingTimer] を止めた時は完了しない (呼び出し元の取り直しはそこで止まる)。
  Future<void> _waitPollingInterval() {
    final completer = Completer<void>();
    _pollingTimer = Timer(_pollingInterval, completer.complete);
    return completer.future;
  }

  /// [result] に応じて、生まれた画面を開くか、判定待ち・生成しなかった理由を出す。
  /// 初回の導線では、新しく生まれたらそのまま初回のバトルの準備に進み、もう図鑑にいた時はそのことと戦う操作を出す。
  /// 新しく生まれた時は、画面を閉じた後に届いた時と図鑑の反映を待てなかった時も含めて `monster_generated` を 1 回送る
  /// (判定基準の生成数を、画面の表示の都合で落とさないため。issue #475)。画面を閉じた後に届いた時は表示を変えない。
  Future<void> _handleResult({required GenerationResult result}) async {
    // 同じ写真の別の要求の結果を使い回した時は、送った要求 ID と違う ID が返る (functions/src/generation/pipeline.ts)。
    // その時と同じ被写体 (duplicate) の時は、新しく生まれず図鑑にいるモンスターを開く
    final isNewlyBorn =
        result.status == GenerationStatus.saved &&
        result.requestID == _requestID;
    if (isNewlyBorn) {
      _logMonsterGeneratedOnce();
    }
    if (!mounted) {
      return;
    }
    setState(() => _result = result);
    if (!_isWaitingForResult) {
      _dismissCloseConfirmation();
    }
    switch (result.status) {
      case GenerationStatus.saved || GenerationStatus.duplicate:
        final monster = await widget.dexStore.waitForMonster(
          monsterID: result.monsterID!,
          timeout: _monsterArrivalTimeout,
        );
        if (!mounted) {
          return;
        }
        // duplicate で開くのは前に生まれたモンスターで、今回の写真の画像は他の人に見えないため注意は出さない
        if (result.status == GenerationStatus.saved && result.personDetected) {
          await _showPersonNotice();
        }
        if (!mounted) {
          return;
        }
        final dexStore = widget.dexStore;
        if (_startsFirstBattle &&
            dexStore.party.isEmpty &&
            dexStore.hasPartyVacancy) {
          if (isNewlyBorn) {
            await _prepareFirstBattle(monster: monster);
          } else {
            _logFirstExperience(step: FirstExperienceStep.generationFailed);
            setState(() {
              _alreadyInDexMonster = monster;
              _phase = _GenerationPhase.alreadyInDex;
            });
          }
          return;
        }
        final action = await Navigator.of(context).push(
          sceneRoute<ResultScreenAction>(
            builder: (context) => ResultScreen(
              monster: monster,
              dexStore: widget.dexStore,
              origin: isNewlyBorn
                  ? ResultScreenOrigin.newlyBorn
                  : ResultScreenOrigin.alreadyInDex,
              cardSharer: widget.cardSharer,
            ),
          ),
        );
        if (mounted) {
          Navigator.of(context).pop(action);
        }
      case GenerationStatus.processing || GenerationStatus.pendingJudge:
        await _pollUntilFinished();
      case GenerationStatus.rejected || GenerationStatus.failed:
        _logFirstExperienceFailureIfNeeded();
        setState(() => _phase = _GenerationPhase.notGenerated);
    }
  }

  /// 判定基準の生成数のイベント `monster_generated` を、写真の出どころを付けて送る。この画面で送った後は送らない。
  /// 送り終わりを待たず、計測の失敗は捨てる (生まれた画面の表示に影響させないため)。
  void _logMonsterGeneratedOnce() {
    if (_hasLoggedMonsterGenerated) {
      return;
    }
    _hasLoggedMonsterGenerated = true;
    unawaited(
      widget.monsterGenerator
          .logEvent(
            event: AnalyticsEvent.monsterGenerated,
            parameters: {'source': widget.photoSource.name},
          )
          .catchError((Object _) {}),
    );
  }

  @override
  Widget build(BuildContext context) => PopScope<ResultScreenAction>(
    // canPop は描き直すまで前の値のままで、送り始めた直後・結果が届いた直後の閉じる操作に間に合わないため、
    // 閉じてよいかはいつも onPopInvokedWithResult で決める
    canPop: false,
    onPopInvokedWithResult: (didPop, _) {
      if (didPop) {
        return;
      }
      if (_isWaitingForResult) {
        unawaited(_confirmClose());
      } else {
        Navigator.of(context).pop();
      }
    },
    child: Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
          children: [
            Row(
              children: [
                SquareIconButton(
                  icon: Icons.close,
                  tooltip: context.l10n.commonClose,
                  // Android の戻る操作と同じく、結果を待っている間は PopScope が確認に回す
                  onPressed: () => Navigator.of(context).maybePop(),
                  size: 44,
                ),
              ],
            ),
            const SizedBox(height: 16),
            if (_phase == _GenerationPhase.choosingRange && !_usesSubjectCutout)
              SquareCropEditor(
                photo: _preparedPhoto!,
                photoWidth: _photoSize!.width,
                photoHeight: _photoSize!.height,
                crop: _crop!,
                onCropChanged: ({required crop}) =>
                    setState(() => _crop = crop),
              )
            else
              Center(
                child: SizedBox.square(
                  dimension: 200,
                  child: ClipRRect(
                    borderRadius: SnapmonRadii.card,
                    // 被写体だけを切り抜くと選んでいる間は、送る前でも切り抜いた絵を見せる
                    child: switch (_phase == _GenerationPhase.choosingRange
                        ? _subjectCutout!.cutoutPreview
                        : _cutoutPreview) {
                      // 切り出した絵は形を崩さず、透明な背景を地の色で見せる
                      final cutoutPreview? => ColoredBox(
                        key: const Key('cutout-preview'),
                        color: SnapmonColors.artBackground,
                        child: Image.memory(
                          cutoutPreview,
                          fit: BoxFit.contain,
                          gaplessPlayback: true,
                          errorBuilder: (context, error, stackTrace) =>
                              const SizedBox.shrink(),
                        ),
                      ),
                      null => Image.memory(
                        _preparedPhoto ?? widget.sourcePhoto,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                        // 整える前の写真が読めない形式 (HEIC 等) でも、画面は壊さず枠だけを出す
                        errorBuilder: (context, error, stackTrace) =>
                            const ColoredBox(
                              color: SnapmonColors.surfaceRaised,
                            ),
                      ),
                    },
                  ),
                ),
              ),
            const SizedBox(height: 28),
            ..._buildPhaseContent(l10n: context.l10n),
          ],
        ),
      ),
    ),
  );

  List<Widget> _buildPhaseContent({required AppLocalizations l10n}) =>
      switch (_phase) {
        // 初回の導線は生成を待つ間も相手を探している見せ方にし、生成の段階は小さく添える
        _GenerationPhase.inProgress when _startsFirstBattle => [
          Text(
            l10n.generationSearchingOpponent,
            textAlign: TextAlign.center,
            style: SnapmonTextStyles.hero,
          ),
          const SizedBox(height: 12),
          Text(
            _firstBattleMonster == null
                ? _inProgressText(l10n: l10n)
                : l10n.generationBattleWith(
                    _firstBattleMonster!.definition.name,
                  ),
            key: const Key('matchmaking-stage'),
            textAlign: TextAlign.center,
            style: SnapmonTextStyles.body,
          ),
          const SizedBox(height: 24),
          const Center(child: CircularProgressIndicator()),
        ],
        _GenerationPhase.inProgress => [
          Text(
            _inProgressText(l10n: l10n),
            textAlign: TextAlign.center,
            style: SnapmonTextStyles.hero,
          ),
          const SizedBox(height: 24),
          const Center(child: CircularProgressIndicator()),
        ],
        _GenerationPhase.choosingRange => [
          Text(
            l10n.generationChooseRangeTitle,
            textAlign: TextAlign.center,
            style: SnapmonTextStyles.hero,
          ),
          const SizedBox(height: 12),
          Text(
            _usesSubjectCutout
                ? l10n.generationSubjectCutoutMessage
                : l10n.generationChooseRangeMessage,
            textAlign: TextAlign.center,
            style: SnapmonTextStyles.body,
          ),
          if (_subjectCutout != null) ...[
            const SizedBox(height: 12),
            SwitchListTile(
              key: const Key('subject-cutout-switch'),
              title: Text(l10n.generationCutOutSubjectOnly),
              value: _usesSubjectCutout,
              onChanged: (usesSubjectCutout) =>
                  setState(() => _usesSubjectCutout = usesSubjectCutout),
            ),
          ],
          if (_subjectMaskError != null) ...[
            const SizedBox(height: 12),
            Text(
              '${l10n.generationAutoCutoutUnavailable}\n$_subjectMaskError',
              textAlign: TextAlign.center,
              style: SnapmonTextStyles.small,
            ),
          ],
          const SizedBox(height: 28),
          FilledButton(
            onPressed: _usesSubjectCutout ? _useSubjectCutout : _confirmCrop,
            child: Text(
              _usesSubjectCutout
                  ? l10n.generationCreateWithCutout
                  : l10n.generationCreateWithRange,
            ),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(l10n.generationRetake),
          ),
        ],
        _GenerationPhase.opponentFound => [
          Text(
            // 人との対戦の相手の表示名は、通報・ブロックのできるバトルの画面にだけ出す (ストアの UGC 要件)
            _firstPvpBattleScreen == null
                ? l10n.generationOpponentAppeared(
                    _firstBattleOpponent!.cpuOpponent.opponentName,
                  )
                : l10n.generationTrainerAppeared,
            textAlign: TextAlign.center,
            style: SnapmonTextStyles.hero,
          ),
          const SizedBox(height: 12),
          Text(
            l10n.generationLetsBattleWith(_firstBattleMonster!.definition.name),
            textAlign: TextAlign.center,
            style: SnapmonTextStyles.body,
          ),
          const SizedBox(height: 24),
          // バトルの画面を開くまでの待ち (_openFirstBattleTimer) を見せる。繰り返すアニメーションにしない
          TweenAnimationBuilder<double>(
            tween: Tween(begin: 0, end: 1),
            duration: _opponentRevealDuration,
            builder: (context, value, _) => ClipRRect(
              borderRadius: SnapmonRadii.tag,
              child: LinearProgressIndicator(
                value: value,
                minHeight: 6,
                color: SnapmonColors.accent,
                backgroundColor: SnapmonColors.surface,
              ),
            ),
          ),
        ],
        _GenerationPhase.alreadyInDex => [
          Text(
            l10n.generationAlreadyInDexTitle,
            textAlign: TextAlign.center,
            style: SnapmonTextStyles.hero,
          ),
          const SizedBox(height: 12),
          Text(
            l10n.generationAlreadyInDexMessage(
              _alreadyInDexMonster!.definition.name,
            ),
            textAlign: TextAlign.center,
            style: SnapmonTextStyles.body,
          ),
          const SizedBox(height: 28),
          FilledButton(
            onPressed: () =>
                _prepareFirstBattle(monster: _alreadyInDexMonster!),
            child: Text(l10n.generationBattleWithThisMonster),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(l10n.generationRetake),
          ),
        ],
        _GenerationPhase.waiting => [
          Text(
            l10n.generationWaitingTitle,
            textAlign: TextAlign.center,
            style: SnapmonTextStyles.hero,
          ),
          const SizedBox(height: 12),
          Text(
            l10n.generationWaitingMessage,
            textAlign: TextAlign.center,
            style: SnapmonTextStyles.body,
          ),
          const SizedBox(height: 28),
          FilledButton(
            onPressed: _fetchAgain,
            child: Text(l10n.generationCheckAgain),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(l10n.generationSeeLater),
          ),
        ],
        _GenerationPhase.notGenerated => [
          Text(
            l10n.generationNotBornTitle,
            textAlign: TextAlign.center,
            style: SnapmonTextStyles.hero,
          ),
          const SizedBox(height: 12),
          Text(
            _notGeneratedText(l10n: l10n, result: _result!),
            textAlign: TextAlign.center,
            style: SnapmonTextStyles.body,
          ),
          const SizedBox(height: 28),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(l10n.generationRetake),
          ),
        ],
        _GenerationPhase.error => [
          Text(
            _firstBattleMonster == null
                ? l10n.generationFailedTitle
                : l10n.generationBattlePreparationFailedTitle,
            textAlign: TextAlign.center,
            style: SnapmonTextStyles.hero,
          ),
          const SizedBox(height: 12),
          Text(
            _error.toString(),
            textAlign: TextAlign.center,
            style: SnapmonTextStyles.body.copyWith(
              color: SnapmonColors.hitPointsLoss,
            ),
          ),
          const SizedBox(height: 28),
          FilledButton(
            onPressed: _firstBattleMonster == null
                ? _retryGeneration
                : () => _prepareFirstBattle(monster: _firstBattleMonster!),
            child: Text(l10n.commonRetry),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(l10n.commonBack),
          ),
        ],
      };

  /// 進めている手順の文言。サーバーの段階は最後に済んだ段階 ([_completedStage]) の次の手順を出す。
  String _inProgressText({required AppLocalizations l10n}) {
    if (_preparedPhoto == null) {
      return l10n.generationStagePreparingPhoto;
    }
    if (_maskSource == null) {
      return _crop == null
          ? l10n.generationStageFindingSubject
          : l10n.generationStageCroppingRange;
    }
    if (!_isUploaded) {
      return l10n.generationStageUploadingPhoto;
    }
    return switch (_completedStage) {
      null || GenerationStage.uploaded => l10n.generationStageCheckingPhoto,
      GenerationStage.safesearch => l10n.generationStageCuttingOut,
      GenerationStage.cutout => l10n.generationStageWritingName,
      GenerationStage.claude ||
      GenerationStage.classify ||
      GenerationStage.dedupe => l10n.generationStageDecidingElements,
      GenerationStage.judge ||
      GenerationStage.saved => l10n.generationStageBeingBorn,
    };
  }

  /// 生成しなかった・失敗した [result] の理由の文言。
  static String _notGeneratedText({
    required AppLocalizations l10n,
    required GenerationResult result,
  }) => switch (result.rejectionReason) {
    GenerationRejectionReason.explicitContent =>
      l10n.generationRejectedExplicitContent,
    GenerationRejectionReason.faceDetected ||
    GenerationRejectionReason.personDetected => l10n.generationRejectedPerson,
    GenerationRejectionReason.inappropriateText ||
    GenerationRejectionReason.refused => l10n.generationRejectedRefused,
    null => l10n.generationFailedMessage,
  };
}
