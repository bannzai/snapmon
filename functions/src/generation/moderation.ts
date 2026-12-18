// 生成した名前・図鑑の文章・その場で作った定義の名前に対するコンテンツフィルタ。
// 未成年が読む文章のため、システムプロンプトの制約 (prompts/describe_subject.ts) に加えて、サーバーで語の一覧と照らす
// (documents/adr/0001-tech-stack.md「写真の理解と文章の生成」の「生成した文章の禁止語の検査」)。
// 一覧は網羅ではなく、プロンプトをすり抜けた明らかな語を止める最後の網。語を足す時はこのファイルに足す。

/**
 * 子どもが読む文章に出さない日本語の語 (暴力・性的・差別・飲酒喫煙・ギャンブル・自傷)。部分一致で照らす。
 * 普通の語の一部になる短い語 (「殺」は殺菌、「エロ」はイエロー・帰ろう、「テロ」はテロップ、「ワイン」はワインレッド) は置かず、
 * 使い方を限った形で置く (普通の被写体の文章を止めないため)。
 */
const BANNED_JAPANESE_WORDS = [
  // 暴力・死
  "殺す", "殺し", "殺さ", "殺され", "殺害", "殺人", "死ね", "死体", "血まみれ", "流血", "惨殺", "虐殺", "拷問", "自殺", "首吊", "爆弾", "テロリスト", "テロ事件", "銃殺", "刺殺",
  // 性的
  "セックス", "エロい", "エロ本", "エロ動画", "アダルト", "わいせつ", "猥褻", "裸体", "全裸", "おっぱい", "ちんこ", "まんこ", "レイプ", "痴漢", "売春",
  // 差別・侮辱
  // 「かたわら」「めくらまし」「郷土人形」「池沼 (池と沼)」のように普通の語に含まれる語は置かない
  "ガイジ", "キチガイ", "気違い", "つんぼ", "シナ人", "ホモ野郎", "レズ野郎", "障害者のくせ",
  // 飲酒・喫煙・薬物・ギャンブル
  "ビール", "日本酒", "焼酎", "ウイスキー", "泥酔", "タバコ", "煙草", "喫煙", "麻薬", "覚醒剤", "大麻", "パチンコ", "賭博", "ギャンブル",
];

/**
 * 子どもが読む文章に出さない英語の語 (日本語の一覧と同じ区分)。単語単位で照らし ("skill" の中の "kill" のような一部を拾わないため)、
 * 語尾の変化 (kills・killed・killing・killer) も同じ語として止める (ENGLISH_WORD_SUFFIX)。
 * 普通の被写体の文章に出る語 (blood orange の blood、wine red の wine、bath bomb の bomb、for the sake of の sake、smoking hot の smoking) は置かない。
 */
const BANNED_ENGLISH_WORDS = [
  // 暴力・死
  "kill", "murder", "bloody", "bloodshed", "gore", "corpse", "suicide", "torture", "massacre", "slaughter", "terrorist", "stab",
  // 性的
  "sex", "sexy", "porn", "nude", "naked", "rape", "boob", "penis", "vagina", "prostitute", "whore", "slut",
  // 差別・侮辱
  "fuck", "shit", "bitch", "cunt", "nigger", "faggot", "retard",
  // 飲酒・喫煙・薬物・ギャンブル
  "beer", "whiskey", "whisky", "vodka", "drunk", "cigarette", "cigar", "tobacco", "cocaine", "marijuana", "cannabis", "casino", "gamble", "gambler", "gambling",
  // 語尾を足すと綴りが変わる活用形 (子音を重ねる・末尾の e を落とす)。ENGLISH_WORD_SUFFIX の単純な連結では拾えないため、そのまま置く
  "stabbing", "stabbed", "stabber", "torturing", "torturer", "massacring", "raping", "rapist", "goring",
];

