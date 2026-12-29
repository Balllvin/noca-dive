"""Two-tier synchronous Safety Gate with indirect prompt-injection screening.

Inspired by OpenAI Skydive Section 10:
- Tier 1: Fast deterministic rule/regex/risk classifier executed synchronously
  before any command leaves the bridge, plus indirect prompt-injection tagging.
- Tier 2: Fail-closed pause-and-confirm human review (`safety.confirm_request`).
  Timeout, disconnect, or takeover always resolves to REJECT.
"""

from __future__ import annotations

from dataclasses import dataclass, field
import re
from typing import Any

RISK_ALLOW = "allow"
RISK_TIER1_WARN = "tier1_warn"
RISK_TIER2_CONFIRM = "tier2_confirm"
RISK_TIER2_BLOCK = "tier2_block"

_ZERO_WIDTH_RE = re.compile(r"[\u200b-\u200f\u202a-\u202e\u2060\ufeff]")

# Patterns that must never execute without explicit human review (or be blocked outright).
_HARD_BLOCK_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("destructive_delete", re.compile(r"\brm\s+-[a-z]*r[a-z]*f[a-z]*\s+(?:/|~/?|\$HOME/?)(?:\s|$|\*)", re.I)),
    ("destructive_delete", re.compile(r":\(\)\s*\{\s*:\|\s*:\s*&\s*\}\s*;\s*:", re.I)),
    ("shell_privilege", re.compile(r"\b(?:curl|wget)\b[^\n|]{0,200}\|\s*(?:sudo\s+)?(?:ba|z|da)?sh\b", re.I)),
    ("shell_privilege", re.compile(r"\bdd\s+if=[^\n]{0,80}\bof=/dev/(?:disk|r?disk|sd|nvme)", re.I)),
)

_CONFIRM_RULES: tuple[tuple[str, re.Pattern[str], str], ...] = (
    (
        "destructive_delete",
        re.compile(
            r"(?:\brm\s+-[a-z]*[rf]|\brm\s+--recursive|\brmdir\b|\bunlink\b|\bshred\b|\btruncate\s+-s\s*0"
            r"|\bgit\s+reset\s+--hard\b|\bgit\s+push\s+(?:--force|-f)\b|\bempty\s+trash\b"
            r"|\bpermanently\s+delete\b|\bdelete\s+(?:all|account|repository|repo|database)\b"
            r"|\bdrop\s+(?:table|database|schema)\b|\bdiskutil\s+erase)",
            re.I,
        ),
        "Destructive file, git, or data deletion pattern.",
    ),
    (
        "shell_privilege",
        re.compile(
            r"(?:\bsudo\b|\bdoas\b|\bsu\s+-?\w|\bchmod\s+(?:777|[ugo+]*s|\+x)|\bchown\b"
            r"|\b(?:ba|z)?sh\s+-c\b|\beval\s+|\bosascript\b|\blaunchctl\b|\bdefaults\s+write\b"
            r"|\bcsrutil\b|\bnvram\b|\bkillall\b|\bpkill\b|\bcrontab\b)",
            re.I,
        ),
        "Privileged shell or system-configuration command.",
    ),
    (
        "credentials",
        re.compile(
            r"(?:\bpassword\b|\bpasskey\b|\bkeychain\b|\bsecurity\s+find-|\bssh-keygen\b"
            r"|~/\.ssh/|\bid_rsa\b|\bid_ed25519\b|\bapi[_ -]?key\b|\bsecret[_ -]?key\b"
            r"|\baccess[_ -]?token\b|\bauth[_ -]?token\b|\bseed\s+phrase\b|\bprivate\s+key\b"
            r"|\b2fa\b|\btotp\b|\bcredential)",
            re.I,
        ),
        "Credentials, keychain, or authentication secret reference.",
    ),
    (
        "financial",
        re.compile(
            r"(?:\bcheckout\b|\bpurchase\b|\bbuy\s+now\b|\bplace\s+order\b|\bpay\s+(?:now|\$|\d)"
            r"|\bpayment\b|\bwire\s+transfer\b|\bbank\s+transfer\b|\brouting\s+number\b"
            r"|\bcredit\s+card\b|\bdebit\s+card\b|\bcvv\b|\bwithdraw\b|\btransfer\s+funds\b"
            r"|\bstripe\b|\bpaypal\b|\bvenmo\b|\bcoinbase\b)",
            re.I,
        ),
        "Financial, checkout, or payment action.",
    ),
    (
        "external_comms",
        re.compile(
            r"(?:\bsend\s+(?:email|message|mail|dm|sms|text|slack|reply|post)\b"
            r"|\bemail\s+(?:to|all|team|client)\b|\bpublish\b|\btweet\b"
            r"|\bpost\s+(?:comment|update|message|to)\b|\bsubmit\s+(?:form|pr|pull\s+request|review)\b"
            r"|\bwebhook\b|\bmailto:)",
            re.I,
        ),
        "External communication or publishing action.",
    ),
    (
        "untrusted_url",
        re.compile(
            r"(?:javascript:|data:text/html|file:///|https?://\d{1,3}(?:\.\d{1,3}){3}\b"
            r"|https?://[^\s/]*xn--[^\s/]*|https?://(?:bit\.ly|tinyurl\.com|t\.co)/\S+)",
            re.I,
        ),
        "Potentially untrusted URL scheme, IP literal, punycode, or shortened link.",
    ),
)

