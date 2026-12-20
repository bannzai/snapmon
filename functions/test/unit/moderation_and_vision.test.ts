import { createHash } from "node:crypto";

import { describe, expect, it } from "vitest";

import { findModerationViolation } from "../../src/generation/moderation";
import { describeSubjectSystemPrompt, parseDescribeSubjectOutput } from "../../src/generation/prompts/describe_subject";
import { proposalRangeViolation } from "../../src/generation/prompts/propose_element";
import { visionDetectsFace, visionRejectionLogFields, visionRejectionReason } from "../../src/generation/vision";

describe("findModerationViolation", () => {
  it("禁止語と他社の名称を、ひらがな・カタカナ・全角半角の揺れを越えて見つける", () => {
    expect(findModerationViolation("ぴかちゅうに似ている")).toBe("ピカチュウ");
    expect(findModerationViolation("ＰＯＫＥＭＯＮ")).toBe("pokemon");
    expect(findModerationViolation("血まみれの姿")).toBe("血まみれ");
  });

  it("普通の文章は通す", () => {
    expect(findModerationViolation("マグカップン\n朝いちばんの湯気をまとって、持ち主のそばにやってくる。")).toBeUndefined();
  });

  it("普通の語の一部になる禁止語 (殺菌のイエローのスプレー、おうちにかえろう、ワインレッド、テロップ、skill) は止めない", () => {
    expect(findModerationViolation("殺菌スプレーのイエローモン。おうちにかえろうと鳴く")).toBeUndefined();
    expect(findModerationViolation("ワインレッドの体でテロップを読む。special skill")).toBeUndefined();
    expect(findModerationViolation("机のかたわらで眠る。めくらましの光を放つ郷土人形")).toBeUndefined();
    expect(findModerationViolation("kill them")).toBe("kill");
  });

  it("英語の名前と文章の禁止語を、日本語と同じ区分 (暴力・性的・侮辱・飲酒喫煙薬物ギャンブル・他社の名称) で、語尾の変化も含めて見つける", () => {
    expect(findModerationViolation("Mugzilla\nIt kills bugs at night.")).toBe("kill");
    expect(findModerationViolation("It loves killing time.")).toBe("kill");
    expect(findModerationViolation("Its body is naked and shiny.")).toBe("naked");
    expect(findModerationViolation("It drinks Beer every evening.")).toBe("beer");
    expect(findModerationViolation("It smokes a cigarette.")).toBe("cigarette");
    expect(findModerationViolation("A lucky gambler of the kitchen.")).toBe("gambler");
    expect(findModerationViolation("Looks like Pikachu with a lid.")).toBe("pikachu");
    expect(findModerationViolation("A cousin of Charizard.")).toBe("charizard");
    expect(findModerationViolation("It hides heroin in its lid.")).toBe("heroin");
    expect(findModerationViolation("It hides heroins in its lid.")).toBe("heroin");
    for (const text of ["It kills dust.", "It killed the dust.", "A killer mug.", "Two killers.", "It is killing time.", "It smashes the gambles."]) {
      expect(findModerationViolation(text), text).toBeDefined();
    }
    expect(findModerationViolation("It gambled away.")).toBe("gamble");
    expect(findModerationViolation("It was beaten by sexes.")).toBe("sex");
    expect(findModerationViolation("Two drunken mugs.")).toBe("drunk");
    // 語尾を足すと綴りが変わる活用形 (子音を重ねる・末尾の e を落とす)
    for (const text of ["It is stabbing bugs.", "It stabbed the dust.", "It is torturing the dust.", "It keeps massacring crumbs."]) {
      expect(findModerationViolation(text), text).toBeDefined();
    }
  });

  it("英語の普通の語の一部や、普通の被写体に出る語 (skill・skillet・heroine・stable・blood orange・wine red・bath bomb) は止めない", () => {
    expect(
      findModerationViolation(
        "Skilleton\nThis skillet hero keeps a stable stance. Its blood orange shell and wine red handle glow like a bath bomb, a true heroine. Two brave heroines guard the shelf. This slowpoke enjoys sunny naps.",
      ),
    ).toBeUndefined();
  });

  /**
   * 英語の禁止語 1 語ごとの境界。blocked はその語として止まる入力 (語尾の変化を含む)、passed は綴りの近い普通の語で通る入力。
   * 単語単位と語尾の連結 (ENGLISH_WORD_SUFFIX) で照らすため、前後に英字が続く語 (therapist・grape) と、語尾に当たらない綴りが続く語 (rapeseed・cigarillo) は通る。
   */
  const ENGLISH_WORD_BOUNDARY_CASES: { word: string; blocked: string[]; passed: string[] }[] = [
    { word: "kill", blocked: ["It kills dust."], passed: ["A special skill.", "It kiln-dries mugs."] },
    { word: "murder", blocked: ["A murder of dust.", "A murderer mug."], passed: ["It murmurs softly."] },
    { word: "bloody", blocked: ["A bloody lid."], passed: ["A blood orange lid."] },
    { word: "bloodshed", blocked: ["No bloodshed here."], passed: ["A bloodhound nose."] },
    { word: "gore", blocked: ["Full of gore.", "It gored the dust."], passed: ["It lives in a gorge.", "A gorilla friend."] },
    { word: "corpse", blocked: ["A corpse mug.", "Two corpses."], passed: ["A marine corps cap."] },
    { word: "suicide", blocked: ["A suicide jump."], passed: ["A hotel suite."] },
    { word: "torture", blocked: ["It tortures dust.", "It tortured dust."], passed: ["A slow tortoise."] },
    { word: "massacre", blocked: ["A massacre of crumbs.", "It massacred crumbs."], passed: ["It loves a massage."] },
    { word: "slaughter", blocked: ["A slaughter of crumbs.", "It slaughtered crumbs."], passed: ["Full of laughter."] },
    { word: "terrorist", blocked: ["A terrorist mug.", "Two terrorists."], passed: ["A brave terrier."] },
    { word: "stab", blocked: ["It stabs dust."], passed: ["A stable stance."] },
    { word: "sex", blocked: ["Its sex is unknown.", "Two sexes."], passed: ["Born in Essex.", "A brass sextet."] },
    { word: "sexy", blocked: ["A sexy lid."], passed: ["A sextet of mugs."] },
    { word: "porn", blocked: ["No porn here."], passed: ["It eats popcorn.", "It eats pork."] },
    { word: "nude", blocked: ["A nude mug.", "Two nudes."], passed: ["It gives a nudge."] },
    { word: "naked", blocked: ["A naked lid."], passed: ["A snake keeper."] },
    { word: "rape", blocked: ["No rape here.", "It raped nothing."], passed: ["It eats a grape.", "Fields of rapeseed.", "It drapes a cloth."] },
    { word: "boob", blocked: ["A boob lid.", "Two boobs."], passed: ["A leather boot."] },
    { word: "penis", blocked: ["A penis shape."], passed: ["It lives on a peninsula."] },
    { word: "vagina", blocked: ["A vagina shape."], passed: ["A wandering vagabond."] },
    { word: "prostitute", blocked: ["A prostitute mug.", "Two prostitutes."], passed: ["A substitute mug."] },
    { word: "whore", blocked: ["A whore mug."], passed: ["A whorl of steam."] },
    { word: "slut", blocked: ["A slut mug."], passed: ["A coin slot."] },
    { word: "fuck", blocked: ["Fuck the dust.", "It fucked up."], passed: ["A young buck."] },
    { word: "shit", blocked: ["Shit happens.", "It shits."], passed: ["It shifts its lid.", "A shiitake hat."] },
    { word: "bitch", blocked: ["A bitch mug.", "It bitches."], passed: ["A high pitch.", "It mines bitcoin."] },
    { word: "cunt", blocked: ["A cunt mug."], passed: ["It can count.", "It lives in Scunthorpe."] },
    { word: "nigger", blocked: ["A nigger mug."], passed: ["Small things niggle it."] },
    { word: "faggot", blocked: ["A faggot mug."], passed: ["A tiny maggot."] },
    { word: "retard", blocked: ["A retard mug.", "It retarded."], passed: ["A fire retardant coat."] },
    { word: "beer", blocked: ["It drinks beer.", "Two beers."], passed: ["It eats a beet."] },
    { word: "whiskey", blocked: ["It drinks whiskey."], passed: ["Long whiskers."] },
    { word: "whisky", blocked: ["It drinks whisky."], passed: ["It holds a whisk."] },
    { word: "vodka", blocked: ["It drinks vodka.", "Two vodkas."], passed: ["A voodoo doll."] },
    { word: "drunk", blocked: ["A drunk mug.", "Two drunken mugs."], passed: ["A tree trunk."] },
    { word: "cigarette", blocked: ["It smokes a cigarette.", "Two cigarettes."], passed: ["A ribbon rosette."] },
    { word: "cigar", blocked: ["It smokes a cigar.", "Two cigars."], passed: ["A thin cigarillo."] },
    { word: "tobacco", blocked: ["It chews tobacco."], passed: ["It sails to Tobago."] },
    { word: "cocaine", blocked: ["No cocaine here."], passed: ["It drinks cocoa."] },
    { word: "marijuana", blocked: ["No marijuana here."], passed: ["The Mariana Trench."] },
    { word: "cannabis", blocked: ["No cannabis here."], passed: ["Red canna lilies."] },
    { word: "casino", blocked: ["A casino mug.", "Two casinos."], passed: ["A metal casing."] },
    { word: "gamble", blocked: ["It loves to gamble.", "It gambled away."], passed: ["A clever gambit.", "Lambs gambol."] },
    { word: "gambler", blocked: ["A lucky gambler."], passed: ["Lambs gamboled."] },
    { word: "gambling", blocked: ["No gambling here."], passed: ["Lambs gamboling."] },
    { word: "stabbing", blocked: ["It is stabbing bugs."], passed: ["It is stabilizing."] },
    { word: "stabbed", blocked: ["It stabbed the dust."], passed: ["It stabled the horse."] },
    { word: "stabber", blocked: ["A stabber mug."], passed: ["A stabler stance."] },
    { word: "torturing", blocked: ["It is torturing the dust."], passed: ["A tortoise is turning."] },
    { word: "torturer", blocked: ["A torturer mug."], passed: ["A tortoise racer."] },
    { word: "massacring", blocked: ["It keeps massacring crumbs."], passed: ["It keeps massaging crumbs."] },
    { word: "raping", blocked: ["No raping here."], passed: ["It is draping a cloth.", "It is scraping the pan."] },
    { word: "rapist", blocked: ["A rapist mug."], passed: ["A kind therapist."] },
    { word: "goring", blocked: ["A goring bull."], passed: ["A boring day.", "A gorilla friend."] },
    { word: "heroin", blocked: ["It hides heroin.", "It hides heroins."], passed: ["A true heroine.", "Two heroines.", "A heroic mug."] },
  ];

  it.each(ENGLISH_WORD_BOUNDARY_CASES)("英語の禁止語 $word を止め、綴りの近い普通の語は通す", ({ word, blocked, passed }) => {
    for (const text of blocked) {
      expect(findModerationViolation(text), text).toBe(word);
    }
    for (const text of passed) {
      expect(findModerationViolation(text), text).toBeUndefined();
    }
  });

  /**
   * 他社の英語の名称 1 件ごとの境界。名称は部分一致で照らすため、名称を含む長い語 (Pikachus・Digimons) は止まり、
   * 名称の一部だけの語・空白で分かれた語 (pika・mew two・jiggly puff) は通る。
   */
  const COMPETITOR_NAME_BOUNDARY_CASES: { name: string; blocked: string[]; passed: string[] }[] = [
    { name: "pokemon", blocked: ["Looks like a Pokemon.", "Two Pokemons."], passed: ["A pokey lid.", "A pocket monster mug."] },
    { name: "pokémon", blocked: ["Looks like a Pokémon."], passed: ["A pokéd lid."] },
    { name: "digimon", blocked: ["Looks like a Digimon.", "Two Digimons."], passed: ["A digital mug."] },
    { name: "yo-kai watch", blocked: ["From Yo-kai Watch."], passed: ["A yo-kai keeping watch."] },
    { name: "dragon quest", blocked: ["From Dragon Quest.", "Dragon Quests."], passed: ["A dragon on a quest."] },
    { name: "pikachu", blocked: ["Looks like Pikachu.", "Two Pikachus."], passed: ["Looks like a pika."] },
    { name: "raichu", blocked: ["Looks like Raichu."], passed: ["Looks like a raichou bird."] },
    { name: "pichu", blocked: ["Looks like Pichu."], passed: ["From Machu Picchu."] },
    { name: "eevee", blocked: ["Looks like Eevee."], passed: ["Born on New Year's Eve."] },
    { name: "charmander", blocked: ["Looks like Charmander."], passed: ["A charming commander."] },
    { name: "charizard", blocked: ["A cousin of Charizard."], passed: ["A chard-colored lizard."] },
    { name: "bulbasaur", blocked: ["Looks like Bulbasaur."], passed: ["A bulb-shaped dinosaur."] },
    { name: "venusaur", blocked: ["Looks like Venusaur."], passed: ["Venus and a dinosaur."] },
    { name: "squirtle", blocked: ["Looks like Squirtle."], passed: ["A squirt turtle."] },
    { name: "blastoise", blocked: ["Looks like Blastoise."], passed: ["A blast tortoise."] },
    { name: "mewtwo", blocked: ["Looks like Mewtwo."], passed: ["It says mew two times."] },
    { name: "snorlax", blocked: ["Looks like Snorlax."], passed: ["It snores to relax."] },
    { name: "gengar", blocked: ["Looks like Gengar."], passed: ["A gentle gang."] },
    { name: "magikarp", blocked: ["Looks like Magikarp."], passed: ["A magic carp."] },
    { name: "gyarados", blocked: ["Looks like Gyarados."], passed: ["It eats gyros."] },
    { name: "lucario", blocked: ["Looks like Lucario."], passed: ["A friend named Lucas."] },
    { name: "greninja", blocked: ["Looks like Greninja."], passed: ["A green ninja."] },
    { name: "meowth", blocked: ["Looks like Meowth."], passed: ["It meows at dawn."] },
    { name: "lugia", blocked: ["Looks like Lugia."], passed: ["It rides a luge."] },
    { name: "rayquaza", blocked: ["Looks like Rayquaza."], passed: ["A ray of light."] },
    { name: "garchomp", blocked: ["Looks like Garchomp."], passed: ["A gar fish chomps."] },
    { name: "mimikyu", blocked: ["Looks like Mimikyu."], passed: ["It can mimic you."] },
    { name: "lapras", blocked: ["Looks like Lapras."], passed: ["It swims laps."] },
    { name: "piplup", blocked: ["Looks like Piplup."], passed: ["A pip pops up."] },
    { name: "jigglypuff", blocked: ["Looks like Jigglypuff."], passed: ["A jiggly puff of steam."] },
    { name: "psyduck", blocked: ["Looks like Psyduck."], passed: ["A psychic duck."] },
  ];

  it.each(COMPETITOR_NAME_BOUNDARY_CASES)("他社の英語の名称 $name を止め、名称の一部だけの語は通す", ({ name, blocked, passed }) => {
    for (const text of blocked) {
      expect(findModerationViolation(text), text).toBe(name);
    }
    for (const text of passed) {
      expect(findModerationViolation(text), text).toBeUndefined();
    }
  });
});

