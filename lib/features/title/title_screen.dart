import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../common_ui/scene_route.dart';
import '../../analytics/analytics_events.dart';
import '../../app_display_name.dart';
import '../../audio/game_audio.dart';
import '../../l10n/l10n.dart';
import '../../theme/snapmon_colors.dart';
import '../../theme/snapmon_radii.dart';
import '../../theme/snapmon_text_styles.dart';
import '../battle/battle_recorder.dart';
import '../capture/generation_screen.dart';
import '../capture/monster_generator.dart';
import '../capture/photo_preparation.dart';
import '../dex/dex_store.dart';
import '../home/home_shell.dart';
import '../opponent/pvp_client.dart';
import '../result/result_screen.dart';
import '../session/session_screen.dart';
import '../session/session_store.dart';
import '../settings/account_store.dart';
import '../settings/settings_screen.dart';
import '../share/card_sharer.dart';
import '../../sample/sample_data.dart';
import '../../common_ui/square_icon_button.dart';

/// 対象年齢の下限。アプリ内で年齢は確認せず、タイトルの表示と利用規約 (docs/Terms.md) とストアの年齢区分で示す
/// (DIRECTION.md「決めたこと」2026-10-23 の年齢の確認の行)。
const int minimumAge = 13;

/// タイトル画面のボタン (計測の `title_action` の `action`)。
enum TitleAction {
  /// 写真から選んではじめる。
  album,

  /// カメラで撮ってはじめる。
  camera,

  /// つづきから (図鑑 N)。
  continueFromDex,
}

/// 起動後の最初の画面 (モックの documents/design/mock-2026-10-23/Title.dc.html)。世界観を 1 枚で見せ、
/// 写真から選ぶかカメラで撮るかで体験を始める。図鑑に 1 体以上いれば「つづきから」でホームの画面に入る。
///
/// ログインが済んでいない時は、ボタンを押してからホームの画面・生成に進む前にログインを済ませる。画面を開いた時に裏でログインを始め、
/// 失敗はボタンを押した時に「つながりませんでした」と再試行で出す。
class TitleScreen extends StatefulWidget {
  /// タイトル画面を作る。
  const TitleScreen({
    super.key,
    required this.sampleData,
    required this.dexStore,
    required this.sessionStore,
    required this.monsterGenerator,
    required this.pvpClient,
    required this.cardSharer,
    required this.openURL,
    required this.isDeveloperMenuEnabled,
    required this.accountStore,
    required this.logEvent,
    required this.onEnterHome,
    required this.battleRecorder,
  });

  /// 写真から選んで始めた初回のバトル (手持ちが空の時) の記録と計測。設定画面 (開発者メニュー) にも渡す。
  final BattleRecorder battleRecorder;

  /// 見本データ (初回のバトルの CPU トレーナーと、設定画面に渡す)。
  final SampleData sampleData;

  /// 図鑑と手持ち (「つづきから」の表示と数)。
  final DexStore dexStore;

  /// 非同期 PvP の相手の取得・通報・ブロック・戦績・表示名 (初回のバトルの前の定義の読み直しと、設定画面に渡す)。
  final PvpClient pvpClient;

  /// 設定画面のアカウントの連携と削除。写真を選ばなくても、機種変更した人がデータを引き継げるようにタイトルから設定を開く。
  final AccountStore accountStore;

  /// ログインの状態。
  final SessionStore sessionStore;

  /// 撮る・選ぶ・生成の呼び出しと計測。
  final MonsterGenerator monsterGenerator;

  /// 生まれた画面からの図鑑のカードの共有に使う関数の組。
  final CardSharer cardSharer;

  /// 利用規約・プライバシーポリシーを開く。
  final OpenURL openURL;

  /// ログインの失敗の画面に「ログインせずに進む (DEBUG)」を出すか ([SessionScreen.isDebugSkipEnabled])。
  final bool isDeveloperMenuEnabled;

  /// Analytics にイベントを送る ([logAnalyticsEvent] と同じ形)。
  final Future<void> Function({
    required AnalyticsEvent event,
    required Map<String, Object>? parameters,
  })
  logEvent;

  /// ホームの画面を [scene] から開く。[startsCamera] は撮る画面を開いた時に押すのを待たずにカメラを開くか
  /// (「カメラで撮ってはじめる」を押した時だけ true)。
  final void Function({required HomeScene scene, required bool startsCamera})
  onEnterHome;

  @override
  State<TitleScreen> createState() => _TitleScreenState();
}

class _TitleScreenState extends State<TitleScreen> {
  /// カメラのある端末か。分かるまでと Web は false (「カメラで撮ってはじめる」を出さない)。
  bool _hasCamera = false;

  /// ボタンの処理 (写真を選ぶ・ログイン・生成) の途中か。途中の二重押しを受け付けない。
  bool _isBusy = false;

