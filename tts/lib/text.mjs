const MAX_CHARS = Object.freeze({ default: 220, ko: 90, zh: 50 });

export function spokenText(raw) {
  return String(raw)
    .replace(/```[\s\S]*?```/g, " ")
    .replace(/~~~[\s\S]*?~~~/g, " ")
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, "$1")
    .replace(/\[([^\]]+)\]\([^)]*\)/g, "$1")
    .replace(/<[^>]+>/g, " ")
    .replace(/`([^`]*)`/g, "$1")
    .replace(/^\s*\|?[\s:-]+\|[\s|:-]*$/gm, " ")
    .replace(/\|/g, ", ")
    .replace(/^\s*(?:#{1,6}\s+|>\s?|(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s+)?)/gm, "")
    .replace(/[*_~]+/g, "")
    .replace(/\s+/g, " ")
    .trim();
}

export function splitSpeechChunks(text, lang = "en") {
  const cleaned = String(text).replace(/\s+/g, " ").trim();
  if (!cleaned) return [];
  const base = lang.toLowerCase().split("-")[0] ?? "";
  const limit = base === "zh" ? MAX_CHARS.zh : base === "ko" ? MAX_CHARS.ko : MAX_CHARS.default;
  if (cleaned.length <= limit) return [cleaned];
  const isZh = base === "zh";
  const sentences = cleaned.split(isZh ? /(?<=[。！？；!?])\s*/ : /(?<=[.!?。！？;])\s+/).filter(Boolean);
  const chunks = [];
  let current = "";
  const pushLong = (part) => {
    const tokens = isZh ? [...part.trim()] : part.trim().split(/\s+/);
    const sep = isZh ? "" : " ";
    let line = "";
    for (const tok of tokens) {
      const next = line ? `${line}${sep}${tok}` : tok;
      if (next.length <= limit) line = next;
      else {
        if (line) chunks.push(line);
        line = tok.length > limit ? tok.slice(0, limit) : tok;
      }
    }
    if (line) chunks.push(line);
  };
  for (const s of sentences) {
    const next = current ? `${current} ${s}` : s;
    if (next.length <= limit) current = next;
    else {
      if (current) chunks.push(current);
      current = "";
      if (s.length <= limit) current = s;
      else pushLong(s);
    }
  }
  if (current) chunks.push(current);
  return chunks;
}
