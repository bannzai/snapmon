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