  /// ログイン (計測の収集の開始) より前に起きたイベント。初回起動ではタイトルの表示とボタンの操作がログインより前に
  /// 起きるため、その場で送ると収集が始まっていなくて落ちる。ログインが済んだ時に順に送る (ログインに至らなければ送らない。
  /// 計測はログインと同時に始めるため)。
  final List<({AnalyticsEvent event, Map<String, Object>? parameters})>
  _eventsBeforeSession = [];

  /// 直前に見たログインの状態。ログインを終えてタイトルに留まった (タイトルから開いた設定でアカウントを削除した) 時を
  /// 見分け、タイトルを開き直したのと同じに `title_shown` を数えるため。
  // late の初期化は最初に読んだ時 (状態が変わった後のリスナーの中) になるため、initState で今の状態を入れる
  bool _couldEnterApp = false;

  @override
  void initState() {
    super.initState();
    _couldEnterApp = widget.sessionStore.canEnterApp;
    widget.sessionStore.addListener(_onSessionChanged);
    unawaited(_detectCamera());
    unawaited(
      GameAudioScope.read(
        context,
      ).playBackgroundMusic(music: BackgroundMusic.home),
    );
    // ログインの状態を変えるため、親の ListenableBuilder が build の途中にならない最初のフレームの後に始める
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_startSessionInBackground());
      unawaited(_logEvent(event: AnalyticsEvent.titleShown, parameters: null));
    });
  }

  @override
  void dispose() {
    widget.sessionStore.removeListener(_onSessionChanged);
    super.dispose();
  }

  /// イベントを送る。ログインが済んでいなければ [_eventsBeforeSession] に溜める。計測の失敗はタイトルの表示・体験の開始に影響させない。
  Future<void> _logEvent({
    required AnalyticsEvent event,
    required Map<String, Object>? parameters,
  }) async {
    if (!widget.sessionStore.canEnterApp) {
      _eventsBeforeSession.add((event: event, parameters: parameters));
      return;
    }
    try {
      await widget.logEvent(event: event, parameters: parameters);
    } catch (_) {
      // 計測の失敗は無視する
    }
  }

  /// ログインを終えた時は次のログインまで `title_shown` を溜めて裏のログインを始め直し、ログインが済んだ時は溜めたイベントを順に送る。
  void _onSessionChanged() {
    final canEnterApp = widget.sessionStore.canEnterApp;
    final couldEnterApp = _couldEnterApp;
    _couldEnterApp = canEnterApp;
    if (couldEnterApp && !canEnterApp) {
      _eventsBeforeSession.add((
        event: AnalyticsEvent.titleShown,
        parameters: null,
      ));
      // タイトルの設定からアカウントを消した時はこの画面が作り直されず initState が走らないため、ここで始め直す。
      // 最初のフレームの後にするのは、開発者メニューの「ログインせずに使う」が reset の直後にログインを飛ばした状態にするのを待つため
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => unawaited(_startSessionInBackground()),
      );
    }
    if (!canEnterApp) {
      return;
    }
    final events = List.of(_eventsBeforeSession);
    _eventsBeforeSession.clear();
    unawaited(() async {
      for (final logged in events) {
        await _logEvent(event: logged.event, parameters: logged.parameters);
      }
    }());
  }

  Future<void> _detectCamera() async {
    if (kIsWeb) {
      return;
    }
    try {
      final hasCamera =
          (await widget.monsterGenerator.listCameras()).isNotEmpty;
      if (mounted) {
        setState(() => _hasCamera = hasCamera);
      }
    } catch (_) {
      // カメラの一覧を取れない端末は、カメラが無い端末と同じく写真から選ぶだけにする
    }
  }

  /// タイトルを見ている間に裏でログインを進める。失敗はここでは出さず、ボタンを押した時に出す。
  Future<void> _startSessionInBackground() async {
    if (widget.sessionStore.canEnterApp) {
      return;
    }
    await widget.sessionStore.start();
  }

  Future<void> _logAction({required TitleAction action}) => _logEvent(
    event: AnalyticsEvent.titleAction,
    parameters: {
      'action': switch (action) {
        TitleAction.album => 'album',
        TitleAction.camera => 'camera',
        TitleAction.continueFromDex => 'continue',
      },
    },
  );

  /// ボタンの処理 [work] を、途中の二重押しを受け付けずに実行する。例外はそのまま SnackBar に出す。
  Future<void> _run({required Future<void> Function() work}) async {
    if (_isBusy) {
      return;
    }
    setState(() => _isBusy = true);
    try {
      await work();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(error.toString())));
      }
    } finally {
      if (mounted) {
        setState(() => _isBusy = false);
      }
    }
  }

  /// ホームの画面・生成に進める状態 (ログイン済みか DEBUG で飛ばした) にする。済んでいなければログインの画面
  /// (裏のログインが途中なら「じゅんびしています」) を開いて済むまで待つ。戻るで閉じられた時は false。
  Future<bool> _ensureCanEnterApp() async {
    final sessionStore = widget.sessionStore;
    if (sessionStore.canEnterApp || !mounted) {
      return sessionStore.canEnterApp;
    }
    // 裏のログインが途中でも、通信が遅い時にタイトルで黙って待たせないよう、すぐ「じゅんびしています」の画面を出す
    // (ログインの画面が start を呼び直しても、途中なら SessionStore.start が何もしない)
    await Navigator.of(context).push(
      sceneRoute<void>(
        builder: (context) => _SessionGateScreen(
          sessionStore: sessionStore,
          isDebugSkipEnabled: widget.isDeveloperMenuEnabled,
        ),
      ),
    );
    return sessionStore.canEnterApp;
  }

  /// 写真から選んではじめる。選ばずに閉じた時はタイトルに留まる。手持ちが空なら生成の画面は初回の導線になり、
  /// 生まれたらそのまま戦う ([GenerationScreen.startsFirstBattle])。生成の画面を閉じた後は、結果にかかわらずホームの画面に進む
  /// (生まれたカードから手持ちに入れた時と初回のバトルの「図鑑を見る」は図鑑、それ以外は撮る。撮る画面からの生成と同じ)。
  Future<void> _startFromAlbum() => _run(
    work: () async {
      await _logAction(action: TitleAction.album);
      final photo = await pickAlbumPhotoLoggingOutcome(
        pickAlbumPhoto: widget.monsterGenerator.pickAlbumPhoto,
        screen: AlbumPhotoPickScreen.title,
        logEvent: _logEvent,
      );
      if (photo == null || !mounted || !await _ensureCanEnterApp()) {
        return;
      }
      if (!mounted) {
        return;
      }
      final action = await Navigator.of(context).push(
        sceneRoute<ResultScreenAction>(
          builder: (context) => GenerationScreen(
            sourcePhoto: photo,
            photoSource: GenerationPhotoSource.album,
            letsUserChooseSubjectRange: true,
            monsterGenerator: widget.monsterGenerator,
            dexStore: widget.dexStore,
            cardSharer: widget.cardSharer,
            startsFirstBattle: widget.dexStore.party.isEmpty,
            sampleData: widget.sampleData,
            pvpClient: widget.pvpClient,
            battleRecorder: widget.battleRecorder,
          ),
        ),
      );
      if (mounted) {
        widget.onEnterHome(
          scene: action == ResultScreenAction.openDex
              ? HomeScene.dex
              : HomeScene.capture,
          startsCamera: false,
        );
      }
    },
  );

  /// [action] のボタンで、ホームの画面を [scene] から開く。
  Future<void> _enterHome({
    required TitleAction action,
    required HomeScene scene,
  }) => _run(
    work: () async {
      await _logAction(action: action);
      if (await _ensureCanEnterApp() && mounted) {
        widget.onEnterHome(
          scene: scene,
          startsCamera: action == TitleAction.camera,
        );
      }
    },
  );

  /// 設定を開く。図鑑が空でカメラも無い (Web の初回等) 人が、写真を選ばずにデータの引き継ぎ・アカウントの削除に行けるようにする。
  /// 設定もログイン済みが前提のため、ログインを済ませてから開く。
  Future<void> _openSettings() => _run(
    work: () async {
      if (!await _ensureCanEnterApp() || !mounted) {
        return;
      }
      await Navigator.of(context).push(
        sceneRoute<void>(
          builder: (context) => SettingsScreen(
            sampleData: widget.sampleData,
            dexStore: widget.dexStore,
            sessionStore: widget.sessionStore,
            monsterGenerator: widget.monsterGenerator,
            pvpClient: widget.pvpClient,
            cardSharer: widget.cardSharer,
            openURL: widget.openURL,
            isDeveloperMenuEnabled: widget.isDeveloperMenuEnabled,
            accountStore: widget.accountStore,
            battleRecorder: widget.battleRecorder,
          ),
        ),
      );
    },
  );

  Future<void> _openURL({required Uri uri}) async {
    try {
      if (!await widget.openURL(uri: uri) && mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(context.l10n.commonCouldNotOpenURL(uri.toString())),
            ),
          );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(error.toString())));
      }
    }
  }

  // 高さが足りない画面 (横向き・低い Web のウィンドウ) では全体をスクロールし、ボタンに必ず届くようにする。
  // 足りる時はヒーローが残りの高さを埋める
  @override
  Widget build(BuildContext context) => Scaffold(
    body: Stack(
      children: [
        const Positioned.fill(child: _Particles()),
        SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) => SingleChildScrollView(
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: constraints.maxHeight),
                child: IntrinsicHeight(child: _buildContent()),
              ),
            ),
          ),
        ),
        // 撮る画面と同じ位置・大きさの設定ボタン
        SafeArea(
          child: Align(
            alignment: Alignment.topRight,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(0, 12, 20, 0),
              child: SquareIconButton(
                icon: Icons.settings_outlined,
                tooltip: context.l10n.settingsTitle,
                onPressed: _openSettings,
                size: 44,
              ),
            ),
          ),
        ),
      ],
    ),
  );

  Widget _buildContent() => Column(
    children: [
      // 設定ボタン (上から 12、高さ 44) の下端 56 より下にロゴを置く。11 文字のロゴは画面の幅いっぱいに広がり、
      // 高さが重なると右端の文字が設定ボタンに掛かるため
      const SizedBox(height: 64),
      // 44px の 11 文字は幅 320 の画面に収まらず、語の途中で 2 行に折り返すため、狭い画面では 1 行のまま縮める
      const Padding(
        padding: EdgeInsets.symmetric(horizontal: 24),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(appDisplayName, style: _TitleTextStyles.logo),
        ),
      ),
      const SizedBox(height: 10),
      const Text('SNAP IT  FIGHT IT', style: _TitleTextStyles.tagline),
      Expanded(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 18, 24, 0),
          // ConstrainedBox のコンストラクタは const でない (assert を持つ)
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: _minimumHeroHeight),
            child: const TitleHero(),
          ),
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 24, 20, 0),
        child: Column(
          children: [
            _StartButton(
              key: const Key('title-album'),
              label: context.l10n.titleStartFromAlbum,
              icon: Icons.image_outlined,
              isPrimary: true,
              onPressed: _startFromAlbum,
            ),
            if (_hasCamera) ...[
              const SizedBox(height: 12),
              _StartButton(
                key: const Key('title-camera'),
                label: context.l10n.titleStartFromCamera,
                icon: Icons.photo_camera_outlined,
                isPrimary: false,
                onPressed: () => _enterHome(
                  action: TitleAction.camera,
                  scene: HomeScene.capture,
                ),
              ),
            ],
          ],
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 36),
        child: Column(
          children: [
            ListenableBuilder(
              listenable: widget.dexStore,
              builder: (context, _) {
                final monsterCount = widget.dexStore.monsters.length;
                // 図鑑の読み込みに失敗した時は数が分からないが、図鑑の「もう一度読み込む」に行けるよう数なしで出す
                final hasLoadError = widget.dexStore.serverError != null;
                if (monsterCount == 0 && !hasLoadError) {
                  return const SizedBox.shrink();
                }
                return Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: _FooterLink(
                    key: const Key('title-continue'),
                    label: monsterCount == 0
                        ? context.l10n.titleContinue
                        : context.l10n.titleContinueWithCount(monsterCount),
                    style: _TitleTextStyles.continueLink,
                    onTap: () => _enterHome(
                      action: TitleAction.continueFromDex,
                      scene: HomeScene.dex,
                    ),
                  ),
                );
              },
            ),
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  '${context.l10n.titleMinimumAge(minimumAge)} · ',
                  style: _TitleTextStyles.footer,
                ),
                _FooterLink(
                  label: context.l10n.settingsTerms,
                  style: _TitleTextStyles.footer,
                  onTap: () => _openURL(uri: termsUri),
                ),
                const Text(' · ', style: _TitleTextStyles.footer),
                _FooterLink(
                  label: context.l10n.titlePrivacy,
                  style: _TitleTextStyles.footer,
                  onTap: () => _openURL(uri: privacyPolicyUri),
                ),
              ],
            ),
          ],
        ),
      ),
    ],
  );
}

