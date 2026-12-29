import assert from "node:assert/strict";
import test from "node:test";
import { splitSpeechChunks, spokenText } from "../lib/text.mjs";

test("spokenText strips fenced code, links, HTML, tables, lists, and emphasis", () => {
  const raw = [
    "# Export Guide",
    "",
    "Click [Export PDF](https://example.com/export) and check `File.pdf`.",
    "![Icon](icon.png)",
    "<b>Note:</b> **bold** _italic_ ~~strike~~",
    "",
    "| Action | Key |",
    "| --- | --- |",
    "| Save | Cmd+S |",
    "",
    "- [x] First step",
    "2. Second step",
    "> Quoted tip",
    "```bash",
    "rm -rf /tmp/ignored",
    "```",
    "~~~js",
    "console.log(1);",
    "~~~",
  ].join("\n");

  const out = spokenText(raw);
  assert.equal(
    out,
    "Export Guide Click Export PDF and check File.pdf. Icon Note: bold italic strike , Action , Key , , Save , Cmd+S , First step Second step Quoted tip",
  );
  assert.ok(!out.includes("rm -rf"));
  assert.ok(!out.includes("console.log"));
  assert.ok(!out.includes("https://"));
});

test("splitSpeechChunks respects EN default 220 char limit on sentence boundaries", () => {
  const s1 = "First sentence is intentionally descriptive so the chunker can group it with the next sentence properly.";
  const s2 = "Second sentence stays inside the same chunk when the combined length remains within two hundred twenty characters.";
  const s3 = "Third sentence pushes past the default limit and should move cleanly into its own chunk.";
  const chunks = splitSpeechChunks(`${s1} ${s2} ${s3}`, "en");
  assert.equal(chunks.length, 2);
  assert.ok(chunks[0].length <= 220);
  assert.ok(chunks[1].length <= 220);
  assert.equal(chunks[1], s3);
});

test("splitSpeechChunks respects KO 90 char limit and ZH 50 char limit", () => {
  const koText = "첫 번째 문장은 테스트를 위해 충분히 길게 작성했습니다. 두 번째 문장은 아흔 글자 제한을 넘기도록 조금 더 길게 작성합니다. 세 번째 문장도 잘 분리되는지 확인합니다.";
  const koChunks = splitSpeechChunks(koText, "ko-KR");
  assert.ok(koChunks.length >= 2);
  for (const chunk of koChunks) {
    assert.ok(chunk.length <= 90, `KO chunk exceeded 90 chars: ${chunk.length}`);
  }

  const zhText = "这是一段用于测试中文分句限制的长文本。每句话都应该在五十个字符以内完成拆分，避免单次合成过长导致延迟增加。最后再加一句确认边界。";
  const zhChunks = splitSpeechChunks(zhText, "zh-CN");
  assert.ok(zhChunks.length >= 2);
  for (const chunk of zhChunks) {
    assert.ok(chunk.length <= 50, `ZH chunk exceeded 50 chars: ${chunk.length}`);
  }
});

test("splitSpeechChunks splits an oversized single ZH sentence without spaces", () => {
  const longZh = "甲乙丙丁".repeat(20);
  const chunks = splitSpeechChunks(longZh, "zh");
  assert.equal(chunks.length, 2);
  assert.equal(chunks[0].length, 50);
  assert.equal(chunks[1].length, 30);
  assert.equal(chunks.join(""), longZh);
});