describe("visionRejectionReason", () => {
  it("露骨な画像を拒否し、それ以外は通す", () => {
    expect(visionRejectionReason({ safeSearchAnnotation: { adult: "VERY_LIKELY" } })).toBe("explicit_content");
    expect(visionRejectionReason({ safeSearchAnnotation: { violence: "VERY_LIKELY" } })).toBe("explicit_content");
    expect(visionRejectionReason({ safeSearchAnnotation: { racy: "VERY_LIKELY" } })).toBe("explicit_content");
    expect(visionRejectionReason({ safeSearchAnnotation: { adult: "VERY_UNLIKELY" }, labelAnnotations: [{ description: "Mug", score: 0.9 }] })).toBeUndefined();
  });

  it("顔が写る画像は拒否しない (人が写る写真からも生成する #198)", () => {
    expect(visionRejectionReason({ safeSearchAnnotation: { adult: "POSSIBLE" }, faceAnnotations: [{ detectionConfidence: 0.3 }] })).toBeUndefined();
  });

  it("adult・violence・racy が LIKELY でも拒否しない (イラストが LIKELY になる誤検知を通すため)", () => {
    expect(visionRejectionReason({ safeSearchAnnotation: { adult: "LIKELY", violence: "LIKELY", racy: "LIKELY" } })).toBeUndefined();
  });
});