/// 高さが足りない画面でのヒーローの高さ。6 度傾けた写真の枠 (236 → 外接で約 260) と見出し 2 行 (72) が重ならない高さにした
/// (webtunnel の 844×390 のスクリーンショットで、300 では枠の下端が見出しに重なった)。
const double _minimumHeroHeight = 350;

/// タイトル画面だけで使う文字の大きさ (モックの Title.dc.html から取った)。
abstract final class _TitleTextStyles {
  /// ロゴ (モックの 44px)。
  static const TextStyle logo = TextStyle(
    fontFamily: headingFontFamily,
    fontSize: 44,
    height: 1,
    letterSpacing: 0.88,
    color: SnapmonColors.textOnBackground,
  );

  /// ロゴの下の英字のキャッチ (モックの 13px、字間 0.18em)。
  static const TextStyle tagline = TextStyle(
    fontFamily: bodyFontFamily,
    fontSize: 13,
    fontWeight: FontWeight.w700,
    letterSpacing: 2.34,
    color: SnapmonColors.accent,
  );

  /// ヒーローの下の見出し (モックの 24px)。
  static const TextStyle heading = TextStyle(
    fontFamily: headingFontFamily,
    fontSize: 24,
    height: 1.35,
    color: SnapmonColors.textOnBackground,
  );

