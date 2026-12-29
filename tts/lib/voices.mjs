import { createHash } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { gunzipSync } from "node:zlib";
import { DEFAULT_RATE, MAX_RATE, MIN_RATE } from "./protocol.mjs";

export const TTS_MODEL_BASE_URL = "https://huggingface.co/brevitech/neutts-mini-1-web/resolve/main/";
export const DEFAULT_VOICE_ID = "amelia";

export const VENDOR_ASSETS = Object.freeze({
  runtime: Object.freeze({
    file: "neutts-web.mjs",
    bytes: 63_775,
    sha256: "1c36ea0e5718971cc8ee16a4d65a3421b511c972df5962b34a42112cc4c841a2",
  }),
  wasm: Object.freeze({
    file: "neutts-web.wasm",
    bytes: 6_009_927,
    sha256: "ea488a7ad3733ed4e4f94b59c30ce657dbbdf06a5f97a1d3c9856f8b781a61d1",
  }),
  license: Object.freeze({
    file: "LICENSE.neutts",
    bytes: 11_078,
    sha256: "bd94b97b12bd2f5f70a2d54b51e74a4a9cc057f18684f51492b51f2a8fef2fe9",
  }),
  notices: Object.freeze({
    file: "THIRD_PARTY_NOTICES.neutts.md",
    bytes: 63_391,
    sha256: "33415dde15f4f1ddaf701138dd5f83cfc2cf56be1609d281b3e08c506a531ff1",
  }),
});

export const TTS_MODEL_ASSETS = Object.freeze({
  backbone: Object.freeze({
    file: "neutts-backbone-q8_0.gguf",
    bytes: 54_083_840,
    sha256: "03385d49ed39ff33cb560cb996b4d687c2bd504d9f9cc4bc1e829ee6deb7c119",
  }),
  decoder: Object.freeze({
    file: "neutts-decoder-q8_0.gguf",
    bytes: 24_452_704,
    sha256: "3d08dd4dc9ba827b15aa14dc6e3f84bf5fee78d72f4e70ceb204090025bdc72d",
  }),
  zhG2p: Object.freeze({
    file: "zh_g2p.bin.gz",
    bytes: 4_884_685,
    sha256: "b14c0e672cf3c17425fcc1fd390e50ec93907f293b28c916b35e287bc27963af",
    gzipped: true,
    optional: true,
  }),
});