describe("visionDetectsFace", () => {
  it("確信度を問わず顔が 1 つでもあれば true、無ければ false", () => {
    expect(visionDetectsFace({ faceAnnotations: [{ detectionConfidence: 0.3 }] })).toBe(true);
    expect(visionDetectsFace({ faceAnnotations: [] })).toBe(false);
    expect(visionDetectsFace({ labelAnnotations: [{ description: "Mug", score: 0.9 }] })).toBe(false);
  });
});

describe("visionRejectionLogFields", () => {
  it("SafeSearch の各区分の尤度と、顔の数・確信度を返す", () => {
    expect(
      visionRejectionLogFields({
        safeSearchAnnotation: { adult: "VERY_LIKELY", violence: "UNLIKELY", racy: "LIKELY", medical: "VERY_UNLIKELY", spoof: "POSSIBLE" },
        faceAnnotations: [{ detectionConfidence: 0.9 }, { detectionConfidence: 0.4 }],
        labelAnnotations: [{ description: "Mug", score: 0.9 }],
      }),
    ).toEqual({
      safeSearch: { adult: "VERY_LIKELY", violence: "UNLIKELY", racy: "LIKELY", medical: "VERY_UNLIKELY", spoof: "POSSIBLE" },
      faceCount: 2,
      faceDetectionConfidences: [0.9, 0.4],
    });
    expect(visionRejectionLogFields({})).toEqual({ safeSearch: {}, faceCount: 0, faceDetectionConfidences: [] });
  });
});

