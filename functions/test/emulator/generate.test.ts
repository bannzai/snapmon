import { createHash, randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import path from "node:path";

import { deleteApp, getApps, initializeApp } from "firebase-admin/app";
import type { Auth } from "firebase-admin/auth";
import { type DocumentReference, FieldValue, type Firestore, getFirestore, Timestamp, type Transaction } from "firebase-admin/firestore";
import { getStorage } from "firebase-admin/storage";
import sharp from "sharp";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";

import type { DescribeSubject, ProposeElement } from "../../src/generation/claude";
import { generationLanguageOf, handleGenerateRequest } from "../../src/generation/generate";
import { type AskJev, type JevQuestion, type JevResponse, JevUnavailableError } from "../../src/generation/jev";
import type { Master } from "../../src/generation/master";
import {
  DAILY_GENERATION_LIMIT_PER_USER,
  DAILY_GENERATION_LIMIT_TOTAL,
  FAILED_STAGE_RETRY_DELAY_SECONDS,
  type GenerationDependencies,
  JUDGE_RETRY_INTERVAL_SECONDS,
  resumeGeneration,
  type ResumeTask,
} from "../../src/generation/pipeline";
import type { DescribeSubjectOutput, GenerationLanguage } from "../../src/generation/prompts/describe_subject";
import type { GenerationRecord, MonsterDocument } from "../../src/generation/records";
import type { AnnotateImage, VisionAnnotation } from "../../src/generation/vision";

// firebase emulators:exec (package.json の test:emulator) の中で実行する。
// generate の本体 (handleGenerateRequest) を Firestore・Storage の Emulator に対して、外部の API (Vision・Claude・Jev) をモックにして呼ぶ。
// モックの呼び出し回数で、同じ要求の 2 回目や再試行が有料の API を呼び直さないことを確かめる。

const projectID = "demo-snapmon";
const app = getApps().find((existing) => existing.name === "generate-test") ?? initializeApp({ projectId: projectID }, "generate-test");
const firestore = getFirestore(app);
const bucket = getStorage(app).bucket("snapmon-prod-storage");
const master = JSON.parse(readFileSync(path.join(__dirname, "..", "..", "..", "assets", "master", "master.json"), "utf8")) as Master;
const descriptions = JSON.parse(readFileSync(path.join(__dirname, "..", "fixtures", "calibration", "descriptions.json"), "utf8")) as Record<string, DescribeSubjectOutput>;
/** 紙に描いた絵の画像に、本番と同じプロンプトで Claude が書いた説明 (fixtures/illustration/LICENSES.md)。 */
const illustrationDescriptions = JSON.parse(readFileSync(path.join(__dirname, "..", "fixtures", "illustration", "descriptions.json"), "utf8")) as Record<string, DescribeSubjectOutput>;

beforeAll(async () => {
  await firestore.doc(`master/${master.version}`).set(master);
});

afterAll(async () => {
  await deleteApp(app);
});

beforeEach(async () => {
  await fetch(`http://127.0.0.1:8080/emulator/v1/projects/${projectID}/databases/(default)/documents`, { method: "DELETE" });
  await firestore.doc(`master/${master.version}`).set(master);
  const [files] = await bucket.getFiles();
  await Promise.all(files.map((file) => file.delete({ ignoreNotFound: true })));
});

/** Auth のユーザーが残っている uid (アカウントを消し終えた uid は含めない)。 */
const authUserUids = new Set(["alice", "bob"]);

/** [authUserUids] の uid だけを残っているユーザーとして返す Auth のモック。 */
const auth = {
  getUser: async (uid: string) => {
    if (!authUserUids.has(uid)) {
      throw Object.assign(new Error("ユーザーが見つかりません"), { code: "auth/user-not-found" });
    }
    return { uid };
  },
} as unknown as Auth;

/** 外部の API のモックと呼び出し回数。 */
interface Mocks {
  calls: { vision: number; describe: number; propose: number; jev: Record<string, number> };
  dependencies: GenerationDependencies;
  enqueued: (ResumeTask & { delaySeconds: number })[];
  /** Claude のモックに渡された名前と図鑑の文章の言語 (呼ばれた順)。 */
  describeLanguages: GenerationLanguage[];
}

/** Jev のモックの答え方。 */
interface JevBehavior {
  /** 同じ被写体の判定の肯定・否定の確率。 */
  dedupe: { same: number; different: number };
  /** 属性の当てはまりの確率 (無い属性は 0.05)。 */
  elementProbabilities: Record<string, number>;
  /** この種類の問いを含むリクエストで Jev が答えない (JevUnavailableError) か。 */
  unavailableFor: Set<"classify" | "dedupe" | "judge">;
}

function createMocks({
  vision = { safeSearchAnnotation: { adult: "VERY_UNLIKELY", violence: "VERY_UNLIKELY", racy: "VERY_UNLIKELY" }, labelAnnotations: [{ description: "Mug", score: 0.9 }] },
  description = descriptions["01"],
  describeOutputs = [],
  jev = {},
  describeFailureCount = 0,
}: {
  vision?: VisionAnnotation;
  description?: DescribeSubjectOutput;
  /** Claude のモックが n 回目 (一時的なエラーで落とした回を除く) に返す応答。無い回は `description` を返す。 */
  describeOutputs?: DescribeSubjectOutput[];
  jev?: Partial<JevBehavior>;
  /** Claude のモックが最初の何回を一時的なエラーで落とすか。 */
  describeFailureCount?: number;
} = {}): Mocks & { jevBehavior: JevBehavior } {
  const jevBehavior: JevBehavior = {
    dedupe: { same: 0.05, different: 0.95 },
    elementProbabilities: { steel: 0.9 },
    unavailableFor: new Set(),
    ...jev,
  };
  const calls: Mocks["calls"] = { vision: 0, describe: 0, propose: 0, jev: {} };
  const enqueued: Mocks["enqueued"] = [];
  const describeLanguages: Mocks["describeLanguages"] = [];
  const annotateImage: AnnotateImage = async () => {
    calls.vision++;
    return vision;
  };
  const describeSubject: DescribeSubject = async ({ language }) => {
    calls.describe++;
    describeLanguages.push(language);
    if (calls.describe <= describeFailureCount) {
      throw new Error("モックの Claude の一時的なエラー");
    }
    return { output: describeOutputs[calls.describe - describeFailureCount - 1] ?? description, usage: { inputTokens: 1500, outputTokens: 700 } };
  };
  const proposeElement: ProposeElement = async () => {
    calls.propose++;
    return {
      output: {
        element: { displayName: "ろう", description: "ろうでできた物", colorHex: "#FFEEDD" },
        moves: [
          { displayName: "ろうアタック", power: 40, powerPoints: 30, rationale: "ろうの塊でぶつかる技" },
          { displayName: "ろうプレス", power: 70, powerPoints: 15, rationale: "溶けたろうで押しつぶす技" },
          { displayName: "ろうバースト", power: 110, powerPoints: 5, rationale: "ろうそくの炎ごとはじける技" },
        ],
      },
      usage: { inputTokens: 800, outputTokens: 200 },
    };
  };
  const askJev: AskJev = async (request) => {
    const names = Object.keys(request.questions);
    const kind = names.includes("category") ? "classify" : names.some((name) => name.startsWith("same__")) ? "dedupe" : names.some((name) => name.startsWith("element__")) ? "judge" : "same_definition";
    calls.jev[kind] = (calls.jev[kind] ?? 0) + 1;
    if (kind !== "same_definition" && jevBehavior.unavailableFor.has(kind)) {
      throw new JevUnavailableError("モックの Jev は答えない");
    }
    const answers: JevResponse["answers"] = {};
    for (const [name, question] of Object.entries(request.questions) as [string, JevQuestion][]) {
      if (question.type === "choice") {
        const choices = Object.keys(question.criteria);
        answers[name] = { type: "choice", choice: choices[0], confidence: 0.9, probabilities: Object.fromEntries(choices.map((choice) => [choice, choice === "tableware" ? 0.8 : 0.01])) };
      } else if (question.type === "score") {
        answers[name] = { type: "score", score: 2, confidence: 0.8, probabilities: Object.fromEntries(question.criteria.map((level) => [level, level === "ふつう" ? 0.8 : 0.05])) };
      } else if (name.startsWith("same__")) {
        answers[name] = { type: "noul", noul: jevBehavior.dedupe.same };
      } else if (name.startsWith("different__")) {
        answers[name] = { type: "noul", noul: jevBehavior.dedupe.different };
      } else if (name.startsWith("element__")) {
        answers[name] = { type: "noul", noul: jevBehavior.elementProbabilities[name.slice("element__".length)] ?? 0.05 };
      } else {
        answers[name] = { type: "noul", noul: 0.05 };
      }
    }
    return { model: "jev-1.13.0", answers, usage: { input_tokens: 1000, output_tokens: 10 } };
  };
  return {
    calls,
    enqueued,
    describeLanguages,
    jevBehavior,
    dependencies: {
      firestore,
      auth,
      bucket,
      annotateImage,
      describeSubject,
      proposeElement,
      askJev,
      enqueueResume: async (task) => {
        enqueued.push(task);
      },
      now: () => new Date(),
    },
  };
}

/** 本人の写真を Storage に置き、generate の data を返す。 */
async function uploadPhoto({ uid, photo }: { uid: string; photo: Buffer }) {
  const requestID = randomUUID();
  const photoPath = `users/${uid}/photos/${requestID}`;
  await bucket.file(photoPath).save(photo, { contentType: "image/jpeg", resumable: false });
  return { requestID, photoPath };
}

function photoFixture(sampleID: string): Buffer {
  return readFileSync(path.join(__dirname, "..", "fixtures", "calibration", "photos", `${sampleID}.jpg`));
}

/** 紙に描いた絵の画像 (fixtures/illustration/)。 */
function illustrationFixture(illustrationName: string): Buffer {
  return readFileSync(path.join(__dirname, "..", "fixtures", "illustration", `${illustrationName}.jpg`));
}

/** 匿名ログインした [uid] の generate の呼び出し (カスタムクレーム無し)。 */
function signedInRequest({ uid, data }: { uid: string; data: unknown }) {
  return { auth: { uid, token: {} } as never, data };
}

async function generationRecord({ uid, requestID }: { uid: string; requestID: string }): Promise<GenerationRecord> {
  return (await firestore.doc(`users/${uid}/generations/${requestID}`).get()).data() as GenerationRecord;
}

/** メソッドを本物の対象に束縛して返す Proxy の get (Firestore と Transaction は private な状態を持ち、Proxy を this にすると動かないため)。 */
function forwardToTarget<T extends object>(target: T, property: string | symbol) {
  const value = Reflect.get(target, property, target);
  return typeof value === "function" ? value.bind(target) : value;
}

/**
 * 生成のレコードに saved を書くトランザクションだけを、本体を実行した後のコミットの前に失敗させる Firestore を返す
 * (保存の段階の書き込みの途中で実行が落ちた状況)。それ以外の読み書きは本物の Firestore に渡す。
 */
function failingSavedCommitFirestore(): Firestore {
  return new Proxy(firestore, {
    get(target, property) {
      if (property !== "runTransaction") {
        return forwardToTarget(target, property);
      }
      return (updateFunction: (transaction: Transaction) => Promise<unknown>) =>
        target.runTransaction(async (transaction) => {
          let writesSaved = false;
          const result = await updateFunction(
            new Proxy(transaction, {
              get(transactionTarget, transactionProperty) {
                if (transactionProperty !== "update") {
                  return forwardToTarget(transactionTarget, transactionProperty);
                }
                return (document: DocumentReference, data: Partial<GenerationRecord>) => {
                  writesSaved ||= document.path.includes("/generations/") && data.status === "saved";
                  return transactionTarget.update(document, data);
                };
              },
            }),
          );
          if (writesSaved) {
            throw new Error("保存の段階のコミットの前に落ちた");
          }
          return result;
        });
    },
  });
}

/**
 * 予約の回数の上限を判定したトランザクション ("exhausted" を返す) のコミットの直後に、`concurrentWrite` を挟む Firestore を返す
 * (上限を判定してから failed を書くまでの間に、予約を持つ古い実行が書き込んだ状況)。それ以外の読み書きは本物の Firestore に渡す。
 */
function writeAfterExhaustedFirestore(concurrentWrite: () => Promise<unknown>): Firestore {
  return new Proxy(firestore, {
    get(target, property) {
      if (property !== "runTransaction") {
        return forwardToTarget(target, property);
      }
      return async (updateFunction: (transaction: Transaction) => Promise<unknown>) => {
        const result = await target.runTransaction(updateFunction);
        if (result === "exhausted") {
          await concurrentWrite();
        }
        return result;
      };
    },
  });
}

describe("generate", () => {
  it("写真から 1 体を保存し、同じ requestID の 2 回目は API を呼ばずに保存済みの結果を返す", async () => {
    const mocks = createMocks();
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    const first = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }));
    expect(first.status).toBe("saved");
    const second = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }));
    expect(second).toEqual(first);
    expect(mocks.calls).toEqual({ vision: 1, describe: 1, propose: 0, jev: { classify: 1, judge: 1 } });

    const monster = (await firestore.doc(`users/alice/monsters/${first.monsterID}`).get()).data() as MonsterDocument;
    expect(monster.definition.name).toBe(descriptions["01"].name);
    expect(monster.definition.elementTypeIDs).toEqual(["steel"]);
    // Lv.1 は自分の属性の段階 1 の技 2 つと、別の属性の段階 1 の技 2 つ (#224)。確率が同じ技・属性の並びは説明文で決まる (#257)
    const startingMoveIDs = monster.definition.learnset.filter((entry) => entry.unlockLevel === 1).map((entry) => entry.moveID);
    expect(startingMoveIDs).toHaveLength(4);
    expect(startingMoveIDs.slice(0, 2).every((moveID) => /^steel_(1[b-g]?|p1)$/.test(moveID))).toBe(true);
    expect(startingMoveIDs.slice(2).every((moveID) => /^[a-z]+_(1[b-g]?|p1)$/.test(moveID) && !moveID.startsWith("steel_"))).toBe(true);
    expect(monster.definition.baseStats).toEqual({ hitPoints: 80, attack: 80, defense: 80, speed: 80, accuracy: 80 });
    expect(monster.categoryIDs[0]).toBe("tableware");
    const [artExists] = await bucket.file(`monsters/${first.monsterID}/art.png`).exists();
    expect(artExists).toBe(true);
    // 中間の切り出し画像は saved で消し、元の写真は本人の図鑑のために残す
    expect((await bucket.file(`users/alice/generations/${data.requestID}/cutout.png`).exists())[0]).toBe(false);
    expect((await bucket.file(data.photoPath).exists())[0]).toBe(true);
    // ロックは外れている
    expect((await firestore.doc("users/alice").get()).get("generationLock")).toBeUndefined();
  });

  it("写真から保存までの間に MaxListenersExceededWarning を出さない (#73)", async () => {
    const warnings: Error[] = [];
    const onWarning = (warning: Error) => {
      if (warning.name === "MaxListenersExceededWarning") {
        warnings.push(warning);
      }
    };
    process.on("warning", onWarning);
    try {
      expect(
        (await handleGenerateRequest(createMocks().dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("01") }) }))).status,
      ).toBe("saved");
      // 警告は process.nextTick で届くため、1 周待ってから数える
      await new Promise(setImmediate);
    } finally {
      process.off("warning", onWarning);
    }
    expect(warnings.map((warning) => warning.message)).toEqual([]);
  });

  it("同じ写真を別の requestID で送ると、新しいレコードを作らず先の結果を返す", async () => {
    const mocks = createMocks();
    const firstData = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    const first = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: firstData }));
    const secondData = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    const second = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: secondData }));
    expect(second).toEqual(first);
    expect(mocks.calls.describe).toBe(1);
    // 使い回した時は、今回置かれた写真 (レコードが無い) を消し、先の生成の写真は残す
    expect((await bucket.file(secondData.photoPath).exists())[0]).toBe(false);
    expect((await bucket.file(firstData.photoPath).exists())[0]).toBe(true);
    // 写真を消した後に同じ要求 ID で再送されても、使い回し先の結果を返す
    expect(await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: secondData }))).toEqual(first);
    // 消し損ねた時のために、消すタスクも積む。タスクはレコードの無い要求の写真だけを消す
    expect(mocks.enqueued).toContainEqual(expect.objectContaining({ requestID: secondData.requestID, purpose: "discard" }));
    await bucket.file(secondData.photoPath).save(photoFixture("01"), { contentType: "image/jpeg", resumable: false });
    await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: secondData.requestID, purpose: "discard" });
    expect((await bucket.file(secondData.photoPath).exists())[0]).toBe(false);
    await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: firstData.requestID, purpose: "discard" });
    expect((await bucket.file(firstData.photoPath).exists())[0]).toBe(true);
  });

  it("同じ被写体の別の写真は、Jev のモックが同じ物と答えると既存のモンスターを返し、属性の判定を呼ばない", async () => {
    const firstMocks = createMocks();
    const first = await handleGenerateRequest(firstMocks.dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("01") }) }));

    const secondMocks = createMocks({ description: descriptions["01b"], jev: { dedupe: { same: 0.9, different: 0.05 } } });
    const secondData = await uploadPhoto({ uid: "alice", photo: photoFixture("01b") });
    const second = await handleGenerateRequest(secondMocks.dependencies, signedInRequest({ uid: "alice", data: secondData }));
    expect(second).toMatchObject({ status: "duplicate", monsterID: first.monsterID });
    expect(secondMocks.calls.jev).toEqual({ classify: 1, dedupe: 1 });
    // 重複の写真は消す
    expect((await bucket.file(secondData.photoPath).exists())[0]).toBe(false);
  });

  it("同じ種類の別の物 (Jev のモックが別の物と答える) は別のモンスターとして保存する", async () => {
    await handleGenerateRequest(createMocks().dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("01") }) }));
    const mocks = createMocks({ description: descriptions["28"] });
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("28") }) }));
    expect(result.status).toBe("saved");
    expect(mocks.calls.jev).toEqual({ classify: 1, dedupe: 1, judge: 1 });
  });

  // Claude と Jev はモックで、答えは fixtures/illustration/result-2026-10-31.json の実測の値を写した。
  // 実際の Claude が紙を素材にしないことはこのテストでは確かめられず、根拠は同じファイルの実測 (documents/game-rules.md「被写体の説明」)
  it("紙に描いたケーキの絵は、紙ではなく描かれたケーキとして説明を保存し、属性もケーキで決まる (#129)", async () => {
    const mocks = createMocks({ description: illustrationDescriptions.strawberry_cake, jev: { elementProbabilities: { sweets: 0.98, fire: 0.65, paper: 0.04 } } });
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: illustrationFixture("strawberry_cake") }) }));
    expect(result.status).toBe("saved");

    const monster = (await firestore.doc(`users/alice/monsters/${result.monsterID}`).get()).data() as MonsterDocument;
    expect(monster.subjectDescription.what).not.toContain("紙");
    expect(monster.subjectDescription.materials).not.toContain("紙");
    expect(monster.subjectDescription.materials).toContain("食べ物");
    expect(monster.definition.elementTypeIDs).toEqual(["sweets", "fire"]);
  });

  it("同じ種類の別の絵 (いちごとチョコレートのケーキ) は別のモンスターとして保存する (#129)", async () => {
    await handleGenerateRequest(
      createMocks({ description: illustrationDescriptions.strawberry_cake }).dependencies,
      signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: illustrationFixture("strawberry_cake") }) }),
    );
    const mocks = createMocks({ description: illustrationDescriptions.chocolate_cake, jev: { dedupe: { same: 0.07, different: 0.94 } } });
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: illustrationFixture("chocolate_cake") }) }));
    expect(result.status).toBe("saved");
    expect(mocks.calls.jev.dedupe).toBe(1);
  });

  it("別のユーザーの同じ被写体は重複にしない (二重登録の防止はユーザー単位)", async () => {
    await handleGenerateRequest(createMocks().dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("01") }) }));
    const mocks = createMocks({ jev: { dedupe: { same: 0.9, different: 0.05 } } });
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "bob", data: await uploadPhoto({ uid: "bob", photo: photoFixture("01") }) }));
    expect(result.status).toBe("saved");
    expect(mocks.calls.jev.dedupe).toBeUndefined();
  });

  it("SafeSearch で拒否される画像は生成せず理由を返し、写真を消す", async () => {
    const mocks = createMocks({ vision: { safeSearchAnnotation: { adult: "VERY_LIKELY" } } });
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }));
    expect(result).toMatchObject({ status: "rejected", rejectionReason: "explicit_content" });
    expect(mocks.calls).toMatchObject({ describe: 0, jev: {} });
    expect((await bucket.file(data.photoPath).exists())[0]).toBe(false);
  });

  it("SafeSearch で拒否した写真の送り直しは使い回さずに Vision に聞き直す (拒否の閾値を変えた後に通るように)", async () => {
    const mocks = createMocks({ vision: { safeSearchAnnotation: { adult: "VERY_LIKELY" } } });
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("01") }) }));
    expect(result).toMatchObject({ status: "rejected", rejectionReason: "explicit_content" });

    const retryMocks = createMocks({ vision: { safeSearchAnnotation: { adult: "LIKELY", violence: "LIKELY", racy: "LIKELY" } } });
    const retried = await handleGenerateRequest(retryMocks.dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("01") }) }));
    expect(retried.status).toBe("saved");
    expect(retryMocks.calls.vision).toBe(1);
  });

  it("顔が写る画像も生成し、人が写っている印を結果とレコードに残す (#198)", async () => {
    const mocks = createMocks({ vision: { safeSearchAnnotation: { adult: "VERY_UNLIKELY" }, faceAnnotations: [{ detectionConfidence: 0.95 }] } });
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }));
    expect(result).toMatchObject({ status: "saved", personDetected: true });
    expect(mocks.calls.describe).toBe(1);
    expect((await generationRecord({ uid: "alice", requestID: data.requestID })).personDetected).toBe(true);
  });

  it("Claude が人が写っていると答えた画像も生成し、人が写っている印を残す (#198)", async () => {
    const mocks = createMocks({ description: { ...descriptions["01"], containsPerson: true } });
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("01") }) }));
    expect(result).toMatchObject({ status: "saved", personDetected: true });
  });

  it("人が写っていない写真の結果には personDetected を付けない", async () => {
    const mocks = createMocks();
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("01") }) }));
    expect(result.status).toBe("saved");
    expect(result).not.toHaveProperty("personDetected");
  });

  it("2026-11-07 より前に顔で拒否した同じ写真の送り直しは、使い回さずに生成する", async () => {
    const mocks = createMocks();
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    const now = Timestamp.fromDate(mocks.dependencies.now());
    await firestore.doc("users/alice/generations/old-face-rejected").set({
      status: "rejected",
      completedStage: "uploaded",
      photoPath: data.photoPath,
      maskPath: null,
      inputKey: `${createHash("sha256").update(photoFixture("01")).digest("hex")}:none`,
      leaseExpiresAt: now,
      leaseToken: "old",
      attemptCount: 1,
      judgeRetryCount: 0,
      rejectionReason: "face_detected",
      createdAt: now,
      updatedAt: now,
    });
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }));
    expect(result).toMatchObject({ requestID: data.requestID, status: "saved" });
    expect(mocks.calls.vision).toBe(1);
  });

  it("写真が無い要求は、理由の分かるエラー (failed-precondition) にする", async () => {
    const requestID = randomUUID();
    await expect(
      handleGenerateRequest(createMocks().dependencies, signedInRequest({ uid: "alice", data: { requestID, photoPath: `users/alice/photos/${requestID}` } })),
    ).rejects.toMatchObject({ code: "failed-precondition" });
  });

  it("マスクの無い写真 (単色の写真を含む) は拒否せず、写真全体を絵にして保存し、マスクの出どころを none と記録する", async () => {
    const mocks = createMocks();
    const uniform = await sharp({ create: { width: 640, height: 480, channels: 3, background: { r: 200, g: 180, b: 150 } } }).jpeg().toBuffer();
    const data = await uploadPhoto({ uid: "alice", photo: uniform });
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }));
    expect(result.status).toBe("saved");
    expect(await generationRecord({ uid: "alice", requestID: data.requestID })).toMatchObject({ maskPath: null, maskSource: "none", cutoutCoverage: 1 });
    const [art] = await bucket.file(`monsters/${result.monsterID}/art.png`).download();
    expect(await sharp(art).metadata()).toMatchObject({ width: 640, height: 480 });
  });

  it("crop で決めた範囲のマスクはその範囲で切り出し、写真全体を範囲にしても拒否しない", async () => {
    const mocks = createMocks();
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    const maskPath = `users/alice/masks/${data.requestID}`;
    const fullMask = await sharp({ create: { width: 64, height: 48, channels: 3, background: "#ffffff" } }).png().toBuffer();
    await bucket.file(maskPath).save(fullMask, { contentType: "image/png", resumable: false });
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: { ...data, maskPath, maskSource: "crop" } }));
    expect(result.status).toBe("saved");
    expect(await generationRecord({ uid: "alice", requestID: data.requestID })).toMatchObject({ maskPath, maskSource: "crop", cutoutCoverage: 1 });
  });

  it("iOS の OS の切り出しのマスクは被写体の部分だけを絵にし、マスクの出どころを ios_subject と記録する", async () => {
    const mocks = createMocks();
    const photo = photoFixture("01");
    const { width, height } = await sharp(photo).metadata();
    const data = await uploadPhoto({ uid: "alice", photo });
    const maskPath = `users/alice/masks/${data.requestID}`;
    const mask = await sharp({ create: { width: width!, height: height!, channels: 3, background: "#000000" } })
      .composite([{ input: { create: { width: Math.round(width! / 2), height: Math.round(height! / 2), channels: 3, background: "#ffffff" } }, left: Math.round(width! / 4), top: Math.round(height! / 4) }])
      .png()
      .toBuffer();
    await bucket.file(maskPath).save(mask, { contentType: "image/png", resumable: false });
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: { ...data, maskPath, maskSource: "ios_subject" } }));
    expect(result.status).toBe("saved");
    const record = await generationRecord({ uid: "alice", requestID: data.requestID });
    expect(record).toMatchObject({ maskSource: "ios_subject" });
    expect(record.cutoutCoverage).toBeCloseTo(0.25, 1);
  });

  it("maskSource がマスクの有無と合わない呼び出しは invalid-argument にする", async () => {
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    const maskPath = `users/alice/masks/${data.requestID}`;
    for (const invalid of [{ ...data, maskPath }, { ...data, maskPath, maskSource: "none" }, { ...data, maskSource: "crop" }, { ...data, maskSource: "server" }]) {
      await expect(handleGenerateRequest(createMocks().dependencies, signedInRequest({ uid: "alice", data: invalid }))).rejects.toMatchObject({ code: "invalid-argument" });
    }
  });

  describe("名前と図鑑の文章の言語 (#464)", () => {
    /** 見本の英語の応答 (説明は日本語のまま、名前と図鑑の文章だけ英語)。 */
    const englishOutput: DescribeSubjectOutput = {
      ...descriptions["01"],
      name: "Mugmon",
      encyclopediaText: "It keeps tea warm all morning. It hums softly whenever someone says thank you.",
    };

    it("generationLanguageOf は ja と地域付きの ja を ja、ほかの言語コードを en、言語の無い要求を ja にし、文字列でない値は undefined を返す", () => {
      expect(generationLanguageOf("ja")).toBe("ja");
      expect(generationLanguageOf("ja-JP")).toBe("ja");
      expect(generationLanguageOf("JA_jp")).toBe("ja");
      expect(generationLanguageOf(undefined)).toBe("ja");
      expect(generationLanguageOf(null)).toBe("ja");
      for (const language of ["en", "en-US", "es", "zh-Hant", "jam", ""]) {
        expect(generationLanguageOf(language), language).toBe("en");
      }
      expect(generationLanguageOf(1)).toBeUndefined();
      expect(generationLanguageOf(["ja"])).toBeUndefined();
    });

    it("英語の端末 (en) とそれ以外の言語 (es) の要求は en で生成し、英語の名前と図鑑の文章を生まれたモンスターに保存する", async () => {
      for (const [uid, language] of [["alice", "en"], ["bob", "es"]] as const) {
        const mocks = createMocks({ description: englishOutput });
        const data = await uploadPhoto({ uid, photo: photoFixture("01") });
        const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid, data: { ...data, language } }));
        expect(result.status).toBe("saved");
        expect(mocks.describeLanguages).toEqual(["en"]);
        expect((await generationRecord({ uid, requestID: data.requestID })).language).toBe("en");
        const monster = (await firestore.doc(`users/${uid}/monsters/${result.monsterID}`).get()).data() as MonsterDocument;
        expect(monster.definition.name).toBe("Mugmon");
        expect(monster.definition.encyclopediaText).toBe("It keeps tea warm all morning. It hums softly whenever someone says thank you.");
        // 被写体の説明は日本語のまま (Jev の閾値を日本語の説明で実測しているため)
        expect(monster.subjectDescription.what).toBe(descriptions["01"].description.what);
      }
    });

    it("ja の要求と、言語を送らない古いアプリの要求は今までどおり ja で生成する", async () => {
      for (const data of [{ ...(await uploadPhoto({ uid: "alice", photo: photoFixture("01") })), language: "ja" }, await uploadPhoto({ uid: "bob", photo: photoFixture("01") })]) {
        const uid = data.photoPath.split("/")[1];
        const mocks = createMocks();
        expect((await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid, data }))).status).toBe("saved");
        expect(mocks.describeLanguages).toEqual(["ja"]);
        expect((await generationRecord({ uid, requestID: data.requestID })).language).toBe("ja");
      }
    });

    it("言語が文字列でない要求は invalid-argument にする", async () => {
      const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
      await expect(handleGenerateRequest(createMocks().dependencies, signedInRequest({ uid: "alice", data: { ...data, language: 1 } }))).rejects.toMatchObject({ code: "invalid-argument" });
    });

    it("2026-12-18 より前に受け付けた言語の無いレコードを再試行で進める時は ja で生成する", async () => {
      const mocks = createMocks({ describeFailureCount: 1 });
      const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
      expect((await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: { ...data, language: "en" } }))).status).toBe("processing");
      await firestore.doc(`users/alice/generations/${data.requestID}`).update({ language: FieldValue.delete() });
      expect((await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "lease" })).status).toBe("saved");
      expect(mocks.describeLanguages).toEqual(["en", "ja"]);
    });

    it("Claude の一時的なエラーの後に再試行のタスクで進める時も、受け付けた時の言語 (en) で生成する", async () => {
      const mocks = createMocks({ description: englishOutput, describeFailureCount: 1 });
      const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
      expect((await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: { ...data, language: "en" } }))).status).toBe("processing");
      expect((await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "lease" })).status).toBe("saved");
      expect(mocks.describeLanguages).toEqual(["en", "en"]);
    });

    it("英語の名前・文章に禁止語があれば作り直させ、2 回とも禁止語なら inappropriate_text で拒否する", async () => {
      const bannedOutput: DescribeSubjectOutput = { ...englishOutput, encyclopediaText: "It drinks beer after it kills the dust." };
      const rejectedMocks = createMocks({ describeOutputs: [bannedOutput, bannedOutput] });
      const rejectedData = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
      expect(await handleGenerateRequest(rejectedMocks.dependencies, signedInRequest({ uid: "alice", data: { ...rejectedData, language: "en" } }))).toMatchObject({
        status: "rejected",
        rejectionReason: "inappropriate_text",
      });
      expect(rejectedMocks.describeLanguages).toEqual(["en", "en"]);
      expect(rejectedMocks.calls.jev).toEqual({});

      const retriedMocks = createMocks({ describeOutputs: [{ ...englishOutput, name: "Pikachu" }, englishOutput] });
      const retriedData = await uploadPhoto({ uid: "bob", photo: photoFixture("01") });
      const saved = await handleGenerateRequest(retriedMocks.dependencies, signedInRequest({ uid: "bob", data: { ...retriedData, language: "en" } }));
      expect(saved.status).toBe("saved");
      expect(retriedMocks.calls.describe).toBe(2);
      expect(((await firestore.doc(`users/bob/monsters/${saved.monsterID}`).get()).data() as MonsterDocument).definition.name).toBe("Mugmon");
    });
  });

  it("Jev が答えない時は pending_judge で保存し、再試行で続きから完了する (Claude を呼び直さない)", async () => {
    const mocks = createMocks({ jev: { unavailableFor: new Set(["judge"]) } });
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    const pending = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }));
    expect(pending.status).toBe("pending_judge");
    expect(await generationRecord({ uid: "alice", requestID: data.requestID })).toMatchObject({ status: "pending_judge", completedStage: "dedupe" });
    expect(mocks.enqueued).toContainEqual({
      uid: "alice",
      requestID: data.requestID,
      purpose: "judge",
      delaySeconds: JUDGE_RETRY_INTERVAL_SECONDS,
      judgeAttempt: 0,
      taskID: `alice-${data.requestID}-judge-0`,
    });
    // 判定待ちの間はロックを外し、同じ uid の別の生成を止めない
    expect((await firestore.doc("users/alice").get()).get("generationLock")).toBeUndefined();

    // 1 回目の再試行でも Jev が答えず、もう一度判定待ちになる
    expect((await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "judge", judgeAttempt: 0 })).status).toBe("pending_judge");
    // 進め終えた回のタスクがもう一度届いても、Jev を呼ばない
    await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "judge", judgeAttempt: 0 });
    expect(mocks.calls.jev.judge).toBe(2);

    mocks.jevBehavior.unavailableFor.clear();
    // 予約切れの引き継ぎのタスクは判定待ちを進めない (1 時間おきの系列を 1 つにするため)
    expect((await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "lease" })).status).toBe("pending_judge");
    const resumed = await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "judge", judgeAttempt: 1 });
    expect(resumed.status).toBe("saved");
    expect(mocks.calls).toMatchObject({ vision: 1, describe: 1, jev: { classify: 1, judge: 3 } });
    expect((await generationRecord({ uid: "alice", requestID: data.requestID })).judgeRetryCount).toBe(2);
  });

  it("Claude の一時的なエラーで落ちた生成は、再試行のタスクが済んだ段階を飛ばして続きから完了する", async () => {
    const mocks = createMocks({ describeFailureCount: 1 });
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    // 再試行に回した生成は、クライアントには処理中として返す (同じ要求 ID で問い合わせ直せばよい)
    expect((await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }))).status).toBe("processing");
    expect(await generationRecord({ uid: "alice", requestID: data.requestID })).toMatchObject({ status: "processing", completedStage: "cutout" });
    expect(mocks.enqueued.at(-1)).toEqual({ uid: "alice", requestID: data.requestID, purpose: "lease", delaySeconds: 60 });

    const resumed = await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "lease" });
    expect(resumed.status).toBe("saved");
    expect(mocks.calls).toMatchObject({ vision: 1, describe: 2 });
    // 引き継いだ実行にも、予約切れを引き継ぐタスクを積む
    expect(mocks.enqueued.filter((task) => task.purpose === "lease" && task.delaySeconds > 600)).toHaveLength(2);
  });

  it("再試行のタスクの中で段階が失敗しても、次のタスクを積んでタスクは成功で終える (Cloud Tasks に再配送させない)", async () => {
    const mocks = createMocks({ describeFailureCount: 2 });
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    expect((await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }))).status).toBe("processing");
    expect((await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "lease" })).status).toBe("processing");
    expect((await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "lease" })).status).toBe("saved");
  });

  it("予約の期限を過ぎて別の実行に引き継がれた後は、古い実行が段階の結果も終了状態も書かない", async () => {
    const mocks = createMocks({ description: { ...descriptions["01"], containsPerson: true } });
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    const describe = mocks.dependencies.describeSubject;
    mocks.dependencies.describeSubject = async (input) => {
      // Claude の応答を待っている間に、引き継いだ実行が保存まで済ませた状態を作る
      await firestore.doc(`users/alice/generations/${data.requestID}`).update({ leaseToken: "taken-over", status: "saved" });
      return describe(input);
    };
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }));
    expect(result.status).toBe("saved");
    expect(await generationRecord({ uid: "alice", requestID: data.requestID })).toMatchObject({ status: "saved", leaseToken: "taken-over" });
  });

  it("後から受け付けて dedupe を済ませた保存前の生成も、先の生成の候補にする", async () => {
    const mocks = createMocks({ jev: { dedupe: { same: 0.9, different: 0.05 }, unavailableFor: new Set(["classify"]) } });
    const earlierData = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    // 先の生成は classify で止まる (dedupe 前)
    expect((await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: earlierData }))).status).toBe("pending_judge");
    // 後の生成は dedupe を済ませて judge で止まる
    mocks.jevBehavior.unavailableFor = new Set(["judge"]);
    const laterData = await uploadPhoto({ uid: "alice", photo: photoFixture("01b") });
    expect((await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: laterData }))).status).toBe("pending_judge");
    expect((await generationRecord({ uid: "alice", requestID: laterData.requestID })).completedStage).toBe("dedupe");
    // 先の生成が再開すると、後の生成を待つ (二重に保存しない)
    mocks.jevBehavior.unavailableFor = new Set();
    expect((await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: earlierData.requestID, purpose: "judge", judgeAttempt: 0 })).status).toBe("pending_judge");
    const later = await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: laterData.requestID, purpose: "judge", judgeAttempt: 0 });
    expect(later.status).toBe("saved");
    expect(await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: earlierData.requestID, purpose: "judge", judgeAttempt: 1 })).toMatchObject({
      status: "duplicate",
      monsterID: later.monsterID,
    });
  });

  it("再試行を待つ処理中の生成と同じ被写体なら、その結果を待ち、保存された後にそのモンスターを返す", async () => {
    const stalledMocks = createMocks();
    const stalledData = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    await handleGenerateRequest(stalledMocks.dependencies, signedInRequest({ uid: "alice", data: stalledData }));
    // 保存の手前で止まった状態 (judge まで済んだ処理中・予約切れ・ロックなし) を作る
    await firestore.doc(`users/alice/generations/${stalledData.requestID}`).update({ status: "processing", completedStage: "judge", leaseExpiresAt: Timestamp.fromMillis(0) });
    const savedMonsterID = (await generationRecord({ uid: "alice", requestID: stalledData.requestID })).monsterID!;
    await firestore.doc(`users/alice/monsters/${savedMonsterID}`).delete();

    const mocks = createMocks({ description: descriptions["01b"], jev: { dedupe: { same: 0.9, different: 0.05 } } });
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01b") });
    expect((await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }))).status).toBe("pending_judge");
    expect(mocks.calls.jev.judge).toBeUndefined();

    expect((await resumeGeneration(stalledMocks.dependencies, { uid: "alice", requestID: stalledData.requestID, purpose: "lease" })).status).toBe("saved");
    const resumed = await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "judge", judgeAttempt: 0 });
    expect(resumed).toMatchObject({ status: "duplicate", monsterID: savedMonsterID });
  });

  it("後から受け付けた保存前の生成は候補にせず、先の生成は待たずに保存へ進む (互いに待ち合わない)", async () => {
    const mocks = createMocks({ jev: { dedupe: { same: 0.9, different: 0.05 }, unavailableFor: new Set(["judge"]) } });
    const earlierData = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    // 先の生成を judge で止め、dedupe の前 (classify まで済んだ状態) に戻す
    expect((await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: earlierData }))).status).toBe("pending_judge");
    await firestore.doc(`users/alice/generations/${earlierData.requestID}`).update({ completedStage: "classify" });
    // 後の生成は先の生成を待つ
    mocks.jevBehavior.unavailableFor = new Set();
    const laterData = await uploadPhoto({ uid: "alice", photo: photoFixture("01b") });
    expect((await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: laterData }))).status).toBe("pending_judge");
    // 先の生成は後の生成を候補にしないため、待たずに保存される
    expect((await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: earlierData.requestID, purpose: "judge", judgeAttempt: 0 })).status).toBe("saved");
  });

  it("保存の後に中間のファイルを消し損ねても saved のままにし、再試行のタスクが消す", async () => {
    const mocks = createMocks();
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    const realBucket = mocks.dependencies.bucket;
    mocks.dependencies.bucket = Object.create(realBucket, {
      file: {
        value: (path: string) =>
          // 本物の File の delete だけを差し替える (File は private フィールドを持ち、Object.create で包むと他のメソッドが動かないため)
          Object.assign(realBucket.file(path), {
            delete: async () => {
              throw new Error("一時的な削除の失敗");
            },
          }),
      },
    });
    expect((await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }))).status).toBe("saved");
    const cutoutPath = `users/alice/generations/${data.requestID}/cutout.png`;
    expect((await bucket.file(cutoutPath).exists())[0]).toBe(true);

    mocks.dependencies.bucket = realBucket;
    await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "lease" });
    expect((await bucket.file(cutoutPath).exists())[0]).toBe(false);
    expect((await bucket.file(data.photoPath).exists())[0]).toBe(true);
  });

  it("保存の段階のコミットの前に落ちても、モンスターとレコードが片方だけにならず、再試行で 1 体だけ保存して絵を残す", async () => {
    const mocks = createMocks();
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    mocks.dependencies.firestore = failingSavedCommitFirestore();
    expect((await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }))).status).toBe("processing");
    const stalled = await generationRecord({ uid: "alice", requestID: data.requestID });
    expect(stalled).toMatchObject({ status: "processing", completedStage: "judge" });
    expect((await firestore.collection("users/alice/monsters").get()).size).toBe(0);
    // ほかの段階の一時的な失敗と同じく、ロックを外して少し後の再試行に回す
    expect((await firestore.doc("users/alice").get()).get("generationLock")).toBeUndefined();
    expect(mocks.enqueued).toContainEqual({ uid: "alice", requestID: data.requestID, purpose: "lease", delaySeconds: FAILED_STAGE_RETRY_DELAY_SECONDS });

    // 予約を切れた扱いにした後に、再試行のタスクが届く
    mocks.dependencies.firestore = firestore;
    expect(await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "lease" })).toMatchObject({
      status: "saved",
      monsterID: stalled.monsterID,
    });
    expect((await firestore.collection("users/alice/monsters").get()).docs.map((document) => document.id)).toEqual([stalled.monsterID]);
    expect((await bucket.file(`monsters/${stalled.monsterID}/art.png`).exists())[0]).toBe(true);
  });

  it("保存の段階で落ち続けて failed になった生成は絵を消し、failed でもモンスターの文書がある生成の絵と元の写真は消さない", async () => {
    const mocks = createMocks();
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    mocks.dependencies.firestore = failingSavedCommitFirestore();
    await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }));
    const stalled = await generationRecord({ uid: "alice", requestID: data.requestID });
    expect((await bucket.file(`monsters/${stalled.monsterID}/art.png`).exists())[0]).toBe(true);
    // 予約を取る回数の上限に達した後に予約が切れる
    await firestore.doc(`users/alice/generations/${data.requestID}`).update({ leaseExpiresAt: Timestamp.fromMillis(0), attemptCount: 4 });
    mocks.dependencies.firestore = firestore;
    expect((await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "lease" })).status).toBe("failed");
    expect((await bucket.file(`monsters/${stalled.monsterID}/art.png`).exists())[0]).toBe(false);

    // モンスターの作成と saved を別々のトランザクションで書いていた版が残し得る、モンスターの文書がある failed のレコード
    const savedData = await uploadPhoto({ uid: "bob", photo: photoFixture("01") });
    const saved = await handleGenerateRequest(createMocks().dependencies, signedInRequest({ uid: "bob", data: savedData }));
    await firestore.doc(`users/bob/generations/${savedData.requestID}`).update({ status: "failed", filesDeleted: FieldValue.delete() });
    await resumeGeneration(mocks.dependencies, { uid: "bob", requestID: savedData.requestID, purpose: "lease" });
    expect((await generationRecord({ uid: "bob", requestID: savedData.requestID })).filesDeleted).toBe(true);
    expect((await bucket.file(`monsters/${saved.monsterID}/art.png`).exists())[0]).toBe(true);
    expect((await bucket.file(savedData.photoPath).exists())[0]).toBe(true);
  });

  it("予約の回数の上限を判定した後に古い実行が saved にした生成は、failed で上書きしない", async () => {
    const mocks = createMocks();
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    const saved = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }));
    const document = firestore.doc(`users/alice/generations/${data.requestID}`);
    // 予約の期限を過ぎて上限に達した処理中のレコード。上限の判定の直後に、古い実行が saved を書く
    await document.update({ status: "processing", completedStage: "judge", leaseExpiresAt: Timestamp.fromMillis(0), attemptCount: 4 });
    mocks.dependencies.firestore = writeAfterExhaustedFirestore(() => document.update({ status: "saved", completedStage: "saved" }));
    expect(await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "lease" })).toMatchObject({
      status: "saved",
      monsterID: saved.monsterID,
    });
    expect((await generationRecord({ uid: "alice", requestID: data.requestID })).status).toBe("saved");
  });

  it("モンスターの文書が既にある処理中の生成は、モンスターを作り直さずに saved にする", async () => {
    const mocks = createMocks();
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    const saved = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }));
    const monster = (await firestore.doc(`users/alice/monsters/${saved.monsterID}`).get()).data();
    // モンスターの作成と saved を別々のトランザクションで書いていた版が残し得る、モンスターだけを作って処理中のまま予約が切れたレコード
    await firestore.doc(`users/alice/generations/${data.requestID}`).update({
      status: "processing",
      completedStage: "judge",
      leaseExpiresAt: Timestamp.fromMillis(0),
      filesDeleted: FieldValue.delete(),
    });
    expect(await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "lease" })).toMatchObject({
      status: "saved",
      monsterID: saved.monsterID,
    });
    expect((await firestore.collection("users/alice/monsters").get()).docs.map((document) => document.id)).toEqual([saved.monsterID]);
    expect((await firestore.doc(`users/alice/monsters/${saved.monsterID}`).get()).data()).toEqual(monster);
  });

  it("同じ被写体の相手の生成が失敗したら、待っていた生成は保存に進む", async () => {
    const otherData = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    await handleGenerateRequest(createMocks().dependencies, signedInRequest({ uid: "alice", data: otherData }));
    await firestore.doc(`users/alice/generations/${otherData.requestID}`).update({ status: "pending_judge" });
    const savedMonsterID = (await generationRecord({ uid: "alice", requestID: otherData.requestID })).monsterID!;
    await firestore.doc(`users/alice/monsters/${savedMonsterID}`).delete();

    const mocks = createMocks({ description: descriptions["01b"], jev: { dedupe: { same: 0.9, different: 0.05 } } });
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01b") });
    expect((await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }))).status).toBe("pending_judge");
    await firestore.doc(`users/alice/generations/${otherData.requestID}`).update({ status: "failed" });
    expect((await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "judge", judgeAttempt: 0 })).status).toBe("saved");
  });

  it("受け付けた後に写真が差し替えられたら、差し替えた写真を検査せずに使わず failed にする", async () => {
    const mocks = createMocks();
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    mocks.dependencies.annotateImage = async () => {
      mocks.calls.vision++;
      await bucket.file(data.photoPath).save(photoFixture("28"), { contentType: "image/jpeg", resumable: false });
      return { safeSearchAnnotation: { adult: "VERY_UNLIKELY" } };
    };
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }));
    expect(result.status).toBe("failed");
    expect(mocks.calls).toMatchObject({ describe: 0 });
    // failed の写真 (検査を通っていない) も消す
    expect((await bucket.file(data.photoPath).exists())[0]).toBe(false);
  });

  it("拒否した写真を消し損ねても、再試行のタスクが消して記録する", async () => {
    const mocks = createMocks({ vision: { safeSearchAnnotation: { adult: "VERY_LIKELY" } } });
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    const realBucket = mocks.dependencies.bucket;
    // 削除だけが失敗するバケット
    mocks.dependencies.bucket = Object.create(realBucket, {
      file: {
        value: (path: string) =>
          // 本物の File の delete だけを差し替える (File は private フィールドを持ち、Object.create で包むと他のメソッドが動かないため)
          Object.assign(realBucket.file(path), {
            delete: async () => {
              throw new Error("一時的な削除の失敗");
            },
          }),
      },
    });
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }));
    expect(result).toMatchObject({ status: "rejected" });
    expect((await bucket.file(data.photoPath).exists())[0]).toBe(true);
    expect(mocks.enqueued.at(-1)).toMatchObject({ purpose: "lease" });

    mocks.dependencies.bucket = realBucket;
    await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "lease" });
    expect((await bucket.file(data.photoPath).exists())[0]).toBe(false);
    expect((await generationRecord({ uid: "alice", requestID: data.requestID })).filesDeleted).toBe(true);
  });

  it("判定待ちの再試行が上限を超えたら failed にする", async () => {
    const mocks = createMocks({ jev: { unavailableFor: new Set(["classify"]) } });
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }));
    await firestore.doc(`users/alice/generations/${data.requestID}`).update({ judgeRetryCount: 24 });
    expect((await resumeGeneration(mocks.dependencies, { uid: "alice", requestID: data.requestID, purpose: "judge", judgeAttempt: 24 })).status).toBe("failed");
  });

  it("どの属性にも当てはまらない時は、Claude の提案から新しい属性を版付きで definitions に保存して使う", async () => {
    const mocks = createMocks({ jev: { elementProbabilities: {} } });
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("18") }) }));
    expect(result.status).toBe("saved");
    expect(mocks.calls.propose).toBe(1);
    const monster = (await firestore.doc(`users/alice/monsters/${result.monsterID}`).get()).data() as MonsterDocument;
    const [elementTypeID] = monster.definition.elementTypeIDs;
    expect(monster.definitionIDs).toEqual([elementTypeID]);
    const definition = (await firestore.doc(`definitions/${elementTypeID}`).get()).data()!;
    expect(definition).toMatchObject({ version: 1, elementTypes: [{ id: elementTypeID, displayName: "ろう" }] });
    expect(definition.moves.map((move: { rationale?: string }) => move.rationale)).toEqual(["ろうの塊でぶつかる技", "溶けたろうで押しつぶす技", "ろうそくの炎ごとはじける技"]);
    // その場で作った属性は段階 1 の技を 1 つしか持たないため、Lv.1 の残りを master の別の属性の段階 1 の技で埋める (確率が同じ属性の並びは説明文で決まる。#257)
    expect(monster.definition.learnset[0]).toEqual({ moveID: `${elementTypeID}_1`, unlockLevel: 1 });
    expect(
      monster.definition.learnset.slice(1, 4).every((entry) => entry.unlockLevel === 1 && /^[a-z]+_(1[b-g]?|p1)$/.test(entry.moveID)),
    ).toBe(true);
    // 自分の属性に Lv.2 から Lv.5 で覚えられる技が無いため、その 4 レベルも master の別の属性の段階 1 の技で 1 つずつ埋める (#345)
    expect(monster.definition.learnset.slice(4, 8).map((entry) => entry.unlockLevel)).toEqual([2, 3, 4, 5]);
    expect(monster.definition.learnset.slice(4, 8).every((entry) => /^[a-z]+_(1[b-g]?|p1)$/.test(entry.moveID))).toBe(true);
    expect(new Set(monster.definition.learnset.map((entry) => entry.moveID)).size).toBe(monster.definition.learnset.length);
    expect(monster.definition.learnset.slice(8)).toEqual([
      { moveID: `${elementTypeID}_2`, unlockLevel: 15 },
      { moveID: `${elementTypeID}_3`, unlockLevel: 100 },
    ]);
    expect((await firestore.doc("definitionCounters/global").get()).data()).toEqual({ elementCount: 1, moveCount: 3 });
  });

  it("rationale を足す前に保存した提案 (技の根拠が無い) でも、根拠の項目を省いて definitions に保存する", async () => {
    const mocks = createMocks({ jev: { elementProbabilities: {} } });
    // 判定待ちの再試行は生成のレコードの elementProposal を読み直して使うため、根拠の無い提案を返すモックで同じ入力を作る
    mocks.dependencies.proposeElement = async () => ({
      output: {
        element: { displayName: "ろう", description: "ろうでできた物", colorHex: "#FFEEDD" },
        moves: [
          { displayName: "ろうアタック", power: 40, powerPoints: 30 },
          { displayName: "ろうプレス", power: 70, powerPoints: 15 },
          { displayName: "ろうバースト", power: 110, powerPoints: 5 },
        ],
      },
      usage: { inputTokens: 800, outputTokens: 200 },
    });
    const result = await handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("18") }) }));
    expect(result.status).toBe("saved");
    expect(
      (await firestore.doc(`definitions/${((await firestore.doc(`users/alice/monsters/${result.monsterID}`).get()).data() as MonsterDocument).definition.elementTypeIDs[0]}`).get()).data()!.moves.map((move: Record<string, unknown>) => "rationale" in move)).toEqual([false, false, false]);
  });
});

