// 生成の状態遷移のレコード (`users/{uid}/generations/{requestID}`) と、生まれたモンスター (`users/{uid}/monsters/{monsterID}`) の形。
// 段階と終了状態は documents/adr/0001-tech-stack.md「サーバーコード」の行。

import type { Timestamp } from "firebase-admin/firestore";

import type { ClaudeUsage } from "./claude";
import type { LearnsetEntry, MonsterStats } from "./monster_stats";
import type { DescribeSubjectOutput, GenerationLanguage, MonsterDecoration, SubjectDescription } from "./prompts/describe_subject";
import type { ProposeElementOutput } from "./prompts/propose_element";
import type { RejectionReason } from "./vision";

/** 済んだ段階。順に進み、再試行は最後に済んだ段階の次から始める。 */
export const GENERATION_STAGES = ["uploaded", "safesearch", "cutout", "claude", "classify", "dedupe", "judge", "saved"] as const;

/** 生成の段階。 */
export type GenerationStage = (typeof GENERATION_STAGES)[number];

/** クライアントが送るマスクの出どころ (`generate` の data の `maskSource`) と、マスクを送らなかった時の `none`。 */
export const MASK_SOURCES = ["ios_subject", "crop", "none"] as const;

/** マスクの出どころ。 */
export type MaskSource = (typeof MASK_SOURCES)[number];

/** 生成の状態。processing と pending_judge 以外は終了状態で、以後変わらない。 */
export type GenerationStatus = "processing" | "pending_judge" | "saved" | "duplicate" | "rejected" | "failed";

/** 終了状態。 */
export const TERMINAL_GENERATION_STATUSES: GenerationStatus[] = ["saved", "duplicate", "rejected", "failed"];

/** 生成の状態遷移のレコード。 */
export interface GenerationRecord {
  /** 状態。 */
  status: GenerationStatus;
  /** 最後に済んだ段階。 */
  completedStage: GenerationStage;
  /** 元の写真の Storage のパス。 */
  photoPath: string;
  /** クライアントが送ったマスクの Storage のパス。無ければ null (写真全体を切り出した絵にする)。 */
  maskPath: string | null;
  /**
   * マスクの出どころ。ios_subject: iOS の OS の切り出し、crop: ユーザーが crop で決めた範囲、none: マスク無し (写真全体)。
   * 受け付けた時に記録する。server (サーバーの IS-Net の自動のマスク) は 2026-10-28 より前の生成のレコードにだけあり、
   * 受け付けた時ではなく cutout の段階で記録していたため、その前に止まったレコードには無い。
   */
  maskSource?: MaskSource | "server";
  /** 画像のハッシュとマスクのハッシュ (マスク無しは `none`。2026-10-28 より前のサーバーの自動のマスクは `auto`) の組 (補助キー)。同じ組の生成は結果を使い回す。 */
  inputKey: string;
  /** 処理の予約の期限。期限までは別の実行が同じレコードを処理しない。 */
  leaseExpiresAt: Timestamp;
  /** 今の予約のトークン。予約を取るたびに変わり、古い実行が引き継がれた後の結果を書かないための照合に使う。 */
  leaseToken: string;
  /** 予約を取った回数 (呼び出しと、期限切れの引き継ぎ)。上限を超えたら failed にする。 */
  attemptCount: number;
  /** 判定待ちから再試行した回数。 */
  judgeRetryCount: number;
  /**
   * 1 日の無料の回数を使い切った後に、生成チケットを 1 枚使って受け付けた生成か。受け付けた時に記録する。
   * 生成が拒否・失敗・重複で終わってもチケットは戻さない (無料の回数と同じ扱い。DIRECTION.md「決めたこと」2026-11-07 の行)。
   */
  usedGenerationTicket?: boolean;
  /**
   * 名前と図鑑の文章を書く言語。受け付けた時に `generate` の data の `language` から決めて記録する (claude の段階は再試行のタスクからも
   * 動き、要求の data を持たないため)。2026-12-18 より前のレコードには無く、ja と同じに扱う。
   */
  language?: GenerationLanguage;
  /** 終わった生成の要らなくなったファイル (pipeline.ts の deleteDiscardedFiles) を消し終えたか。消し残しは再試行のタスクが消す。 */
  filesDeleted?: boolean;
  /** rejected の理由。 */
  rejectionReason?: RejectionReason;
  /** failed の理由 (ログと調査のため)。 */
  failureMessage?: string;
  /**
   * 写真に人が写っていると判定したか (Vision が顔を検出したか、Claude が人が写っていると答えた)。生成は止めず、クライアントが
   * 生まれた時に注意を出す (DIRECTION.md「決めたこと」2026-11-07 の #198 の行)。safesearch の段階で書き、claude の段階で足す。
   */
  personDetected?: boolean;
  /** Cloud Vision のラベル。 */
  visionLabels?: string[];
  /** 切り出した画像 (中間) の Storage のパス。saved の後は消す。 */
  cutoutPath?: string;
  /** 被写体の面積が写真に占める割合。 */
  cutoutCoverage?: number;
  /** Claude が返した説明・名前・文章・装飾。 */
  subject?: DescribeSubjectOutput;
  /** 説明を正規化した JSON 文字列。個体値の seed と同じ被写体の判定に使う。 */
  subjectDescriptionText?: string;
  /** Claude の使用量 (呼び出しごと)。原価の実測のため残す。 */
  claudeUsages?: ClaudeUsage[];
  /** Jev の入力トークン数の合計。原価の実測のため残す。 */
  jevInputTokens?: number;
  /** 判定に使った master の版。 */
  masterVersion?: number;
  /** 物の分類の上位 3 件。 */
  categoryIDs?: string[];
  /** 新しい属性の提案 (Jev が答えずに判定待ちになっても、再試行で Claude を呼び直さないため残す)。 */
  elementProposal?: ProposeElementOutput;
  /** judge の段階で決めた、生まれるモンスターの値。 */
  judgement?: {
    elementTypeIDs: string[];
    learnset: LearnsetEntry[];
    baseStats: MonsterStats;
    individualValues: MonsterStats;
    definitionIDs: string[];
  };
  /** saved なら生まれたモンスター、duplicate なら同じ被写体の既存のモンスターの ID。 */
  monsterID?: string;
  /** 作った時刻。 */
  createdAt: Timestamp;
  /** 最後に書いた時刻。 */
  updatedAt: Timestamp;
}