  /// 「つづきから」。
  static const TextStyle continueLink = TextStyle(
    fontFamily: bodyFontFamily,
    fontSize: 12,
    height: 1.8,
    fontWeight: FontWeight.w700,
    color: SnapmonColors.accent,
  );

  /// 対象年齢と規約のリンク。
  static const TextStyle footer = TextStyle(
    fontFamily: bodyFontFamily,
    fontSize: 12,
    height: 1.8,
    color: SnapmonColors.textMuted,
  );
}

/// 体験の入口のボタン。主 (黄緑・60px) と副 (暗い地・56px)。
class _StartButton extends StatelessWidget {
  const _StartButton({
    super.key,
    required this.label,
    required this.icon,
    required this.isPrimary,
    required this.onPressed,
  });

  final String label;
  final IconData icon;
  final bool isPrimary;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final foreground = isPrimary
        ? SnapmonColors.textOnCard
        : SnapmonColors.textOnBackground;
    return Material(
      color: isPrimary ? SnapmonColors.accent : SnapmonColors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: SnapmonRadii.card,
        side: isPrimary
            ? BorderSide.none
            : const BorderSide(color: SnapmonColors.artBackground),
      ),
      child: InkWell(
        borderRadius: SnapmonRadii.card,
        onTap: onPressed,
        // 高さは最小値にし、文字サイズの拡大でラベルが折り返した時はボタンが縦に伸びる
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: isPrimary ? 60 : 56),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, color: foreground, size: 22),
                const SizedBox(width: 10),
                Flexible(
                  child: Text(
                    label,
                    textAlign: TextAlign.center,
                    style: SnapmonTextStyles.buttonLarge.copyWith(
                      fontSize: isPrimary ? 17 : 16,
                      color: foreground,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 画面の下の文字のリンク。
class _FooterLink extends StatelessWidget {
  const _FooterLink({
    super.key,
    required this.label,
    required this.style,
    required this.onTap,
  });

  final String label;
  final TextStyle style;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => InkWell(
    borderRadius: SnapmonRadii.tag,
    onTap: onTap,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Text(label, style: style),
    ),
  );
}

/// 地に散らした電気のような粒と、中央の淡い光 (モックの背景)。位置は画面に対する割合で置く。
class _Particles extends StatelessWidget {
  const _Particles();

  @override
  Widget build(BuildContext context) =>
      IgnorePointer(child: CustomPaint(painter: _ParticlesPainter()));
}

class _ParticlesPainter extends CustomPainter {
  /// 粒の位置 (モックの 390×844 に対する割合)・直径・不透明度・色。
  static const List<
    ({double x, double y, double size, double opacity, Color color})
  >
  _particles = [
    (
      x: 36 / 390,
      y: 150 / 844,
      size: 6,
      opacity: .8,
      color: SnapmonColors.accent,
    ),
    (
      x: 318 / 390,
      y: 196 / 844,
      size: 4,
      opacity: .6,
      color: SnapmonColors.accent,
    ),
    (
      x: 300 / 390,
      y: 470 / 844,
      size: 8,
      opacity: .5,
      color: SnapmonColors.accent,
    ),
    (
      x: 62 / 390,
      y: 500 / 844,
      size: 5,
      opacity: .7,
      color: SnapmonColors.accent,
    ),
    (
      x: 180 / 390,
      y: 120 / 844,
      size: 3,
      opacity: .5,
      color: SnapmonColors.textOnBackground,
    ),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final glowCenter = Offset(size.width / 2, size.height * .42);
    canvas.drawCircle(
      glowCenter,
      size.width * .48,
      Paint()
        ..shader =
            RadialGradient(
              colors: [
                SnapmonColors.accent.withValues(alpha: .14),
                SnapmonColors.accent.withValues(alpha: 0),
              ],
            ).createShader(
              Rect.fromCircle(center: glowCenter, radius: size.width * .48),
            ),
    );
    for (final particle in _particles) {
      canvas.drawCircle(
        Offset(size.width * particle.x, size.height * particle.y),
        particle.size / 2,
        Paint()..color = particle.color.withValues(alpha: particle.opacity),
      );
    }
  }

  @override
  bool shouldRepaint(_ParticlesPainter oldDelegate) => false;
}

/// マグカップの目の動き (瞬きと黒目の動き) の 1 周期。この中に瞬き 4 回と、左・右・上を見て戻る視線の動きを 1 巡置く
/// (周期を浮遊の 3.2 秒の倍数にせず、浮遊と目の動きの組み合わせが 8 秒ごとより短く繰り返して見えないようにした)。
const Duration titleHeroEyeCycle = Duration(milliseconds: 8000);

/// 瞬きを始める時刻 ([titleHeroEyeCycle] の始まりからのミリ秒)。間隔をばらつかせ、2 回続けての瞬きも入れて、
/// 決まった拍子に見えないようにした (issue #176 の「数秒に 1 回 (不規則でよい)」)。
const List<int> _blinkStartMilliseconds = [1800, 4600, 4900, 7200];

/// 1 回の瞬きで閉じて開くまでの時間。人の瞬き (約 100〜150 ms) に近く、60fps で閉じかけの形が数コマ見える長さにした。
const int _blinkMilliseconds = 160;

/// 黒目の位置の節目 ([titleHeroEyeCycle] の始まりからのミリ秒と、今の絵の黒目の位置からのずらし (ヒーローの 170×170 の箱の座標))。
/// 節目の間は easeInOut でゆっくり動き、同じ位置の節目の間は止まる。各方向のずらしは、黒目 (9×11) が白目 (22×26) の
/// 縁にかかる手前までの幅 (今の黒目は白目の右寄りに描いているため、左右の幅が違う)。上を見る時は x も負にして黒目を
/// 白目の左右の中央に寄せ、白目の上の丸い縁の真下を見るようにした。
const List<({int milliseconds, Offset pupilOffset})> _gazeKeyframes = [
  (milliseconds: 0, pupilOffset: Offset.zero),
  (milliseconds: 1000, pupilOffset: Offset.zero),
  (milliseconds: 1500, pupilOffset: Offset(-8, 0)),
  (milliseconds: 2800, pupilOffset: Offset(-8, 0)),
  (milliseconds: 3300, pupilOffset: Offset(2, 0)),
  (milliseconds: 4300, pupilOffset: Offset(2, 0)),
  (milliseconds: 4700, pupilOffset: Offset(-3, -6)),
  (milliseconds: 5600, pupilOffset: Offset(-3, -6)),
  (milliseconds: 6000, pupilOffset: Offset.zero),
  (milliseconds: 8000, pupilOffset: Offset.zero),
];

/// [elapsed] (動き始めてからの時間) の時のマグカップの目の状態を返す。`eyeLidClosure` はまぶたの閉じ具合 (0 が開いている、1 が閉じている)、
/// `pupilOffset` は今の絵の黒目の位置からのずらし。[elapsed] が [Duration.zero] (と [titleHeroEyeCycle] の倍数) の時は、
/// 目を開いて黒目を今の絵の位置に置く (「視差効果を減らす」で止めた時の形)。
({double eyeLidClosure, Offset pupilOffset}) titleHeroEyePose({
  required Duration elapsed,
}) {
  final milliseconds =
      elapsed.inMilliseconds % titleHeroEyeCycle.inMilliseconds;
  var eyeLidClosure = 0.0;
  for (final blinkStart in _blinkStartMilliseconds) {
    final blinkProgress = (milliseconds - blinkStart) / _blinkMilliseconds;
    if (blinkProgress >= 0 && blinkProgress <= 1) {
      eyeLidClosure = 1 - (2 * blinkProgress - 1).abs();
    }
  }
  for (var index = 1; index < _gazeKeyframes.length; index++) {
    final from = _gazeKeyframes[index - 1];
    final to = _gazeKeyframes[index];
    if (milliseconds <= to.milliseconds) {
      return (
        eyeLidClosure: eyeLidClosure,
        pupilOffset: Offset.lerp(
          from.pupilOffset,
          to.pupilOffset,
          Curves.easeInOut.transform(
            (milliseconds - from.milliseconds) /
                (to.milliseconds - from.milliseconds),
          ),
        )!,
      );
    }
  }
  return (
    eyeLidClosure: eyeLidClosure,
    pupilOffset: _gazeKeyframes.last.pupilOffset,
  );
}

/// ヒーロー: 元の写真を示す斜めの枠とファインダーの角の中で、切り出されたマグカップに目とオーラが付いたモンスターが浮かぶ。
/// 下に見出し。動くのは浮遊・オーラと、目の瞬き・黒目の動きで、端末の「視差効果を減らす」が有効な時はどれも動かさない
/// (目は開いて黒目を今の絵の位置に置く)。
class TitleHero extends StatefulWidget {
  /// タイトル画面のヒーローを作る。
  const TitleHero({super.key});

  @override
  State<TitleHero> createState() => _TitleHeroState();
}

class _TitleHeroState extends State<TitleHero> with TickerProviderStateMixin {
  /// 浮遊とオーラの 1 往復の時間 (モックの 3.2s)。
  static const Duration _cycle = Duration(milliseconds: 3200);

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: _cycle,
  );

  late final Animation<double> _progress = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeInOut,
  );

  /// 目の動きの周期の中の位置 (0〜1)。
  late final AnimationController _eyeController = AnimationController(
    vsync: this,
    duration: titleHeroEyeCycle,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.stop();
      _eyeController.stop();
    } else {
      if (!_controller.isAnimating) {
        _controller.repeat(reverse: true);
      }
      if (!_eyeController.isAnimating) {
        _eyeController.repeat();
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    _eyeController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      Positioned.fill(
        child: AnimatedBuilder(
          animation: Listenable.merge([_progress, _eyeController]),
          builder: (context, _) {
            // 動きを止めた時は、止めた瞬間の閉じかけの目・ずれた黒目のまま残さず、開いた目にする
            final eyePose = titleHeroEyePose(
              elapsed: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : titleHeroEyeCycle * _eyeController.value,
            );
            return CustomPaint(
              painter: TitleHeroPainter(
                progress: _progress.value,
                eyeLidClosure: eyePose.eyeLidClosure,
                pupilOffset: eyePose.pupilOffset,
              ),
            );
          },
        ),
      ),
      Align(
        alignment: Alignment.bottomCenter,
        child: Text(
          context.l10n.titleHeading,
          textAlign: TextAlign.center,
          style: _TitleTextStyles.heading,
        ),
      ),
    ],
  );
}

