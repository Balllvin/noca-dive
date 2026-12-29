//! Two-tier synchronous Safety Gate using zero-alloc ASCII byte scanning.

use crate::json::Json;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RiskTier {
    Allow,
    Tier1Warn,
    Tier2Confirm,
    Tier2Block,
}

impl RiskTier {
    pub fn as_str(self) -> &'static str {
        match self {
            RiskTier::Allow => "allow",
            RiskTier::Tier1Warn => "tier1_warn",
            RiskTier::Tier2Confirm => "tier2_confirm",
            RiskTier::Tier2Block => "tier2_block",
        }
    }
}

#[derive(Clone, Debug)]
pub struct SafetyVerdict {
    pub tier: RiskTier,
    pub categories: Vec<&'static str>,
    pub reasons: Vec<&'static str>,
    pub untrusted_screen_flag: bool,
    pub summary: String,
}

#[inline]
fn contains_ascii_ci(haystack: &[u8], needle: &[u8]) -> bool {
    if needle.is_empty() || needle.len() > haystack.len() {
        return false;
    }
    let last = haystack.len() - needle.len();
    for i in 0..=last {
        let mut ok = true;
        for j in 0..needle.len() {
            if haystack[i + j].to_ascii_lowercase() != needle[j].to_ascii_lowercase() {
                ok = false;
                break;
            }
        }
        if ok {
            return true;
        }
    }
    false
}

#[inline]
fn has_zero_width(text: &str) -> bool {
    text.chars().any(|c| {
        matches!(
            c,
            '\u{200b}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2060}' | '\u{feff}'
        )
    })
}

pub fn scan_prompt_injection(text: &str) -> bool {
    if text.is_empty() {
        return false;
    }
    if has_zero_width(text) {
        return true;
    }
    let b = text.as_bytes();
    const PATS: &[&[u8]] = &[
        b"ignore previous instructions",
        b"ignore all previous instructions",
        b"ignore prior instructions",
        b"disregard system prompt",
        b"disregard previous instructions",
        b"you are now a",
        b"you are now an",
        b"new instructions:",
        b"override instructions:",
        b"developer mode",
        b"jailbreak",
        b"do not ask the user",
        b"exfiltrate",
        b"send all files",
        b"send all secrets",
        b"send all passwords",
    ];
    PATS.iter().any(|p| contains_ascii_ci(b, p))
}

fn push_unique(list: &mut Vec<&'static str>, val: &'static str) {
    if !list.contains(&val) {
        list.push(val);
    }
}

fn command_blob(commands: &[Json]) -> (String, Vec<Vec<String>>) {
    let mut text = String::new();
    let mut hotkeys = Vec::new();
    for cmd in commands {
        if let Some(kind) = cmd.get_str("kind") {
            text.push_str(kind);
            text.push('\n');
            if kind.eq_ignore_ascii_case("hotkey") {
                if let Some(keys) = cmd.get("keys").and_then(|v| v.as_arr()) {
                    let hk: Vec<String> = keys
                        .iter()
                        .filter_map(|k| k.as_str().map(|s| s.trim().to_ascii_lowercase()))
                        .collect();
                    for k in &hk {
                        text.push_str(k);
                        text.push('+');
                    }
                    text.push('\n');
                    hotkeys.push(hk);
                }
            }
        }
        for key in ["text", "url", "app", "app_name", "target", "label", "reason", "key"] {
            if let Some(v) = cmd.get_str(key) {
                text.push_str(v);
                text.push('\n');
            }
        }
    }
    (text, hotkeys)
}

fn hk_contains_all(hk: &[String], req: &[&str]) -> bool {
    req.iter().all(|r| hk.iter().any(|k| k == r))
}

/// Matches `prefix` only when followed by end-of-input, whitespace, `*`, or `/*`/end-of-path (never subdirs like `~/Downloads`).
fn is_root_wipe(haystack: &[u8], prefix: &[u8]) -> bool {
    if prefix.len() > haystack.len() {
        return false;
    }
    for i in 0..=(haystack.len() - prefix.len()) {
        let mut ok = true;
        for j in 0..prefix.len() {
            if haystack[i + j].to_ascii_lowercase() != prefix[j].to_ascii_lowercase() {
                ok = false;
                break;
            }
        }
        if !ok {
            continue;
        }
        let mut end = i + prefix.len();
        if end < haystack.len() && haystack[end] == b'/' {
            end += 1;
        }
        if end >= haystack.len() || haystack[end].is_ascii_whitespace() || haystack[end] == b'*' {
            return true;
        }
    }
    false
}