/** `users/{uid}/monsters/{monsterID}` に保存するモンスター。`definition` は Dart の `MonsterDefinition.fromJson` が読む形。 */
export interface MonsterDocument {
  /** 生まれた時に決まる部分。 */
  definition: {
    id: string;
    sourcePhotoReference: string;
    name: string;
    encyclopediaText: string;
    elementTypeIDs: string[];
    learnset: LearnsetEntry[];
    baseStats: MonsterStats;
    individualValues: MonsterStats;
    statCalculationVersion: number;
    masterVersion: number;
  };
  /** レベル。 */
  level: number;
  /** 戦ったバトルの回数の累計。 */
  experience: number;
  /** 切り出した被写体の画像の Storage のパス (`monsters/{monsterID}/art.png`)。 */
  artPath: string;
  /** 装飾のパラメータ。 */
  decoration: MonsterDecoration;
  /** 装飾の描画の版。 */
  decorationVersion: number;
  /** 被写体の説明 (同じ被写体の判定の比較に使う)。 */
  subjectDescription: SubjectDescription;
  /** 物の分類の上位 3 件 (同じ被写体の判定の候補の絞り込みに使う)。 */
  categoryIDs: string[];
  /** 参照するその場で作った定義の ID。 */
  definitionIDs: string[];
  /** 生まれた生成の requestID。 */
  generationRequestID: string;
  /**
   * Action Card で覚えさせた技の ID (覚えさせた順)。teachActionCardMove・forgetActionCardMove (action_cards.ts) が書き、生成では作らない。
   * 無ければ覚えさせた技は無い。技の枠の決め方は action_card_rules.ts の equippedMoveIDs。
   */
  actionCardMoveIDs?: string[];
  /**
   * 対戦の前に選んだ技の ID (枠の順。1 つ以上 MAXIMUM_EQUIPPED_MOVE_COUNT 個以下)。selectMonsterMoves (monster_moves.ts) が書き、生成では作らない。
   * 無ければ技を選んでいない。技の枠の決め方は action_card_rules.ts の equippedMoveIDs。
   */
  selectedMoveIDs?: string[];
  /** 生まれた時刻。 */
  createdAt: Timestamp;
}

/** callable と再試行が返す結果。 */
export interface GenerationResult {
  /** 生成の要求 ID。 */
  requestID: string;
  /** 状態。 */
  status: GenerationStatus;
  /** saved・duplicate の時のモンスターの ID。 */
  monsterID?: string;
  /** rejected の理由。 */
  rejectionReason?: RejectionReason;
  /** 写真に人が写っていると判定したか ([GenerationRecord.personDetected])。true の時だけ付ける。 */
  personDetected?: boolean;
}

/** レコードから、クライアントに返す結果を作る。 */
export function generationResult({ requestID, record }: { requestID: string; record: GenerationRecord }): GenerationResult {
  return {
    requestID,
    status: record.status,
    ...(record.monsterID ? { monsterID: record.monsterID } : {}),
    ...(record.rejectionReason ? { rejectionReason: record.rejectionReason } : {}),
    ...(record.personDetected ? { personDetected: true } : {}),
  };
}

/** 説明を、キーの順を固定した JSON 文字列にする (同じ説明からは同じ文字列 = 同じ個体値の seed になるように)。 */
export function canonicalDescriptionText(description: SubjectDescription): string {
  const sortKeys = (value: unknown): unknown =>
    Array.isArray(value)
      ? value.map(sortKeys)
      : value && typeof value === "object"
        ? Object.fromEntries(Object.entries(value as Record<string, unknown>).sort(([left], [right]) => left.localeCompare(right)).map(([key, item]) => [key, sortKeys(item)]))
        : value;
  return JSON.stringify(sortKeys(description));
}