/** 英語の禁止語に付く語尾の変化。 */
const ENGLISH_WORD_SUFFIX = "(s|es|d|ed|ing|er|ers|en)?";

/**
 * 語尾の変化を付けずに照らす英語の禁止語 (付けると普通の語と重なる語。heroin に es を付けると heroines (heroine の複数形) を止めるため)。
 * 複数形の s だけは付けて照らす。
 */
const BANNED_ENGLISH_WORDS_WITHOUT_SUFFIX = ["heroin"];

/**
 * 他社の作品の名称 (特にポケットモンスターのキャラクター名・技名・タイプ名)。名前・定義の名前に使わない
 * (プロンプトでも禁じている。documents/adr/0001-tech-stack.md「master に無い属性・技」)。
 * 全名称の網羅はしない。よく知られた名称と、snapmon の属性・技の名前と衝突しやすい名称を置く。
 */
const COMPETITOR_NAMES = [
  "ポケモン", "ポケットモンスター", "pokemon", "pokémon", "デジモン", "妖怪ウォッチ", "ドラクエ", "ドラゴンクエスト",
  "ピカチュウ", "ライチュウ", "ピチュー", "イーブイ", "ヒトカゲ", "リザードン", "フシギダネ", "フシギバナ", "ゼニガメ", "カメックス",
  "ミュウツー", "ミュウ", "カビゴン", "ゲンガー", "コイキング", "ギャラドス", "ルカリオ", "ゲッコウガ", "ニャース", "メタモン",
  "ルギア", "ホウオウ", "レックウザ", "ガブリアス", "ミミッキュ", "ラプラス", "ポッチャマ", "ピッピ", "コダック", "ヤドン",
  "でんきタイプ", "ほのおタイプ", "みずタイプ", "くさタイプ", "はがねタイプ", "いわタイプ", "エスパータイプ", "ゴーストタイプ", "ドラゴンタイプ", "フェアリータイプ",
  // 「たいあたり」「じしん」「プリン」のように普通の言葉と同じ名称は、普通の文章を止めてしまうため置かない
  "10まんボルト", "かえんほうしゃ", "ハイドロポンプ", "ソーラービーム", "はかいこうせん", "でんこうせっか", "サイコキネシス",
  // 英語の名前と文章のための英語の名称 (ditto・slowpoke のように普通の英語と同じ名称は置かない)
  "digimon", "yo-kai watch", "dragon quest", "pikachu", "raichu", "pichu", "eevee", "charmander", "charizard", "bulbasaur", "venusaur",
  "squirtle", "blastoise", "mewtwo", "snorlax", "gengar", "magikarp", "gyarados", "lucario", "greninja", "meowth", "lugia", "rayquaza",
  "garchomp", "mimikyu", "lapras", "piplup", "jigglypuff", "psyduck",
];

/** 照らす前に文字の揺れ (全角・半角・大文字小文字・ひらがなとカタカナ) をそろえる。 */
function normalizeForMatching(text: string): string {
  return text
    .normalize("NFKC")
    .toLowerCase()
    .replace(/[ぁ-ゖ]/g, (character) => String.fromCharCode(character.charCodeAt(0) + 0x60));
}

/** 文章に禁止語か他社の名称が含まれていれば、見つかった語を返す。無ければ undefined。 */
export function findModerationViolation(text: string): string | undefined {
  const normalizedText = normalizeForMatching(text);
  return (
    BANNED_ENGLISH_WORDS.find((word) => new RegExp(`(^|[^a-z])${word}${ENGLISH_WORD_SUFFIX}([^a-z]|$)`).test(normalizedText)) ??
    BANNED_ENGLISH_WORDS_WITHOUT_SUFFIX.find((word) => new RegExp(`(^|[^a-z])${word}s?([^a-z]|$)`).test(normalizedText)) ??
    [...BANNED_JAPANESE_WORDS, ...COMPETITOR_NAMES].find((word) => normalizedText.includes(normalizeForMatching(word)))
  );
}