describe("generate の上限と検査", () => {
  const today = new Intl.DateTimeFormat("sv-SE", { timeZone: "Asia/Tokyo" }).format(new Date());

  it("uid ごとの 1 日の上限を超えると生成せず、受け付けなかった写真は後のタスクが消す", async () => {
    await firestore.doc("users/alice").set({ dailyGeneration: { date: today, count: DAILY_GENERATION_LIMIT_PER_USER } }, { merge: true });
    const mocks = createMocks();
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    await expect(handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }))).rejects.toMatchObject({ code: "resource-exhausted" });
    expect(mocks.calls.vision).toBe(0);
    const [task] = mocks.enqueued;
    expect(task).toMatchObject({ requestID: data.requestID, purpose: "lease" });
    await resumeGeneration(mocks.dependencies, task);
    expect((await bucket.file(data.photoPath).exists())[0]).toBe(false);
  });

  it("uid ごとの上限に当たった時は details に無料の上限の値とチケットの残高を返す", async () => {
    await firestore.doc("users/alice").set({ dailyGeneration: { date: today, count: DAILY_GENERATION_LIMIT_PER_USER }, generationTickets: 0 }, { merge: true });
    await expect(
      handleGenerateRequest(createMocks().dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("01") }) })),
    ).rejects.toMatchObject({
      code: "resource-exhausted",
      details: { reason: "daily_limit_per_user", freeDailyGenerationLimit: DAILY_GENERATION_LIMIT_PER_USER, generationTickets: 0 },
    });
  });

  it("uid ごとの上限の後もチケットがあれば 1 枚使って生成し、使ったことをレコードに残す", async () => {
    await firestore.doc("users/alice").set({ dailyGeneration: { date: today, count: DAILY_GENERATION_LIMIT_PER_USER }, generationTickets: 2 }, { merge: true });
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    expect((await handleGenerateRequest(createMocks().dependencies, signedInRequest({ uid: "alice", data }))).status).toBe("saved");
    const user = (await firestore.doc("users/alice").get()).data()!;
    expect(user.generationTickets).toBe(1);
    expect(user.dailyGeneration).toEqual({ date: today, count: DAILY_GENERATION_LIMIT_PER_USER + 1 });
    expect((await generationRecord({ uid: "alice", requestID: data.requestID })).usedGenerationTicket).toBe(true);
  });

  it("無料の回数が残っている間はチケットを使わない", async () => {
    await firestore.doc("users/alice").set({ dailyGeneration: { date: today, count: DAILY_GENERATION_LIMIT_PER_USER - 1 }, generationTickets: 2 }, { merge: true });
    const data = await uploadPhoto({ uid: "alice", photo: photoFixture("01") });
    expect((await handleGenerateRequest(createMocks().dependencies, signedInRequest({ uid: "alice", data }))).status).toBe("saved");
    expect((await firestore.doc("users/alice").get()).get("generationTickets")).toBe(2);
    expect((await generationRecord({ uid: "alice", requestID: data.requestID })).usedGenerationTicket).toBeUndefined();
  });

  it("全体の上限に達した時はチケットがあっても生成せず、チケットも減らさない", async () => {
    await firestore.doc("users/alice").set({ dailyGeneration: { date: today, count: DAILY_GENERATION_LIMIT_PER_USER }, generationTickets: 2 }, { merge: true });
    await firestore.doc(`generationDailyCounts/${today}`).set({ count: DAILY_GENERATION_LIMIT_TOTAL });
    await expect(
      handleGenerateRequest(createMocks().dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("01") }) })),
    ).rejects.toMatchObject({ code: "resource-exhausted", details: { reason: "daily_limit_total" } });
    expect((await firestore.doc("users/alice").get()).get("generationTickets")).toBe(2);
  });

  it("前日の回数は数えない", async () => {
    await firestore.doc("users/alice").set({ dailyGeneration: { date: "2000-01-01", count: DAILY_GENERATION_LIMIT_PER_USER } }, { merge: true });
    const result = await handleGenerateRequest(createMocks().dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("01") }) }));
    expect(result.status).toBe("saved");
    expect((await firestore.doc("users/alice").get()).get("dailyGeneration")).toEqual({ date: today, count: 1 });
  });

  it("プロジェクト全体の 1 日の上限を超えると生成しない", async () => {
    await firestore.doc(`generationDailyCounts/${today}`).set({ count: DAILY_GENERATION_LIMIT_TOTAL });
    const mocks = createMocks();
    await expect(
      handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("01") }) })),
    ).rejects.toMatchObject({ code: "resource-exhausted" });
  });

  it("同じ uid の別の生成が進んでいる間は受け付けない", async () => {
    await firestore.doc("users/alice").set({ generationLock: { requestID: randomUUID(), expiresAt: Timestamp.fromMillis(Date.now() + 60_000) } }, { merge: true });
    await expect(
      handleGenerateRequest(createMocks().dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("01") }) })),
    ).rejects.toMatchObject({ code: "failed-precondition" });
  });

  it("ログインしていない呼び出しと、他人の写真のパスを弾く", async () => {
    const mocks = createMocks();
    const data = await uploadPhoto({ uid: "bob", photo: photoFixture("01") });
    await expect(handleGenerateRequest(mocks.dependencies, { data } as never)).rejects.toMatchObject({ code: "unauthenticated" });
    await expect(handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data }))).rejects.toMatchObject({ code: "invalid-argument" });
    expect(mocks.calls.vision).toBe(0);
  });

  it("users/{uid} の無い初めて生成するユーザーも生成でき、生成が users/{uid} を作る", async () => {
    expect((await firestore.doc("users/alice").get()).exists).toBe(false);
    const result = await handleGenerateRequest(createMocks().dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("01") }) }));
    expect(result.status).toBe("saved");
    expect((await firestore.doc("users/alice").get()).exists).toBe(true);
  });

  it("アカウントを消し終えた uid (Auth のユーザーも users/{uid} も無い) は生成せず、users/{uid} を作り直さない", async () => {
    const mocks = createMocks();
    const data = await uploadPhoto({ uid: "carol", photo: photoFixture("01") });
    await expect(handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "carol", data }))).rejects.toMatchObject({
      code: "failed-precondition",
      details: { reason: "account_not_found" },
    });
    expect(mocks.calls.vision).toBe(0);
    expect((await firestore.doc("users/carol").get()).exists).toBe(false);
  });

  it("削除の印のある uid は生成しない", async () => {
    await firestore.doc("users/alice").set({ accountDeletionStartedAt: Timestamp.now() }, { merge: true });
    const mocks = createMocks();
    await expect(
      handleGenerateRequest(mocks.dependencies, signedInRequest({ uid: "alice", data: await uploadPhoto({ uid: "alice", photo: photoFixture("01") }) })),
    ).rejects.toMatchObject({ code: "failed-precondition", details: { reason: "account_deletion_in_progress" } });
    expect(mocks.calls.vision).toBe(0);
  });
});
