import { readFileSync } from "node:fs";
import path from "node:path";

import type Anthropic from "@anthropic-ai/sdk";
import { describe, expect, it } from "vitest";

import { createDescribeSubject } from "../../src/generation/claude";
import { type DescribeSubjectOutput, describeSubjectSystemPrompt, type GenerationLanguage } from "../../src/generation/prompts/describe_subject";

/** Claude の返す見本の応答 (見本の写真 01 の説明・装飾に、`name`・`encyclopediaText` を差し替えたもの)。 */
function responseText({ name, encyclopediaText }: { name: string; encyclopediaText: string }): string {
  const descriptions = JSON.parse(readFileSync(path.join(__dirname, "..", "fixtures", "calibration", "descriptions.json"), "utf8")) as Record<string, DescribeSubjectOutput>;
  return JSON.stringify({ ...descriptions["01"], name, encyclopediaText });
}

/** `beta.messages.create` に渡された system を記録し、`text` を返す偽の client で、`language` の被写体の説明を作る。 */
async function describeWithFakeClient({ language, text }: { language: GenerationLanguage; text: string }) {
  const systems: unknown[] = [];
  const client = {
    beta: {
      messages: {
        create: async (body: { system: unknown }) => {
          systems.push(body.system);
          return { stop_reason: "end_turn", content: [{ type: "text", text }], usage: { input_tokens: 1, output_tokens: 1 } };
        },
      },
    },
  } as unknown as Anthropic;
  return { result: createDescribeSubject(() => client)({ cutoutJpeg: Buffer.from("jpeg"), language }), systems };
}

describe("createDescribeSubject (#464)", () => {
  const englishText = `${"It keeps tea warm all morning and hums softly whenever someone says thank you. ".repeat(2)}It naps on the shelf.`;

  it("en では英語のプロンプトで Claude を呼び、日本語の上限 (120 文字) を超える英語の図鑑の文章を通す", async () => {
    expect([...englishText].length).toBeGreaterThan(120);
    expect([...englishText].length).toBeLessThanOrEqual(240);
    const { result, systems } = await describeWithFakeClient({ language: "en", text: responseText({ name: "Mugmon", encyclopediaText: englishText }) });
    expect((await result).output.name).toBe("Mugmon");
    expect(systems).toEqual([describeSubjectSystemPrompt("en")]);
  });

  it("ja では日本語のプロンプトで Claude を呼び、121 文字の図鑑の文章は throw する", async () => {
    const { result, systems } = await describeWithFakeClient({ language: "ja", text: responseText({ name: "マグモン", encyclopediaText: "あ".repeat(121) }) });
    await expect(result).rejects.toThrow();
    expect(systems).toEqual([describeSubjectSystemPrompt("ja")]);
  });

  it("en ではカタカナの名前を throw する", async () => {
    const { result } = await describeWithFakeClient({ language: "en", text: responseText({ name: "マグモン", encyclopediaText: "It keeps tea warm." }) });
    await expect(result).rejects.toThrow();
  });
});