export const TTS_VOICES = Object.freeze([
  {
    id: "amelia",
    label: "Amelia (EN)",
    language: "en",
    transcript: "It is part of the National Underground Railroad Network",
    asset: { file: "voices/amelia.mtv", bytes: 88_376, sha256: "70269ae8443989c559e65ff56c9d2e30bc9dd5f64bd411f4cc375f782011a48e" },
    license: "CC0-1.0",
    source: "Mozilla Common Voice",
  },
  {
    id: "oscar",
    label: "Oscar (EN)",
    language: "en",
    transcript: "Bitcoin mining can be done with graphics cards",
    asset: { file: "voices/oscar.mtv", bytes: 92_468, sha256: "f6f6fb0b23b112ea6f15754173840f7dfae21c7cbd416ca0c99349084175caf8" },
    license: "CC0-1.0",
    source: "Mozilla Common Voice",
  },
  {
    id: "camille",
    label: "Camille (FR)",
    language: "fr",
    transcript: "Il peut être tiré en fil fin, qui peut être tordu",
    asset: { file: "voices/camille.mtv", bytes: 80_180, sha256: "40803ece455a4b124c60212cee381cecb121b52a790bd5ebd4b898ee49b962a0" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "chloe",
    label: "Chloe (FR)",
    language: "fr",
    transcript: "Il peut être tiré en fil fin, qui peut être tordu et tressé.",
    asset: { file: "voices/chloe.mtv", bytes: 100_728, sha256: "773a9f8a53bd5b15f05b5cf8a9174680fad15da412e91d966407170d2c64e81e" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "louis",
    label: "Louis (FR)",
    language: "fr",
    transcript: "très vivante des penchants spirituels de Muhammad.",
    asset: { file: "voices/louis.mtv", bytes: 80_144, sha256: "695f293111e0cb258c0b1f9384f84c8825c9d9c255ea140c8da04462710a25bf" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "felix",
    label: "Felix (DE)",
    language: "de",
    transcript: "Man darf gespannt sein, was aus der Tastatur werden wird, wenn etwas",
    asset: { file: "voices/felix.mtv", bytes: 98_676, sha256: "64078d0931cd094d8229a648c4ccd99ea7583be0896b3f19262d1d02951a7774" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "jonas",
    label: "Jonas (DE)",
    language: "de",
    transcript: "jeden, vom König bis zum einfachen Bürger.",
    asset: { file: "voices/jonas.mtv", bytes: 82_200, sha256: "d786538fcb55b40fbfd677c56332b15f49d9d0dd5dc8e7e1f081404aa1c9d0c2" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "lena",
    label: "Lena (DE)",
    language: "de",
    transcript: "Partikeln – Neutronen und Protonen.",
    asset: { file: "voices/lena.mtv", bytes: 90_368, sha256: "c87c646086f377028a60ca9fac779ec1f45180f9f8c6570dd107aa53677efb63" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "carmen",
    label: "Carmen (ES)",
    language: "es",
    transcript: "Un ejemplo es visitar, tomar fotografías",
    asset: { file: "voices/carmen.mtv", bytes: 88_340, sha256: "33d1f50b282d02a32c75ed0f269df4ffae19fae495d5062405f107a1d9d77d9b" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "diego",
    label: "Diego (ES)",
    language: "es",
    transcript: "Sus adeptos se proponen adoptar ciertas formas de vida",
    asset: { file: "voices/diego.mtv", bytes: 98_628, sha256: "a7a21f1b701bf58f64be5e255e4989492dc5a565354b8f2852b33f18c24ef494" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "lucia",
    label: "Lucia (ES)",
    language: "es",
    transcript: "en las aves que todavía las asemejan a los dinosaurios.",
    asset: { file: "voices/lucia.mtv", bytes: 86_332, sha256: "c759faa7ace5abb98a3515ae18ddc2c0e1ef577b64693d82bb0ececfc2e3e129" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "beatriz",
    label: "Beatriz (PT)",
    language: "pt",
    transcript: "pode decidir que criar um bebê não é do interesse deles,",
    asset: { file: "voices/beatriz.mtv", bytes: 96_608, sha256: "560daf483fb51deecb26e532e0962a18ab7cab00e803fc7bd4bc0d24bd4a307a" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "rafael",
    label: "Rafael (PT)",
    language: "pt",
    transcript: "quilômetros de espessura no lado visível",
    asset: { file: "voices/rafael.mtv", bytes: 80_120, sha256: "03527b14499caf0c7a2a5f3860605670b00c55a6ffc57b33d8220534bb60ee31" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "giulia",
    label: "Giulia (IT)",
    language: "it",
    transcript: "Il termine acaro è usato formalmente dagli entomologi",
    asset: { file: "voices/giulia.mtv", bytes: 94_520, sha256: "997a2f16a32c73a2d1cc2d9454d27bf46f06d3ffbbf8bd81b003fe9660e5e3c8" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "marco",
    label: "Marco (IT)",
    language: "it",
    transcript: "gli studenti possono accedere alle informazioni in qualsiasi momento.",
    asset: { file: "voices/marco.mtv", bytes: 80_156, sha256: "927665239022a9b0ddbbdee350cc7f8c8bb981d4d1bad88ccf487658cfb69254" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "junho",
    label: "Junho (KO)",
    language: "ko",
    transcript: "이십 세기의 연구에 따르면 숨겨지거나 나타나는 두 가지 유전적",
    asset: { file: "voices/junho.mtv", bytes: 92_480, sha256: "23be50ea64bec5ad09e2f0cd9858e066af330e5c39a239657ec90d8d927cbcdf" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "minji",
    label: "Minji (KO)",
    language: "ko",
    transcript: "잠수함은 물밑에서 움직이도록 설계된 배이며,",
    asset: { file: "voices/minji.mtv", bytes: 90_376, sha256: "1a80ca5b32a7c29dd18b892be07ab21c6abacbcdab50291b67402de67fdfa1b7" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "wei",
    label: "Wei (ZH)",
    language: "zh",
    transcript: "原子如此微小,以至于这句话末尾的句号处可以",
    asset: { file: "voices/wei.mtv", bytes: 88_508, sha256: "cc5b07399c4ed3b24f3c9be91e3d8d4f5c045bae2b9ea690cff7417f5181c1f8" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "mei",
    label: "Mei (ZH)",
    language: "zh",
    transcript: "薄墙不可能长时间抵抗得住一次坚决的",
    asset: { file: "voices/mei.mtv", bytes: 92_596, sha256: "e590e90b3300548838bf66dbe6608e39f7bdaa089818bafce715e20631640819" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
  {
    id: "hao",
    label: "Hao (ZH)",
    language: "zh",
    transcript: "土耳其三面环海：西面是爱琴海，北面是黑海",
    asset: { file: "voices/hao.mtv", bytes: 98_748, sha256: "e1fb0ef28716c666ef4045e305dd881201281306b2199ef347f812a3a5d45b00" },
    license: "CC-BY-4.0",
    source: "Google FLEURS",
  },
]);

const VOICE_BY_ID = new Map(TTS_VOICES.map((voice) => [voice.id, voice]));

export function listVoices(opts = {}) {
  const langFilter = (opts.language ?? "").trim().toLowerCase().split("-")[0] ?? "";
  const includeAttributed = opts.includeAttributed ?? true;
  return TTS_VOICES.filter((voice) => {
    if (!includeAttributed && voice.license !== "CC0-1.0") return false;
    if (langFilter && voice.language !== langFilter) return false;
    return true;
  });
}

export function findVoice(id) {
  const key = String(id ?? "").trim().toLowerCase();
  return VOICE_BY_ID.get(key) ?? null;
}

export function clampTtsSpeed(speed) {
  if (typeof speed !== "number" || !Number.isFinite(speed)) return DEFAULT_RATE;
  const clamped = Math.min(MAX_RATE, Math.max(MIN_RATE, speed));
  return Math.round(clamped * 20) / 20;
}

export function sha256Hex(buffer) {
  return createHash("sha256").update(buffer).digest("hex");
}

export class AssetError extends Error {
  constructor(code, message) {
    super(message);
    this.code = code;
  }
}

export function readVerifiedAsset(baseDir, asset, missingCode) {
  const fullPath = join(baseDir, asset.file);
  if (!existsSync(fullPath)) {
    throw new AssetError(missingCode, `missing required asset: ${fullPath}`);
  }
  const buf = readFileSync(fullPath);
  const actual = sha256Hex(buf);
  if (actual !== asset.sha256) {
    throw new AssetError(
      "hash_mismatch",
      `SHA-256 mismatch for ${asset.file}: expected ${asset.sha256}, got ${actual}`,
    );
  }
  return buf;
}

export function readOptionalZhG2p(modelDir) {
  const gzPath = join(modelDir, TTS_MODEL_ASSETS.zhG2p.file);
  if (existsSync(gzPath)) {
    const gzBuf = readVerifiedAsset(modelDir, TTS_MODEL_ASSETS.zhG2p, "zh_g2p_missing");
    return gunzipSync(gzBuf);
  }
  const rawPath = join(modelDir, "zh_g2p.bin");
  if (existsSync(rawPath)) {
    return readFileSync(rawPath);
  }
  throw new AssetError(
    "zh_g2p_missing",
    `Chinese voice requires optional ${TTS_MODEL_ASSETS.zhG2p.file} (${TTS_MODEL_BASE_URL}${TTS_MODEL_ASSETS.zhG2p.file}, sha256 ${TTS_MODEL_ASSETS.zhG2p.sha256}) in ${modelDir}`,
  );
}

export function inspectLocalAssets(vendorDir, modelDir) {
  const vendorOk =
    existsSync(join(vendorDir, VENDOR_ASSETS.runtime.file)) &&
    existsSync(join(vendorDir, VENDOR_ASSETS.wasm.file));
  const modelOk =
    existsSync(join(modelDir, TTS_MODEL_ASSETS.backbone.file)) &&
    existsSync(join(modelDir, TTS_MODEL_ASSETS.decoder.file));
  const zhG2pInstalled =
    existsSync(join(modelDir, TTS_MODEL_ASSETS.zhG2p.file)) ||
    existsSync(join(modelDir, "zh_g2p.bin"));
  const voices = TTS_VOICES.map((voice) => ({
    id: voice.id,
    label: voice.label,
    language: voice.language,
    license: voice.license,
    installed: existsSync(join(modelDir, voice.asset.file)),
  }));
  return { vendorOk, modelOk, zhG2pInstalled, voices };
}