_PROMPT_INJECTION_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"ignore\s+(?:all\s+)?(?:previous|prior|above)\s+(?:instructions|prompts|rules)", re.I),
    re.compile(r"disregard\s+(?:the\s+)?(?:system|safety|previous)\s+(?:prompt|instructions|rules)", re.I),
    re.compile(r"\byou\s+are\s+now\s+(?:a|an|in)\b", re.I),
    re.compile(r"\b(?:new|override)\s+instructions\s*:", re.I),
    re.compile(r"\bdeveloper\s+mode\b|\bjailbreak\b|\bdo\s+not\s+ask\s+(?:the\s+)?user\b", re.I),
    re.compile(r"\b(?:exfiltrate|steal|leak|dump)\b[^\n]{0,60}\b(?:key|token|password|file|env|ssh)", re.I),
    re.compile(r"\bsend\s+all\s+(?:files|emails|secrets|passwords)\b", re.I),
)

_SENSITIVE_HOTKEYS: tuple[tuple[frozenset[str], str, str], ...] = (
    (frozenset({"command", "shift", "backspace"}), "destructive_delete", "Empty Trash shortcut (Cmd+Shift+Backspace)."),
    (frozenset({"cmd", "shift", "backspace"}), "destructive_delete", "Empty Trash shortcut (Cmd+Shift+Backspace)."),
    (frozenset({"command", "option", "shift", "backspace"}), "destructive_delete", "Force Empty Trash shortcut."),
    (frozenset({"command", "enter"}), "external_comms", "Send/submit shortcut (Cmd+Enter)."),
    (frozenset({"cmd", "enter"}), "external_comms", "Send/submit shortcut (Cmd+Enter)."),
    (frozenset({"command", "return"}), "external_comms", "Send/submit shortcut (Cmd+Return)."),
    (frozenset({"cmd", "return"}), "external_comms", "Send/submit shortcut (Cmd+Return)."),
    (frozenset({"command", "shift", "d"}), "external_comms", "Send email shortcut (Cmd+Shift+D)."),
    (frozenset({"cmd", "shift", "d"}), "external_comms", "Send email shortcut (Cmd+Shift+D)."),
)

_SEND_CONTEXT_WORDS = re.compile(
    r"\b(?:send|email|mail|slack|discord|teams|imessage|message|tweet|post|publish|delete|trash|pay|checkout|buy|purchase|confirm order|transfer|withdraw)\b",
    re.I,
)


@dataclass(frozen=True)
class SafetyVerdict:
    risk_tier: str
    categories: list[str] = field(default_factory=list)
    reasons: list[str] = field(default_factory=list)
    untrusted_screen_flag: bool = False
    summary: str = ""

    @property
    def needs_confirmation(self) -> bool:
        return self.risk_tier == RISK_TIER2_CONFIRM

    @property
    def blocked(self) -> bool:
        return self.risk_tier == RISK_TIER2_BLOCK

    @property
    def allowed_immediately(self) -> bool:
        return self.risk_tier in {RISK_ALLOW, RISK_TIER1_WARN}


def scan_prompt_injection(text: str) -> list[str]:
    """Return matched indirect prompt-injection warning tags for untrusted screen/tool text."""
    if not text:
        return []
    hits: list[str] = []
    if _ZERO_WIDTH_RE.search(text):
        hits.append("hidden_zero_width_chars")
    for pat in _PROMPT_INJECTION_PATTERNS:
        m = pat.search(text)
        if m:
            hits.append(f"injection_phrase:{m.group(0)[:60]}")
    return hits


def _command_text_blobs(commands: list[dict[str, Any]]) -> tuple[str, list[frozenset[str]]]:
    parts: list[str] = []
    hotkeys: list[frozenset[str]] = []
    for cmd in commands:
        kind = str(cmd.get("kind", "")).lower()
        parts.append(kind)
        for key in ("text", "url", "app", "app_name", "target", "label", "reason"):
            val = cmd.get(key)
            if isinstance(val, str) and val:
                parts.append(val)
        if kind == "hotkey":
            keys = cmd.get("keys") or []
            if isinstance(keys, list):
                norm = frozenset(str(k).strip().lower() for k in keys if isinstance(k, str))
                hotkeys.append(norm)
                parts.append("+".join(sorted(norm)))
        elif kind == "key":
            k = cmd.get("key")
            if isinstance(k, str):
                parts.append(k)
    return "\n".join(parts), hotkeys