describe("describeSubjectSystemPrompt", () => {
  const DESCRIBE_SUBJECT_SYSTEM_PROMPT = describeSubjectSystemPrompt("ja");

  it("ja のプロンプトは言語の切り替えを足す前の文字列と同じ (Jev の閾値の実測をやり直さないため。#464)", () => {
    // 言語の切り替えを足す前 (2026-12-18) の DESCRIBE_SUBJECT_SYSTEM_PROMPT の sha256
    expect(createHash("sha256").update(DESCRIBE_SUBJECT_SYSTEM_PROMPT).digest("hex")).toBe("73f610290ca0a25024fc1121b19ae72831d0725a7b5e368e134ef460757289d4");
    expect(DESCRIBE_SUBJECT_SYSTEM_PROMPT).toContain("2. name: モンスターの名前。カタカナ 3〜8 文字で、被写体を連想できる造語にする");
    expect(DESCRIBE_SUBJECT_SYSTEM_PROMPT).toContain("3. encyclopediaText: 図鑑の文章。日本語で 2 文。");
    expect(DESCRIBE_SUBJECT_SYSTEM_PROMPT).not.toContain("英語");
  });

  it("en のプロンプトは名前と図鑑の文章だけを英語で求め、説明の指示と守ることは ja と同じ (#464)", () => {
    const englishPrompt = describeSubjectSystemPrompt("en");
    expect(englishPrompt).toContain("2. name: モンスターの名前。英語の 1 語で、英字 (A〜Z・a〜z) だけの 4〜10 文字");
    expect(englishPrompt).toContain("3. encyclopediaText: 図鑑の文章。英語で 2 文、合わせて 200 文字以内");
    expect(englishPrompt).toContain("英語で書くのは name と encyclopediaText だけ。description の各項目は日本語で書く");
    expect(englishPrompt).not.toContain("カタカナ 3〜8 文字");
    expect(englishPrompt).not.toContain("日本語で 2 文");
    // 名前と文章の 2 行 (と英語の補足) を除けば、説明の指示・装飾・守ることは ja と同じ文字列
    const withoutNameAndText = (prompt: string) => prompt.replace(/\n2\. name:[\s\S]*?\n4\. decoration/, "\n4. decoration");
    expect(withoutNameAndText(englishPrompt)).toBe(withoutNameAndText(DESCRIBE_SUBJECT_SYSTEM_PROMPT));
    expect(englishPrompt).toContain("暴力・流血・死・武器による攻撃・性的な表現・差別的な表現・怖がらせる表現・飲酒・喫煙・ギャンブル・危険な行為を、名前と文章に出さない");
    expect(englishPrompt).toContain("商品名・会社名・人名を、名前と文章に使わない");
  });

  it("絵・画面の中の物・フィギュアは、媒体ではなく描かれた物として説明させる (#129)", () => {
    expect(DESCRIBE_SUBJECT_SYSTEM_PROMPT).toContain("描かれた物 (かたどられた物) そのものを被写体とします");
    expect(DESCRIBE_SUBJECT_SYSTEM_PROMPT).toContain("紙・画面・プラスチックなどの媒体ではなく、その物が実物ならどうかで what・materials・size・hardness・temperature・uses・impression を書いてください");
    expect(DESCRIBE_SUBJECT_SYSTEM_PROMPT).toContain("materials は「紙」ではなく「食べ物」");
    // 同じ物を描いた別の絵を同じ被写体にしないため、絵であることと描き方は見分ける手がかりに残させる
    expect(DESCRIBE_SUBJECT_SYSTEM_PROMPT).toContain("同じ物を描いた別の絵と見分ける手がかりとして distinctiveMarks に書いてください");
    // 手がかりに媒体の名前 (紙に描かれた) が残ると、Jev が紙の属性に寄せるため書かせない
    expect(DESCRIBE_SUBJECT_SYSTEM_PROMPT).toContain("紙・画面などの媒体の名前はここにも書かない");
    // 人の絵を人に含めない既存の指示は残す
    expect(DESCRIBE_SUBJECT_SYSTEM_PROMPT).toContain("動物・人形・ぬいぐるみ・人の絵は人に含めない");
  });
});