/// ヒーローの絵。[progress] (0〜1) で浮遊の高さとオーラの強さが、[eyeLidClosure]・[pupilOffset] で目が変わる。
/// 寸法はモックの値 (390px 幅) をそのまま使う。アプリアイコン (scripts/app_icon/generate_app_icons.py) は
/// [_paintMonster] のマグカップと同じ形を描くため、形・色を変える時は揃える。
class TitleHeroPainter extends CustomPainter {
  /// ヒーローの絵を作る。
  const TitleHeroPainter({
    required this.progress,
    required this.eyeLidClosure,
    required this.pupilOffset,
  });

  /// 浮遊とオーラの往復の位置 (0〜1)。
  final double progress;

  /// まぶたの閉じ具合 (0 が開いている、1 が閉じている。[titleHeroEyePose])。
  final double eyeLidClosure;

  /// 今の絵の黒目の位置からのずらし (170×170 の箱の座標。[titleHeroEyePose])。
  final Offset pupilOffset;

  /// マグカップの色 (モックは鋼 (steel) の属性の色)。
  static const Color _mugColor = Color(0xFF6D7B8A);

  /// マグカップの陰の色。
  static const Color _mugShadeColor = Color(0xFF55606E);

  /// 斜めの写真の枠の色と線。
  static const Color _photoColor = Color(0xFF231E30);
  static const Color _photoBorderColor = Color(0xFF2F293F);