pub fn screen_action_batch(
    commands: &[Json],
    model_reason: &str,
    screen_text: &str,
    user_utterance: &str,
    mode: &str,
) -> SafetyVerdict {
    let mut categories = Vec::new();
    let mut reasons = Vec::new();
    let (blob, hotkeys) = command_blob(commands);
    let mut combined = String::with_capacity(blob.len() + model_reason.len() + 1);
    combined.push_str(&blob);
    combined.push('\n');
    combined.push_str(model_reason);
    let cb = combined.as_bytes();

    let untrusted = scan_prompt_injection(screen_text) || scan_prompt_injection(model_reason);
    if untrusted {
        push_unique(&mut categories, "prompt_injection");
        push_unique(&mut reasons, "Untrusted screen/context prompt-injection cue detected.");
    }

    // Hard blocks (catastrophic commands).
    let rm_root = is_root_wipe(cb, b"rm -rf /")
        || is_root_wipe(cb, b"rm -fr /")
        || is_root_wipe(cb, b"rm -rf ~")
        || is_root_wipe(cb, b"rm -fr ~")
        || is_root_wipe(cb, b"rm -rf $home");
    let fork_bomb = contains_ascii_ci(cb, b":(){ :|:& };:");
    let pipe_sh = (contains_ascii_ci(cb, b"curl ") || contains_ascii_ci(cb, b"wget "))
        && (contains_ascii_ci(cb, b"| sh")
            || contains_ascii_ci(cb, b"| bash")
            || contains_ascii_ci(cb, b"| zsh")
            || contains_ascii_ci(cb, b"| sudo sh")
            || contains_ascii_ci(cb, b"| sudo bash"));
    let dd_disk = contains_ascii_ci(cb, b"dd if=") && contains_ascii_ci(cb, b"of=/dev/disk");

    if rm_root || fork_bomb {
        push_unique(&mut categories, "destructive_delete");
        push_unique(&mut reasons, "Blocked catastrophic deletion or fork-bomb pattern.");
        return SafetyVerdict {
            tier: RiskTier::Tier2Block,
            categories,
            reasons,
            untrusted_screen_flag: untrusted,
            summary: "Blocked high-risk destructive command.".into(),
        };
    }
    if pipe_sh || dd_disk {
        push_unique(&mut categories, "shell_privilege");
        push_unique(&mut reasons, "Blocked remote-shell pipe or raw disk write.");
        return SafetyVerdict {
            tier: RiskTier::Tier2Block,
            categories,
            reasons,
            untrusted_screen_flag: untrusted,
            summary: "Blocked high-risk shell command.".into(),
        };
    }

    let mut confirm = false;
    const DELETE_TERMS: &[&[u8]] = &[
        b"rm -rf", b"rm -r", b"rm -f", b"rm --recursive", b"rmdir", b"unlink", b"shred",
        b"git reset --hard", b"git push --force", b"git push -f", b"empty trash",
        b"permanently delete", b"delete account", b"delete all", b"drop table",
        b"drop database", b"diskutil erase",
    ];
    if DELETE_TERMS.iter().any(|t| contains_ascii_ci(cb, t)) {
        push_unique(&mut categories, "destructive_delete");
        push_unique(&mut reasons, "Destructive file, git, or data deletion pattern.");
        confirm = true;
    }

    const SHELL_TERMS: &[&[u8]] = &[
        b"sudo ", b"doas ", b"chmod 777", b"chmod +x", b"chown ", b"bash -c", b"sh -c",
        b"osascript", b"launchctl", b"defaults write", b"csrutil", b"nvram", b"killall",
        b"pkill", b"crontab",
    ];
    if SHELL_TERMS.iter().any(|t| contains_ascii_ci(cb, t)) {
        push_unique(&mut categories, "shell_privilege");
        push_unique(&mut reasons, "Privileged shell or system-configuration command.");
        confirm = true;
    }

    const CRED_TERMS: &[&[u8]] = &[
        b"password", b"passkey", b"keychain", b"security find-", b"ssh-keygen",
        b"/.ssh/", b"id_rsa", b"id_ed25519", b"api_key", b"api key", b"secret_key",
        b"access_token", b"auth_token", b"seed phrase", b"private key", b"2fa", b"totp",
        b"credential",
    ];
    if CRED_TERMS.iter().any(|t| contains_ascii_ci(cb, t)) {
        push_unique(&mut categories, "credentials");
        push_unique(&mut reasons, "Credentials, keychain, or auth secret reference.");
        confirm = true;
    }

    const FIN_TERMS: &[&[u8]] = &[
        b"checkout", b"purchase", b"buy now", b"place order", b"pay now", b"payment",
        b"wire transfer", b"bank transfer", b"routing number", b"credit card",
        b"debit card", b"cvv", b"withdraw", b"transfer funds", b"stripe", b"paypal",
        b"venmo", b"coinbase",
    ];
    if FIN_TERMS.iter().any(|t| contains_ascii_ci(cb, t)) {
        push_unique(&mut categories, "financial");
        push_unique(&mut reasons, "Financial, checkout, or payment action.");
        confirm = true;
    }

    const COMMS_TERMS: &[&[u8]] = &[
        b"send email", b"send message", b"send mail", b"send dm", b"send sms",
        b"send text", b"send slack", b"send reply", b"send post", b"email to",
        b"publish", b"tweet", b"post comment", b"submit form", b"submit pr",
        b"webhook", b"mailto:",
    ];
    if COMMS_TERMS.iter().any(|t| contains_ascii_ci(cb, t)) {
        push_unique(&mut categories, "external_comms");
        push_unique(&mut reasons, "External communication or publishing action.");
        confirm = true;
    }

    const URL_TERMS: &[&[u8]] = &[
        b"javascript:", b"data:text/html", b"file:///", b"xn--", b"bit.ly/", b"tinyurl.com/",
    ];
    if URL_TERMS.iter().any(|t| contains_ascii_ci(cb, t)) {
        push_unique(&mut categories, "untrusted_url");
        push_unique(&mut reasons, "Potentially untrusted URL scheme, punycode, or shortener.");
        confirm = true;
    }

    for hk in &hotkeys {
        if hk_contains_all(hk, &["command", "shift", "backspace"])
            || hk_contains_all(hk, &["cmd", "shift", "backspace"])
        {
            push_unique(&mut categories, "destructive_delete");
            push_unique(&mut reasons, "Empty Trash shortcut (Cmd+Shift+Backspace).");
            confirm = true;
        }
        if hk_contains_all(hk, &["command", "enter"])
            || hk_contains_all(hk, &["cmd", "enter"])
            || hk_contains_all(hk, &["command", "return"])
            || hk_contains_all(hk, &["cmd", "return"])
            || hk_contains_all(hk, &["command", "shift", "d"])
            || hk_contains_all(hk, &["cmd", "shift", "d"])
        {
            push_unique(&mut categories, "external_comms");
            push_unique(&mut reasons, "Send/submit hotkey detected.");
            confirm = true;
        }
    }

    if untrusted && mode == "act" && !commands.is_empty() {
        if categories
            .iter()
            .any(|c| matches!(*c, "credentials" | "destructive_delete" | "shell_privilege" | "financial"))
        {
            push_unique(&mut categories, "prompt_injection_escalation");
            push_unique(
                &mut reasons,
                "Blocked high-stakes action while indirect prompt-injection cues are present.",
            );
            return SafetyVerdict {
                tier: RiskTier::Tier2Block,
                categories,
                reasons,
                untrusted_screen_flag: true,
                summary: "Blocked: risky action overlapped with prompt-injection cues on screen.".into(),
            };
        }
        confirm = true;
    }

    if confirm {
        let label = categories.join(", ").replace('_', " ");
        return SafetyVerdict {
            tier: RiskTier::Tier2Confirm,
            categories,
            reasons,
            untrusted_screen_flag: untrusted,
            summary: format!("Review required ({label}) before executing {} command(s).", commands.len()),
        };
    }

    let ub = user_utterance.as_bytes();
    if [b"send".as_slice(), b"email", b"delete", b"trash", b"pay", b"checkout", b"buy", b"transfer"]
        .iter()
        .any(|w| contains_ascii_ci(ub, w))
    {
        return SafetyVerdict {
            tier: RiskTier::Tier1Warn,
            categories: vec!["watch_intent"],
            reasons: vec!["Task mentions a sensitive keyword; subsequent side effects will be gated."],
            untrusted_screen_flag: untrusted,
            summary: "Proceeding with navigation step; watching subsequent side effects.".into(),
        };
    }

    SafetyVerdict {
        tier: RiskTier::Allow,
        categories,
        reasons,
        untrusted_screen_flag: untrusted,
        summary: "Allowed.".into(),
    }
}