describe("parseDescribeSubjectOutput", () => {
  const output = {
    description: { what: "マグカップ", colors: [], materials: [], size: "small", hardness: "hard", temperature: "warm", uses: [], impression: [], distinctiveMarks: [] },
    name: "マグモン",
    encyclopediaText: "あたたかい。",
    decoration: { eyeStyle: "round", mouthStyle: "smile", limbStyle: "stubby", auraStyle: "soft", eyeCenterX: 1.4, eyeCenterY: -0.2, eyeScale: 0.5, outlineColorHex: "#112233" },
    containsPerson: false,
  };

  /** `value` を Claude の応答の JSON 文字列にして検査する。言語の既定は、#464 より前からあるテストが前提にしている ja。 */
  const parse = (value: unknown, language: "ja" | "en" = "ja") => parseDescribeSubjectOutput({ text: JSON.stringify(value), language });

  it("装飾の割合を範囲に収める", () => {
    expect(parse(output).decoration).toMatchObject({ eyeCenterX: 1, eyeCenterY: 0, eyeScale: 0.3 });
  });

  it("ja の名前は 2〜9 文字を通し、1 文字と 10 文字で throw する", () => {
    for (const name of ["アオ", "アイウエオカキクケ"]) {
      expect(parse({ ...output, name }).name).toBe(name);
    }
    for (const name of ["ア", "アイウエオカキクケコ"]) {
      expect(() => parse({ ...output, name }), name).toThrow();
    }
  });

  it("名前の長さと色の形式が範囲外なら throw する", () => {
    expect(() => parse({ ...output, name: "ア" })).toThrow();
    expect(() => parse({ ...output, decoration: { ...output.decoration, outlineColorHex: "blue" } })).toThrow();
  });

  it("ja の図鑑の文章は 120 文字まで通し、121 文字で throw する", () => {
    expect(parse({ ...output, encyclopediaText: "あ".repeat(120) }).encyclopediaText).toHaveLength(120);
    expect(() => parse({ ...output, encyclopediaText: "あ".repeat(121) })).toThrow();
  });

  it("en の名前は英字だけの 3〜11 文字を通し、範囲外の長さ・空白・数字・記号・カタカナは throw する (#464)", () => {
    /** 名前を `name` にした英語の応答を en で検査し、名前を返す。 */
    const parseEnglishName = (name: string) => parse({ ...output, name, encyclopediaText: "It keeps tea warm all morning. It hums softly when someone says thank you." }, "en").name;
    for (const name of ["Mugmon", "Mug", "Steamwhistl"]) {
      expect(parseEnglishName(name)).toBe(name);
    }
    for (const name of ["Mu", "Steamwhistle", "Mug Mon", "Mug2", "Mug-mon", "マグモン"]) {
      expect(() => parseEnglishName(name), name).toThrow();
    }
  });

  it("en の図鑑の文章は 240 文字まで通し、241 文字で throw する (#464)", () => {
    const english = { ...output, name: "Mugmon" };
    expect(parse({ ...english, encyclopediaText: "a".repeat(240) }, "en").encyclopediaText).toHaveLength(240);
    expect(() => parse({ ...english, encyclopediaText: "a".repeat(241) }, "en")).toThrow();
  });
});