  @override
  void paint(Canvas canvas, Size size) {
    // 見出し (2 行) の分だけ上に寄せた中心
    final center = Offset(size.width / 2, (size.height - 72) / 2);

    _paintPhotoFrame(canvas: canvas, center: center);
    _paintFinderCorners(
      canvas: canvas,
      size: Size(size.width, size.height - 72),
    );
    _paintAura(canvas: canvas, center: center);
    canvas.save();
    // 浮遊: 0〜-10px
    canvas.translate(center.dx - 85, center.dy - 85 - 10 * progress);
    _paintMonster(canvas: canvas);
    canvas.restore();
  }

  void _paintPhotoFrame({required Canvas canvas, required Offset center}) {
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(-6 * math.pi / 180);
    final frame = RRect.fromRectAndRadius(
      const Rect.fromLTWH(-118, -118, 236, 236),
      const Radius.circular(20),
    );
    canvas.drawRRect(frame, Paint()..color = _photoColor);
    canvas.drawRRect(
      frame,
      Paint()
        ..color = _photoBorderColor
        ..style = PaintingStyle.stroke,
    );
    // 紙の質感の斜めの縞
    canvas.save();
    canvas.clipRRect(frame);
    final stripePaint = Paint()
      ..color = SnapmonColors.textOnBackground.withValues(alpha: .04)
      ..strokeWidth = 8;
    for (var offset = -236.0; offset < 236; offset += 16) {
      canvas.drawLine(
        Offset(offset - 118, 118),
        Offset(offset + 118, -118),
        stripePaint,
      );
    }
    canvas.restore();
    canvas.restore();
  }