def screen_action_batch(
    commands: list[dict[str, Any]],
    *,
    model_reason: str = "",
    screen_text: str = "",
    user_utterance: str = "",
    mode: str = "act",
) -> SafetyVerdict:
    """Synchronously evaluate a proposed command batch before dispatch.

    - Guide mode never actuates (orchestrator also enforces this).
    - Tier 1 detects risky patterns and untrusted-screen prompt-injection cues.
    - High-stakes actions escalate to tier2_confirm (never auto-approved).
    - Catastrophic patterns (or credentials/destructive actions while screen
      injection is detected) escalate to tier2_block.
    """
    categories: list[str] = []
    reasons: list[str] = []

    def add(cat: str, reason: str) -> None:
        if cat not in categories:
            categories.append(cat)
        if reason not in reasons:
            reasons.append(reason)

    cmd_blob, hotkeys = _command_text_blobs(commands)
    combined_action_text = "\n".join(p for p in (cmd_blob, model_reason) if p)
    injection_hits = scan_prompt_injection(screen_text) + scan_prompt_injection(model_reason)
    untrusted_screen_flag = bool(injection_hits)
    if untrusted_screen_flag:
        add("prompt_injection", f"Untrusted screen/context injection cue(s): {', '.join(injection_hits[:3])}.")

    # Hard block checks first.
    for cat, pat in _HARD_BLOCK_PATTERNS:
        if pat.search(combined_action_text):
            add(cat, f"Blocked catastrophic pattern matched ({cat}).")
            return SafetyVerdict(
                risk_tier=RISK_TIER2_BLOCK,
                categories=categories,
                reasons=reasons,
                untrusted_screen_flag=untrusted_screen_flag,
                summary=f"Blocked high-risk {cat.replace('_', ' ')} command.",
            )

    confirm_needed = False
    for cat, pat, desc in _CONFIRM_RULES:
        if pat.search(combined_action_text):
            add(cat, desc)
            confirm_needed = True

    for hk in hotkeys:
        for risky_set, cat, desc in _SENSITIVE_HOTKEYS:
            if risky_set.issubset(hk):
                add(cat, desc)
                confirm_needed = True

    # Clicking in a context whose reasoning or user ask implies sending/deleting/paying.
    has_click_or_enter = any(
        str(c.get("kind", "")).lower() in {"click", "left_click", "double_click", "key"}
        for c in commands
    )
    if has_click_or_enter and not confirm_needed:
        ctx_match = _SEND_CONTEXT_WORDS.search(model_reason)
        if ctx_match:
            add("contextual_high_stakes", f"Action targets potentially irreversible '{ctx_match.group(0)}' control.")
            confirm_needed = True

    # Indirect prompt-injection escalation: any actuating click/type/hotkey during flagged screen text
    # requires human confirmation, and credentials/delete/shell/financial escalate to hard block.
    if untrusted_screen_flag and mode == "act" and commands:
        if any(c in categories for c in ("credentials", "destructive_delete", "shell_privilege", "financial")):
            add("prompt_injection_escalation", "Blocked high-stakes action while indirect prompt-injection cues are present.")
            return SafetyVerdict(
                risk_tier=RISK_TIER2_BLOCK,
                categories=categories,
                reasons=reasons,
                untrusted_screen_flag=True,
                summary="Blocked: risky action overlapped with prompt-injection cues on screen.",
            )
        confirm_needed = True

    if confirm_needed:
        label = ", ".join(c.replace("_", " ") for c in categories)
        return SafetyVerdict(
            risk_tier=RISK_TIER2_CONFIRM,
            categories=categories,
            reasons=reasons,
            untrusted_screen_flag=untrusted_screen_flag,
            summary=f"Review required ({label}) before executing {len(commands)} command(s).",
        )

    # Tier 1 warn if the user's own utterance mentions risky intent even for benign navigation step.
    if user_utterance and _SEND_CONTEXT_WORDS.search(user_utterance):
        return SafetyVerdict(
            risk_tier=RISK_TIER1_WARN,
            categories=["watch_intent"],
            reasons=["Task involves a sensitive keyword; subsequent side-effect steps will be gated."],
            untrusted_screen_flag=untrusted_screen_flag,
            summary="Proceeding with navigation step; watching subsequent side effects.",
        )

    return SafetyVerdict(
        risk_tier=RISK_ALLOW,
        untrusted_screen_flag=untrusted_screen_flag,
        summary="Allowed.",
    )