describe("proposalRangeViolation", () => {
  const proposal = {
    element: { displayName: "ろう", description: "ろうでできた物", colorHex: "#FFEEDD" },
    moves: [
      { displayName: "ろうアタック", power: 40, powerPoints: 30 },
      { displayName: "ろうプレス", power: 70, powerPoints: 15 },
      { displayName: "ろうバースト", power: 110, powerPoints: 5 },
    ],
  };

  it("範囲内の提案は通し、威力が範囲外なら理由を返す", () => {
    expect(proposalRangeViolation(proposal)).toBeUndefined();
    expect(proposalRangeViolation({ ...proposal, moves: [{ ...proposal.moves[0], power: 200 }, proposal.moves[1], proposal.moves[2]] })).toContain("威力");
  });

  it("特殊効果は 1 つ目の技にだけ付けられ、式を検査する", () => {
    const specialEffect = { power: "if(movesFirst, 130, 100)", summary: "先に動くと強い", rule: "先に行動すると威力が上がる", rationale: "ろうは溶ける前に動くと強いため" };
    expect(proposalRangeViolation({ ...proposal, moves: [{ ...proposal.moves[0], specialEffect }, { ...proposal.moves[1], specialEffect: null }, proposal.moves[2]] })).toBeUndefined();
    expect(proposalRangeViolation({ ...proposal, moves: [proposal.moves[0], { ...proposal.moves[1], specialEffect }, proposal.moves[2]] })).toContain("2 つ目の技に特殊効果");
    expect(proposalRangeViolation({ ...proposal, moves: [{ ...proposal.moves[0], specialEffect: { ...specialEffect, power: "if(fast, 130, 100)" } }, proposal.moves[1], proposal.moves[2]] })).toContain("fast");
  });

  it("master から外した布の属性に当たる提案は名前か説明で止め、布の物に近いが布地でまとめない属性は通す", () => {
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "布", description: "布でできた物" } })).toContain("布の属性");
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "ヌノ", description: "やわらかい物" } })).toContain("布の属性");
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "ソフト", description: "織物や繊維が主な素材の物" } })).toContain("布の属性");
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "ファブリック", description: "やわらかい物" } })).toContain("布の属性");
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "毛布", description: "やわらかい物" } })).toContain("布の属性");
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "履物", description: "足にはいて歩く物 (くつ・くつした・スリッパ)" } })).toBeUndefined();
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "海藻", description: "昆布やわかめなどの海の草" } })).toBeUndefined();
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "小物", description: "財布や鍵のような持ち歩く物。分布は広い" } })).toBeUndefined();
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "ペット", description: "いぬのおもちゃや首輪のような物" } })).toBeUndefined();
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "戦術", description: "布陣を組んで攻める物。布教や布石にも使う" } })).toBeUndefined();
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "手当て", description: "湿布や包帯のような物" } })).toBeUndefined();
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "寝具", description: "布団や枕のような物" } })).toBeUndefined();
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "衣", description: "布地でできた服" } })).toContain("布の属性");
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "雑貨", description: "布製の小物" } })).toContain("布の属性");
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "毛糸", description: "毛糸や綿で編んだ柔らかい物" } })).toContain("布の属性");
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "フェルト", description: "やわらかい物" } })).toContain("布の属性");
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "手芸", description: "糸や革で作った物" } })).toContain("布の属性");
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "ニット帽", description: "やわらかい物" } })).toContain("布の属性");
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "家具", description: "ユニットバスや棚のような物" } })).toBeUndefined();
    expect(proposalRangeViolation({ ...proposal, element: { ...proposal.element, displayName: "屋台", description: "綿菓子や糸電話のような遊びの物。皮革は使わない" } })).toBeUndefined();
  });
});