  void _paintFinderCorners({required Canvas canvas, required Size size}) {
    final paint = Paint()
      ..color = SnapmonColors.accent
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4;
    const inset = 18.0;
    const top = 22.0;
    const length = 30.0;
    const radius = 8.0;
    for (final (sx, sy) in [
      (1.0, 1.0),
      (-1.0, 1.0),
      (1.0, -1.0),
      (-1.0, -1.0),
    ]) {
      canvas.save();
      canvas.translate(sx > 0 ? 0 : size.width, sy > 0 ? 0 : size.height);
      canvas.scale(sx, sy);
      canvas.drawPath(
        Path()
          ..moveTo(inset + 2, top + length)
          ..lineTo(inset + 2, top + 2 + radius)
          ..arcToPoint(
            const Offset(inset + 2 + radius, top + 2),
            radius: const Radius.circular(radius),
          )
          ..lineTo(inset + length, top + 2),
        paint,
      );
      canvas.restore();
    }
  }

  void _paintAura({required Canvas canvas, required Offset center}) {
    // オーラ: 不透明度 .55〜.9、大きさ 1〜1.06 倍
    final radius = 115 * (1 + .06 * progress);
    final opacity = .55 + .35 * progress;
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            SnapmonColors.accent.withValues(alpha: .35 * opacity),
            SnapmonColors.accent.withValues(alpha: 0),
          ],
          stops: const [0, .7],
        ).createShader(Rect.fromCircle(center: center, radius: radius)),
    );
  }

  /// 170×170 の箱の左上を原点に、切り出されたマグカップと目・電気の飾りを描く。
  void _paintMonster({required Canvas canvas}) {
    final body = RRect.fromRectAndCorners(
      const Rect.fromLTWH(10, 30, 112, 120),
      topLeft: const Radius.circular(16),
      topRight: const Radius.circular(16),
      bottomLeft: const Radius.circular(44),
      bottomRight: const Radius.circular(44),
    );
    // 切り出しの輪郭: 胴体の外側に地の色 (3px) と黄緑 (6px)。線は中心から両側に広がるため幅を 2 倍にして胴体で内側を隠す
    for (final (color, width) in [
      (SnapmonColors.accent, 18.0),
      (SnapmonColors.background, 6.0),
    ]) {
      canvas.drawRRect(
        body,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = width,
      );
    }
    canvas.drawRRect(body, Paint()..color = _mugColor);
    // 胴体の右下の陰
    canvas.save();
    canvas.clipRRect(body);
    canvas.drawRRect(
      body.shift(const Offset(16, 18)),
      Paint()..color = _mugShadeColor,
    );
    canvas.restore();
    // 取っ手 (右側の半円の輪。線の太さ 14、外側に地の色 3px)
    const handleRect = Rect.fromLTWH(119, 61, 38, 44);
    for (final (color, width) in [
      (SnapmonColors.background, 20.0),
      (_mugColor, 14.0),
    ]) {
      canvas.drawArc(
        handleRect,
        -math.pi / 2,
        math.pi,
        false,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = width,
      );
    }
    // 目: 白目は縦の中心を保って閉じ具合だけ低くし、閉じきった時も高さ 2 の線を残す (目が消えて見えないように)。
    // 黒目は白目の中だけに描く
    for (final left in [36.0, 70.0]) {
      final eyeWhite = Rect.fromCenter(
        center: Offset(left + 11, 79),
        width: 22,
        height: math.max(26 * (1 - eyeLidClosure), 2),
      );
      canvas.drawOval(
        eyeWhite,
        Paint()..color = SnapmonColors.textOnBackground,
      );
      canvas.save();
      canvas.clipPath(Path()..addOval(eyeWhite));
      canvas.drawOval(
        Rect.fromLTWH(left + 10, 76, 9, 11).shift(pupilOffset),
        Paint()..color = SnapmonColors.background,
      );
      canvas.restore();
    }
    // 電気の属性の飾り (モックの 24×28 の稲妻を 40×48 に)
    canvas.save();
    canvas.translate(118, -6);
    canvas.scale(40 / 24, 48 / 28);
    canvas.drawPath(
      Path()
        ..moveTo(13, 1)
        ..lineTo(3, 16)
        ..lineTo(11, 16)
        ..lineTo(9, 27)
        ..lineTo(21, 10)
        ..lineTo(13, 10)
        ..close(),
      Paint()..color = SnapmonColors.accent,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(TitleHeroPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.eyeLidClosure != eyeLidClosure ||
      oldDelegate.pupilOffset != pupilOffset;
}

/// タイトルのボタンを押した後、ホームの画面・生成に進める状態になるまで出す画面。ログインの画面 (失敗なら「つながりませんでした」と
/// 再試行) を出し、進める状態になったら閉じる。
class _SessionGateScreen extends StatefulWidget {
  const _SessionGateScreen({
    required this.sessionStore,
    required this.isDebugSkipEnabled,
  });

  final SessionStore sessionStore;
  final bool isDebugSkipEnabled;

  @override
  State<_SessionGateScreen> createState() => _SessionGateScreenState();
}

class _SessionGateScreenState extends State<_SessionGateScreen> {
  bool _hasPopped = false;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.sessionStore,
    builder: (context, _) {
      if (widget.sessionStore.canEnterApp) {
        if (!_hasPopped) {
          _hasPopped = true;
          // build の途中に閉じないため、このフレームの後に閉じる。閉じるボタンで閉じている途中 (アニメーション中は
          // まだ mounted で、この画面はもう一番上ではない) にログインが済んだ時は、重ねて pop するとタイトルまで
          // 閉じてしまうため何もしない
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
              Navigator.of(context).pop();
            }
          });
        }
        return const Scaffold(body: SizedBox.shrink());
      }
      // 起動の最初の画面だった頃の画面を使い回すため戻るボタンが無い。Web には OS の戻る操作が無いので、
      // 通信が失敗した時にタイトルへ戻れるよう閉じるボタンを右上に重ねる (左上は各画面のロゴと重なる)
      return Stack(
        children: [
          SessionScreen(
            sessionStore: widget.sessionStore,
            isDebugSkipEnabled: widget.isDebugSkipEnabled,
          ),
          SafeArea(
            child: Align(
              alignment: Alignment.topRight,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(0, 12, 20, 0),
                child: SquareIconButton(
                  icon: Icons.close,
                  tooltip: context.l10n.commonClose,
                  onPressed: () => Navigator.of(context).pop(),
                  size: 44,
                ),
              ),
            ),
          ),
        ],
      );
    },
  );
}
