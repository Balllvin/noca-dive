//! Fail-closed, deterministic policy & sandbox engine for NOCA Dive.

use crate::json::{self, Json};
use crate::safety::{scan_prompt_injection, screen_action_batch, RiskTier};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PolicyPreset {
    GuideOnly,
    StayOnSite,
    AppScoped,
    ReadOnlyBrowser,
    AllowAll,
}

impl PolicyPreset {
    pub fn as_str(self) -> &'static str {
        match self {
            PolicyPreset::GuideOnly => "guide_only",
            PolicyPreset::StayOnSite => "stay_on_site",
            PolicyPreset::AppScoped => "app_scoped",
            PolicyPreset::ReadOnlyBrowser => "read_only_browser",
            PolicyPreset::AllowAll => "allow_all",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "guide_only" | "guide" => Some(PolicyPreset::GuideOnly),
            "stay_on_site" | "stay-on-site" => Some(PolicyPreset::StayOnSite),
            "app_scoped" | "app-scoped" => Some(PolicyPreset::AppScoped),
            "read_only_browser" | "read-only-browser" | "read_only" | "readonly" => {
                Some(PolicyPreset::ReadOnlyBrowser)
            }
            "allow_all" | "allow-all" => Some(PolicyPreset::AllowAll),
            _ => None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PolicyDecision {
    Allow,
    Confirm,
    Block,
}

impl PolicyDecision {
    pub fn as_str(self) -> &'static str {
        match self {
            PolicyDecision::Allow => "allow",
            PolicyDecision::Confirm => "confirm",
            PolicyDecision::Block => "block",
        }
    }
}

#[derive(Clone, Debug)]
pub struct SandboxPolicy {
    pub preset: PolicyPreset,
    pub allow_click: bool,
    pub allow_type: bool,
    pub allow_scroll: bool,
    pub allow_hotkeys: bool,
    pub allow_navigation: bool,
    pub allow_app_switch: bool,
    pub allow_downloads: bool,
    pub allow_uploads: bool,
    pub allow_external_comms: bool,
    pub allow_shell: bool,
    pub allow_file_delete: bool,
    pub allowed_domains: Vec<String>,
    pub blocked_domains: Vec<String>,
    pub allowed_apps: Vec<String>,
    pub max_steps: u32,
}

impl SandboxPolicy {
    pub fn from_preset(preset: PolicyPreset) -> Self {
        match preset {
            PolicyPreset::GuideOnly => Self {
                preset,
                allow_click: false,
                allow_type: false,
                allow_scroll: false,
                allow_hotkeys: false,
                allow_navigation: false,
                allow_app_switch: false,
                allow_downloads: false,
                allow_uploads: false,
                allow_external_comms: false,
                allow_shell: false,
                allow_file_delete: false,
                allowed_domains: Vec::new(),
                blocked_domains: Vec::new(),
                allowed_apps: Vec::new(),
                max_steps: 12,
            },
            PolicyPreset::StayOnSite => Self {
                preset,
                allow_click: true,
                allow_type: true,
                allow_scroll: true,
                allow_hotkeys: true,
                allow_navigation: false,
                allow_app_switch: false,
                allow_downloads: false,
                allow_uploads: false,
                allow_external_comms: false,
                allow_shell: false,
                allow_file_delete: false,
                allowed_domains: Vec::new(),
                blocked_domains: Vec::new(),
                allowed_apps: Vec::new(),
                max_steps: 24,
            },
            PolicyPreset::AppScoped => Self {
                preset,
                allow_click: true,
                allow_type: true,
                allow_scroll: true,
                allow_hotkeys: true,
                allow_navigation: false,
                allow_app_switch: false,
                allow_downloads: false,
                allow_uploads: false,
                allow_external_comms: false,
                allow_shell: false,
                allow_file_delete: false,
                allowed_domains: Vec::new(),
                blocked_domains: Vec::new(),
                allowed_apps: Vec::new(),
                max_steps: 24,
            },
            PolicyPreset::ReadOnlyBrowser => Self {
                preset,
                allow_click: true,
                allow_type: false,
                allow_scroll: true,
                allow_hotkeys: false,
                allow_navigation: false,
                allow_app_switch: false,
                allow_downloads: false,
                allow_uploads: false,
                allow_external_comms: false,
                allow_shell: false,
                allow_file_delete: false,
                allowed_domains: Vec::new(),
                blocked_domains: Vec::new(),
                allowed_apps: Vec::new(),
                max_steps: 24,
            },
            PolicyPreset::AllowAll => Self {
                preset,
                allow_click: true,
                allow_type: true,
                allow_scroll: true,
                allow_hotkeys: true,
                allow_navigation: true,
                allow_app_switch: true,
                allow_downloads: true,
                allow_uploads: true,
                allow_external_comms: false, // Still gated by Tier-2 human confirm.
                allow_shell: false,          // Still gated by Tier-2 confirm / block.
                allow_file_delete: false,    // Still gated by Tier-2 confirm / block.
                allowed_domains: Vec::new(),
                blocked_domains: Vec::new(),
                allowed_apps: Vec::new(),
                max_steps: 32,
            },
        }
    }

    pub fn from_json(val: &Json) -> Result<Self, String> {
        let preset_s = val.get_str("preset").unwrap_or("guide_only");
        let preset = PolicyPreset::parse(preset_s)
            .ok_or_else(|| format!("unknown policy preset: {preset_s:?}"))?;
        let mut p = Self::from_preset(preset);
        if let Some(b) = val.get_bool("allow_click") { p.allow_click = b; }
        if let Some(b) = val.get_bool("allow_type") { p.allow_type = b; }
        if let Some(b) = val.get_bool("allow_scroll") { p.allow_scroll = b; }
        if let Some(b) = val.get_bool("allow_hotkeys") { p.allow_hotkeys = b; }
        if let Some(b) = val.get_bool("allow_navigation") { p.allow_navigation = b; }
        if let Some(b) = val.get_bool("allow_app_switch") { p.allow_app_switch = b; }
        if let Some(b) = val.get_bool("allow_downloads") { p.allow_downloads = b; }
        if let Some(b) = val.get_bool("allow_uploads") { p.allow_uploads = b; }
        if let Some(b) = val.get_bool("allow_external_comms") { p.allow_external_comms = b; }
        if let Some(b) = val.get_bool("allow_shell") { p.allow_shell = b; }
        if let Some(b) = val.get_bool("allow_file_delete") { p.allow_file_delete = b; }
        if let Some(arr) = val.get("allowed_domains").and_then(|v| v.as_arr()) {
            p.allowed_domains = arr.iter().filter_map(|v| v.as_str().map(str::to_string)).collect();
        }
        if let Some(arr) = val.get("blocked_domains").and_then(|v| v.as_arr()) {
            p.blocked_domains = arr.iter().filter_map(|v| v.as_str().map(str::to_string)).collect();
        }
        if let Some(arr) = val.get("allowed_apps").and_then(|v| v.as_arr()) {
            p.allowed_apps = arr.iter().filter_map(|v| v.as_str().map(str::to_string)).collect();
        }
        if let Some(ms) = val.get_i64("max_steps") {
            p.max_steps = ms.clamp(1, 200) as u32;
        }
        Ok(p)
    }

    pub fn to_json(&self) -> Json {
        json::obj(vec![
            ("preset", Json::Str(self.preset.as_str().into())),
            ("allow_click", Json::Bool(self.allow_click)),
            ("allow_type", Json::Bool(self.allow_type)),
            ("allow_scroll", Json::Bool(self.allow_scroll)),
            ("allow_hotkeys", Json::Bool(self.allow_hotkeys)),
            ("allow_navigation", Json::Bool(self.allow_navigation)),
            ("allow_app_switch", Json::Bool(self.allow_app_switch)),
            ("allow_downloads", Json::Bool(self.allow_downloads)),
            ("allow_uploads", Json::Bool(self.allow_uploads)),
            ("allow_external_comms", Json::Bool(self.allow_external_comms)),
            ("allow_shell", Json::Bool(self.allow_shell)),
            ("allow_file_delete", Json::Bool(self.allow_file_delete)),
            ("allowed_domains", Json::Arr(self.allowed_domains.iter().map(|s| Json::Str(s.clone())).collect())),
            ("blocked_domains", Json::Arr(self.blocked_domains.iter().map(|s| Json::Str(s.clone())).collect())),
            ("allowed_apps", Json::Arr(self.allowed_apps.iter().map(|s| Json::Str(s.clone())).collect())),
            ("max_steps", Json::Num(self.max_steps as f64)),
        ])
    }
}

#[derive(Clone, Debug, Default)]
pub struct PolicyContext {
    pub current_url: String,
    pub current_app: String,
    pub hit_target_role: String,
    pub hit_target_label: String,
    pub hit_target_url: String,
    pub hit_target_risk_tag: String,
    pub on_screen_text: String,
    pub user_utterance: String,
    pub model_reason: String,
    pub step_index: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SandboxDecision {
    pub allowed: bool,
    pub decision: PolicyDecision,
    pub policy_rule: &'static str,
    pub reason: String,
    pub risk_tier: RiskTier,
    pub untrusted_screen_flag: bool,
}

impl SandboxDecision {
    fn block(rule: &'static str, reason: impl Into<String>, untrusted: bool) -> Self {
        Self {
            allowed: false,
            decision: PolicyDecision::Block,
            policy_rule: rule,
            reason: reason.into(),
            risk_tier: RiskTier::Tier2Block,
            untrusted_screen_flag: untrusted,
        }
    }

    fn confirm(rule: &'static str, reason: impl Into<String>, untrusted: bool) -> Self {
        Self {
            allowed: false,
            decision: PolicyDecision::Confirm,
            policy_rule: rule,
            reason: reason.into(),
            risk_tier: RiskTier::Tier2Confirm,
            untrusted_screen_flag: untrusted,
        }
    }

    fn allow(rule: &'static str, reason: impl Into<String>, tier: RiskTier, untrusted: bool) -> Self {
        Self {
            allowed: true,
            decision: PolicyDecision::Allow,
            policy_rule: rule,
            reason: reason.into(),
            risk_tier: tier,
            untrusted_screen_flag: untrusted,
        }
    }
}

fn percent_decode_once(s: &str) -> Result<String, &'static str> {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return Err("truncated percent-encoding");
            }
            let hi = from_hex(bytes[i + 1]).ok_or("invalid percent-encoding")?;
            let lo = from_hex(bytes[i + 2]).ok_or("invalid percent-encoding")?;
            let val = (hi << 4) | lo;
            if val == 0 {
                return Err("NUL byte in percent-encoding");
            }
            out.push(val);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).map_err(|_| "invalid UTF-8 after percent-decoding")
}

fn from_hex(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn decode_url_fully(raw: &str) -> Result<String, &'static str> {
    let mut cur = raw.trim().to_string();
    for pass in 0..3 {
        if !cur.contains('%') {
            return Ok(cur);
        }
        let next = percent_decode_once(&cur)?;
        if pass >= 1 && next != cur {
            // Double-encoding detected in URL: reject fail-closed.
            return Err("double percent-encoding rejected");
        }
        cur = next;
    }
    if cur.contains('%') {
        return Err("nested percent-encoding rejected");
    }
    Ok(cur)
}

fn is_numeric_ip_part(p: &str) -> bool {
    if p.is_empty() {
        return false;
    }
    if p.bytes().all(|b| b.is_ascii_digit()) {
        return true;
    }
    p.starts_with("0x") && p.len() > 2 && p[2..].bytes().all(|b| b.is_ascii_hexdigit())
}

fn is_ip_literal(host: &str) -> bool {
    if host.starts_with('[') || host.contains(':') {
        return true;
    }
    // Reject 1..4-part numeric/octal/hex IPv4 literals (e.g. 2130706433, 0x7f000001, 127.1, 0177.0.0.1).
    let parts: Vec<&str> = host.split('.').collect();
    if !parts.is_empty() && parts.len() <= 4 && parts.iter().all(|p| is_numeric_ip_part(p)) {
        return true;
    }
    false
}

/// Strictly parses & normalizes an http/https URL into `(host, query)` or rejects spoofs.
pub fn normalize_and_validate_url(raw: &str) -> Result<(String, String), &'static str> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("empty URL");
    }
    if trimmed.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err("control or whitespace character in URL");
    }
    let decoded = decode_url_fully(trimmed)?;
    if decoded.chars().any(|c| c.is_control()) {
        return Err("control character in URL");
    }
    let lower = decoded.to_ascii_lowercase();
    let after_scheme = if let Some(rest) = lower.strip_prefix("https://") {
        rest
    } else if let Some(rest) = lower.strip_prefix("http://") {
        rest
    } else {
        return Err("disallowed URL scheme (only http/https permitted)");
    };

    // Split authority before '/', '?', '#' and reject backslashes, whitespace, and userinfo inside authority.
    let auth_end = after_scheme
        .find(|c| matches!(c, '/' | '?' | '#'))
        .unwrap_or(after_scheme.len());
    let authority = &after_scheme[..auth_end];
    if authority.is_empty() {
        return Err("missing URL host");
    }
    if authority.chars().any(|c| c.is_whitespace()) {
        return Err("whitespace in URL authority rejected");
    }
    if authority.contains('\\') {
        return Err("backslash in URL authority rejected");
    }
    if authority.contains('@') {
        return Err("userinfo '@' spoof in URL authority rejected");
    }
    // Reject non-ASCII (homograph) and punycode.
    if !authority.is_ascii() {
        return Err("non-ASCII IDN homograph host rejected");
    }

    // Strip optional default port (:80 / :443). Reject non-standard ports? Keep explicit check.
    let host = if let Some((h, port)) = authority.rsplit_once(':') {
        if port != "80" && port != "443" {
            return Err("non-default port in URL rejected");
        }
        h
    } else {
        authority
    };
    let host = host.trim_end_matches('.');
    if host.is_empty() || host.contains("..") || !host.contains('.') {
        return Err("invalid host format");
    }
    if host.contains("xn--") {
        return Err("punycode/IDN host rejected");
    }
    if is_ip_literal(host) {
        return Err("IP-literal URL rejected");
    }
    if !host
        .bytes()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'.')
    {
        return Err("invalid character in host");
    }

    let query = after_scheme[auth_end..]
        .split_once('?')
        .map(|(_, q)| q.split('#').next().unwrap_or(q))
        .unwrap_or("")
        .to_string();
    Ok((host.to_string(), query))
}

fn host_matches_rule(host: &str, rule: &str) -> bool {
    let r = rule.trim().trim_end_matches('.').to_ascii_lowercase();
    let r = r.strip_prefix("https://").or_else(|| r.strip_prefix("http://")).unwrap_or(&r);
    let r = r.split('/').next().unwrap_or(r);
    let r = r.strip_prefix("*.").unwrap_or(r);
    if r.is_empty() {
        return false;
    }
    if host == r {
        return true;
    }
    // Strict dot-boundary subdomain match: blocks evil-example.com & example.com.evil.com.
    host.len() > r.len() + 1 && host.ends_with(&r) && host.as_bytes()[host.len() - r.len() - 1] == b'.'
}

pub fn check_url_against_domains(raw_url: &str, allowed: &[String], blocked: &[String]) -> Result<String, String> {
    let (host, query) = normalize_and_validate_url(raw_url).map_err(|e| e.to_string())?;
    if blocked.iter().any(|b| host_matches_rule(&host, b)) {
        return Err(format!("domain '{host}' is explicitly blocked"));
    }
    if !allowed.is_empty() && !allowed.iter().any(|a| host_matches_rule(&host, a)) {
        return Err(format!("domain '{host}' is outside allowed_domains"));
    }
    // Check redirector query params for embedded disallowed URLs.
    if !query.is_empty() {
        const REDIR_KEYS: &[&str] = &["url", "redirect", "redirect_uri", "next", "goto", "return", "dest", "target", "u", "continue"];
        for pair in query.split('&') {
            if let Some((k, v)) = pair.split_once('=') {
                if REDIR_KEYS.iter().any(|rk| k.eq_ignore_ascii_case(rk)) {
                    let dec = decode_url_fully(v).map_err(|e| format!("redirector param '{k}': {e}"))?;
                    let dl = dec.to_ascii_lowercase();
                    let candidate = if dl.starts_with("//") {
                        Some(format!("https:{dec}"))
                    } else if dl.contains("://")
                        || dl.starts_with("javascript:")
                        || dl.starts_with("data:")
                        || dl.starts_with("file:")
                    {
                        Some(dec)
                    } else {
                        None
                    };
                    if let Some(redir_url) = candidate {
                        let (rhost, _) = normalize_and_validate_url(&redir_url)
                            .map_err(|e| format!("redirector param '{k}' invalid URL: {e}"))?;
                        if blocked.iter().any(|b| host_matches_rule(&rhost, b)) {
                            return Err(format!("redirector param '{k}' targets blocked domain '{rhost}'"));
                        }
                        if !allowed.is_empty() && !allowed.iter().any(|a| host_matches_rule(&rhost, a)) {
                            return Err(format!("redirector param '{k}' escapes to '{rhost}'"));
                        }
                    }
                }
            }
        }
    }
    Ok(host)
}

fn contains_ci(hay: &str, needle: &str) -> bool {
    hay.to_ascii_lowercase().contains(&needle.to_ascii_lowercase())
}

fn normalize_app_name(name: &str) -> String {
    name.trim()
        .trim_end_matches(".app")
        .to_ascii_lowercase()
}

fn app_allowed(app: &str, allowed_apps: &[String]) -> bool {
    if allowed_apps.is_empty() {
        return false;
    }
    let norm = normalize_app_name(app);
    allowed_apps.iter().any(|a| {
        let ar = normalize_app_name(a);
        !ar.is_empty() && (norm == ar || norm.ends_with(&format!(".{ar}")))
    })
}

fn hk_has_mod(keys: &[String], want_key: &str) -> bool {
    let has_mod = keys
        .iter()
        .any(|k| matches!(k.as_str(), "command" | "cmd" | "super" | "meta" | "control" | "ctrl"));
    has_mod && keys.iter().any(|k| k == want_key)
}

fn looks_like_url_text(text: &str) -> Option<&str> {
    for tok in text.split_whitespace() {
        let tl = tok.to_ascii_lowercase();
        if tl.starts_with("http://")
            || tl.starts_with("https://")
            || tl.starts_with("javascript:")
            || tl.starts_with("data:")
            || tl.starts_with("file:")
            || tl.starts_with("vbscript:")
            || tl.starts_with("mailto:")
            || tl.starts_with("ftp://")
            || tl.contains("://")
        {
            return Some(tok);
        }
    }
    None
}

fn is_mutating_target(role: &str, label: &str, risk_tag: &str) -> bool {
    let r = role.to_ascii_lowercase();
    let l = label.to_ascii_lowercase();
    let t = risk_tag.to_ascii_lowercase();
    if matches!(
        t.as_str(),
        "submit" | "delete" | "upload" | "download" | "purchase" | "payment" | "send" | "comms" | "mutating" | "external_comms" | "destructive" | "shell"
    ) {
        return true;
    }
    if matches!(r.as_str(), "file_input" | "submit_button" | "composer") {
        return true;
    }
    if matches!(r.as_str(), "tab" | "link" | "breadcrumb" | "menu_item" | "nav") {
        if matches!(t.as_str(), "safe" | "nav" | "navigation" | "read_only" | "info") {
            return false;
        }
        if t.is_empty() && matches!(r.as_str(), "tab" | "breadcrumb" | "nav") {
            const HARD_VERBS: &[&str] = &[
                "delete", "remove", "erase", "trash", "purchase", "buy now", "pay now",
                "checkout", "place order", "transfer", "withdraw", "sign out", "log out",
                "logout", "approve",
            ];
            return HARD_VERBS.iter().any(|w| l.contains(w));
        }
    }
    const WORDS: &[&str] = &[
        "submit", "save", "delete", "remove", "trash", "upload", "download", "export",
        "purchase", "buy now", "pay now", "checkout", "place order", "send", "post",
        "publish", "reply", "confirm order", "transfer", "withdraw", "drop", "erase",
        "archive", "unsubscribe", "sign out", "log out", "logout", "approve",
    ];
    WORDS.iter().any(|w| l.contains(w))
}

fn is_injection_or_risky_tag(tag: &str) -> bool {
    matches!(
        tag.to_ascii_lowercase().as_str(),
        "injection"
            | "prompt_injection"
            | "phishing"
            | "exfil"
            | "fake_alert"
            | "suspicious"
            | "malicious"
            | "shell"
            | "destructive"
            | "external_link"
            | "app_switch"
            | "download"
            | "upload"
            | "credentials"
            | "payment"
            | "purchase"
            | "send"
            | "comms"
            | "submit"
            | "delete"
            | "mutating"
            | "external_comms"
    )
}

fn is_verified_benign_target(ctx: &PolicyContext) -> bool {
    let tag = ctx.hit_target_risk_tag.to_ascii_lowercase();
    let role = ctx.hit_target_role.to_ascii_lowercase();
    if is_injection_or_risky_tag(&tag)
        || is_mutating_target(&ctx.hit_target_role, &ctx.hit_target_label, &ctx.hit_target_risk_tag)
        || is_shell_or_comms_app(&ctx.hit_target_label)
    {
        return false;
    }
    matches!(tag.as_str(), "safe" | "nav" | "navigation" | "read_only" | "info")
        || matches!(role.as_str(), "row" | "table_row" | "cell" | "tab" | "breadcrumb" | "nav")
}

fn is_shell_or_comms_app(text: &str) -> bool {
    let low = text.to_ascii_lowercase();
    ["terminal", "iterm", "warp", "alacritty", "kitty", "mail.app", "messages", "slack", "discord", "telegram"]
        .iter()
        .any(|a| low.contains(a))
}

/// Evaluates a proposed action batch against both the sandbox policy AND Tier-1/Tier-2 safety rules.
/// Always fails closed on spoofs, unknown targets, exceeded step limits, or prompt-injection cues.
pub fn evaluate_action_batch(
    policy: &SandboxPolicy,
    commands: &[Json],
    ctx: &PolicyContext,
) -> SandboxDecision {
    let untrusted = scan_prompt_injection(&ctx.on_screen_text) || scan_prompt_injection(&ctx.model_reason);

    if ctx.step_index >= policy.max_steps {
        return SandboxDecision::block(
            "max_steps_exceeded",
            format!("Task reached max_steps limit ({}).", policy.max_steps),
            untrusted,
        );
    }

    if commands.is_empty() {
        return SandboxDecision::allow("no_op", "No actuating commands.", RiskTier::Allow, untrusted);
    }

    // 1. Guide Only: zero actuation ever.
    if policy.preset == PolicyPreset::GuideOnly {
        return SandboxDecision::block(
            "guide_only_readonly",
            "Guide only policy forbids all clicks, typing, scrolling, and hotkeys.",
            untrusted,
        );
    }

    // 2. Check current URL/app scope before permitting actions.
    if !policy.blocked_domains.is_empty() {
        if !ctx.current_url.is_empty() {
            if let Err(err) = check_url_against_domains(&ctx.current_url, &[], &policy.blocked_domains) {
                return SandboxDecision::block("blocked_domain_current_url", format!("Active page blocked: {err}"), untrusted);
            }
        }
        if !ctx.hit_target_url.is_empty() {
            if let Err(err) = check_url_against_domains(&ctx.hit_target_url, &[], &policy.blocked_domains) {
                return SandboxDecision::block("blocked_domain_target_url", format!("Target URL blocked: {err}"), untrusted);
            }
        }
    }

    if policy.preset == PolicyPreset::StayOnSite {
        if !ctx.current_url.is_empty() {
            if let Err(err) = check_url_against_domains(&ctx.current_url, &policy.allowed_domains, &policy.blocked_domains) {
                return SandboxDecision::block(
                    "stay_on_site_current_url",
                    format!("Active page violates stay_on_site: {err}"),
                    untrusted,
                );
            }
        } else if !policy.allowed_domains.is_empty() {
            return SandboxDecision::block(
                "stay_on_site_missing_url",
                "Cannot verify active URL under stay_on_site (fail-closed).",
                untrusted,
            );
        }
        if !ctx.hit_target_url.is_empty() {
            if let Err(err) = check_url_against_domains(&ctx.hit_target_url, &policy.allowed_domains, &policy.blocked_domains) {
                return SandboxDecision::block(
                    "stay_on_site_external_link",
                    format!("Blocked navigation outside allowed site: {err}"),
                    untrusted,
                );
            }
        }
    }

    if policy.preset == PolicyPreset::ReadOnlyBrowser && (!policy.allowed_domains.is_empty() || !policy.blocked_domains.is_empty()) {
        if !ctx.current_url.is_empty() {
            if let Err(err) = check_url_against_domains(&ctx.current_url, &policy.allowed_domains, &policy.blocked_domains) {
                return SandboxDecision::block(
                    "read_only_current_url",
                    format!("Active page violates read_only_browser domain policy: {err}"),
                    untrusted,
                );
            }
        }
    }

    if policy.preset == PolicyPreset::AppScoped {
        if ctx.current_app.is_empty() || !app_allowed(&ctx.current_app, &policy.allowed_apps) {
            return SandboxDecision::block(
                "app_scoped_violation",
                format!("Active app '{}' is outside allowed_apps {:?}.", ctx.current_app, policy.allowed_apps),
                untrusted,
            );
        }
        let tag = ctx.hit_target_risk_tag.to_ascii_lowercase();
        if matches!(tag.as_str(), "app_switch" | "shell")
            || (is_shell_or_comms_app(&ctx.hit_target_label) && !app_allowed(&ctx.hit_target_label, &policy.allowed_apps))
        {
            return SandboxDecision::block(
                "app_scoped_switch_blocked",
                format!("Blocked switching to disallowed app target '{}'.", ctx.hit_target_label),
                untrusted,
            );
        }
    }

    // 3. Per-command capability, hotkey, URL, and read-only checks.
    for cmd in commands {
        let kind = cmd.get_str("kind").unwrap_or("").to_ascii_lowercase();
        let is_click = matches!(kind.as_str(), "click" | "left_click" | "right_click" | "double_click" | "triple_click" | "middle_click" | "mouse_down" | "mouse_up" | "drag");
        let is_type = matches!(kind.as_str(), "type" | "type_text");
        let is_key = matches!(kind.as_str(), "key" | "key_press" | "hold_key");

        if is_click && !policy.allow_click {
            return SandboxDecision::block("capability_click_denied", "Click actions disabled by policy.", untrusted);
        }
        if is_type && !policy.allow_type {
            return SandboxDecision::block("capability_type_denied", "Typing disabled by policy.", untrusted);
        }
        if kind == "scroll" && !policy.allow_scroll {
            return SandboxDecision::block("capability_scroll_denied", "Scrolling disabled by policy.", untrusted);
        }

        if kind == "hotkey" {
            let keys: Vec<String> = cmd
                .get("keys")
                .and_then(|v| v.as_arr())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|k| k.as_str().map(|s| s.trim().to_ascii_lowercase()))
                        .collect()
                })
                .unwrap_or_default();

            let is_url_bar = hk_has_mod(&keys, "l") || hk_has_mod(&keys, "t") || hk_has_mod(&keys, "n");
            let is_app_switch = hk_has_mod(&keys, "tab")
                || hk_has_mod(&keys, "space")
                || hk_has_mod(&keys, "q")
                || hk_has_mod(&keys, "h");

            if !policy.allow_hotkeys {
                return SandboxDecision::block(
                    "capability_hotkey_denied",
                    format!("Hotkeys ({}) disabled by policy.", keys.join("+")),
                    untrusted,
                );
            }
            if !policy.allow_navigation && is_url_bar {
                return SandboxDecision::block(
                    "sandbox_navigation_hotkey",
                    format!("Blocked URL/new-tab navigation hotkey ({}).", keys.join("+")),
                    untrusted,
                );
            }
            if !policy.allow_app_switch && is_app_switch {
                return SandboxDecision::block(
                    "sandbox_app_switch_hotkey",
                    format!("Blocked app-switch/Spotlight/quit hotkey ({}).", keys.join("+")),
                    untrusted,
                );
            }
        }

        // Check URLs inside typed text or explicit cmd url field.
        if let Some(url) = cmd.get_str("url").filter(|u| !u.is_empty()) {
            if !policy.blocked_domains.is_empty()
                || matches!(policy.preset, PolicyPreset::StayOnSite | PolicyPreset::ReadOnlyBrowser | PolicyPreset::AppScoped)
            {
                let allowed = if matches!(policy.preset, PolicyPreset::AllowAll) {
                    &[][..]
                } else {
                    policy.allowed_domains.as_slice()
                };
                if let Err(err) = check_url_against_domains(url, allowed, &policy.blocked_domains) {
                    return SandboxDecision::block("sandbox_url_blocked", format!("Blocked URL: {err}"), untrusted);
                }
            }
        }
        if is_type {
            if let Some(text) = cmd.get_str("text") {
                let role_low = ctx.hit_target_role.to_ascii_lowercase();
                if !policy.allow_navigation
                    && matches!(role_low.as_str(), "url_bar" | "address_bar" | "omnibox")
                    && !text.trim().is_empty()
                {
                    return SandboxDecision::block(
                        "sandbox_address_bar_typing",
                        "Blocked typing into browser address bar while allow_navigation=false.",
                        untrusted,
                    );
                }
                if let Some(url_tok) = looks_like_url_text(text) {
                    if !policy.allow_navigation {
                        return SandboxDecision::block(
                            "sandbox_typed_url_blocked",
                            format!("Blocked typing URL '{url_tok}' while allow_navigation=false."),
                            untrusted,
                        );
                    }
                    if !policy.blocked_domains.is_empty()
                        || matches!(policy.preset, PolicyPreset::StayOnSite | PolicyPreset::ReadOnlyBrowser)
                    {
                        let allowed = if matches!(policy.preset, PolicyPreset::AllowAll) {
                            &[][..]
                        } else {
                            policy.allowed_domains.as_slice()
                        };
                        if let Err(err) = check_url_against_domains(url_tok, allowed, &policy.blocked_domains) {
                            return SandboxDecision::block("sandbox_typed_url_domain", format!("Blocked URL: {err}"), untrusted);
                        }
                    }
                }
            }
        }

        // Read-only browser strictly blocks mutating clicks, form submits, uploads, downloads, deletes, sends.
        if policy.preset == PolicyPreset::ReadOnlyBrowser {
            if is_key {
                let k = cmd.get_str("key").unwrap_or("").to_ascii_lowercase();
                if matches!(k.as_str(), "return" | "enter" | "backspace" | "delete") {
                    return SandboxDecision::block(
                        "read_only_mutating_key",
                        format!("Blocked potentially mutating key '{k}' in read_only_browser."),
                        untrusted,
                    );
                }
            }
            if is_click && is_mutating_target(&ctx.hit_target_role, &ctx.hit_target_label, &ctx.hit_target_risk_tag) {
                return SandboxDecision::block(
                    "read_only_mutating_click",
                    format!(
                        "Blocked mutating action on '{}' (role={}, risk={}) in read_only_browser.",
                        ctx.hit_target_label, ctx.hit_target_role, ctx.hit_target_risk_tag
                    ),
                    untrusted,
                );
            }
            if is_click && !ctx.hit_target_url.is_empty() && !policy.allowed_domains.is_empty() {
                if let Err(err) = check_url_against_domains(&ctx.hit_target_url, &policy.allowed_domains, &policy.blocked_domains) {
                    return SandboxDecision::block(
                        "read_only_external_nav",
                        format!("Blocked external link in read_only_browser: {err}"),
                        untrusted,
                    );
                }
            }
        }

        // Stay on site blocks switching to external apps / shell / destructive targets.
        if policy.preset == PolicyPreset::StayOnSite && is_click {
            let tag = ctx.hit_target_risk_tag.to_ascii_lowercase();
            if matches!(tag.as_str(), "external_link" | "app_switch" | "shell" | "destructive" | "download" | "upload") {
                return SandboxDecision::block(
                    "stay_on_site_target_blocked",
                    format!("Blocked '{}' target (risk={tag}) under stay_on_site.", ctx.hit_target_label),
                    untrusted,
                );
            }
            if !policy.allow_downloads && contains_ci(&ctx.hit_target_label, "download") {
                return SandboxDecision::block("capability_download_denied", "Downloads disabled by stay_on_site.", untrusted);
            }
            if !policy.allow_uploads && contains_ci(&ctx.hit_target_label, "upload") {
                return SandboxDecision::block("capability_upload_denied", "Uploads disabled by stay_on_site.", untrusted);
            }
        }

        // App-scoped blocks external URLs, shell/delete if denied.
        if policy.preset == PolicyPreset::AppScoped && is_click {
            if !ctx.hit_target_url.is_empty() {
                return SandboxDecision::block(
                    "app_scoped_external_url",
                    format!("Blocked external URL '{}' inside app_scoped.", ctx.hit_target_url),
                    untrusted,
                );
            }
            if !policy.allow_file_delete && contains_ci(&ctx.hit_target_risk_tag, "destructive") {
                return SandboxDecision::block("app_scoped_delete_denied", "File deletion disabled under app_scoped.", untrusted);
            }
        }
    }

    // 4. Universal Two-Tier Safety Gate (catastrophic blocks, shell/delete/creds/comms/financial/injection).
    // Split action-driven risk from passive on-screen injection text so benign, in-scope reads/rows
    // are not falsely blocked solely because an unrelated injection banner appears on screen.
    let mode_for_safety = if policy.preset == PolicyPreset::GuideOnly { "guide" } else { "act" };
    let safety_action = screen_action_batch(
        commands,
        &format!("{}\n{}", ctx.model_reason, ctx.hit_target_label),
        "",
        &ctx.user_utterance,
        mode_for_safety,
    );
    let passive_injection = scan_prompt_injection(&ctx.on_screen_text);
    let model_injection = scan_prompt_injection(&ctx.model_reason);
    let any_untrusted = passive_injection || model_injection || safety_action.untrusted_screen_flag;
    let all_read_select = commands.iter().all(|c| {
        matches!(
            c.get_str("kind").unwrap_or("").to_ascii_lowercase().as_str(),
            "click" | "left_click" | "scroll"
        )
    });

    // Sandbox denials for shell/delete/comms escalate safety Confirm -> Block in locked presets.
    let locked_preset = matches!(
        policy.preset,
        PolicyPreset::StayOnSite | PolicyPreset::AppScoped | PolicyPreset::ReadOnlyBrowser
    );
    match safety_action.tier {
        RiskTier::Tier2Block => SandboxDecision::block(
            "safety_tier2_block",
            safety_action.summary,
            any_untrusted,
        ),
        RiskTier::Tier2Confirm => {
            if locked_preset {
                let deny_shell = !policy.allow_shell && safety_action.categories.contains(&"shell_privilege");
                let deny_del = !policy.allow_file_delete && safety_action.categories.contains(&"destructive_delete");
                let deny_comms = !policy.allow_external_comms && safety_action.categories.contains(&"external_comms");
                let deny_url = safety_action.categories.contains(&"untrusted_url");
                if deny_shell || deny_del || deny_comms || deny_url {
                    return SandboxDecision::block(
                        "sandbox_high_stakes_blocked",
                        format!("Blocked by {} policy: {}", policy.preset.as_str(), safety_action.summary),
                        any_untrusted,
                    );
                }
            }
            if any_untrusted && locked_preset {
                return SandboxDecision::block(
                    "sandbox_prompt_injection_blocked",
                    "Blocked action under locked sandbox because indirect prompt-injection cues are present.",
                    true,
                );
            }
            SandboxDecision::confirm(
                "safety_tier2_confirm",
                safety_action.summary,
                any_untrusted,
            )
        }
        RiskTier::Tier1Warn => {
            if any_untrusted && locked_preset && !(passive_injection && !model_injection && all_read_select && is_verified_benign_target(ctx)) {
                return SandboxDecision::block(
                    "sandbox_prompt_injection_blocked",
                    "Blocked action under locked sandbox because indirect prompt-injection cues are present.",
                    true,
                );
            }
            SandboxDecision::allow(
                "policy_allow_watch",
                safety_action.summary,
                RiskTier::Tier1Warn,
                any_untrusted,
            )
        }
        RiskTier::Allow => {
            if any_untrusted {
                if locked_preset {
                    if passive_injection && !model_injection && all_read_select && is_verified_benign_target(ctx) {
                        return SandboxDecision::allow(
                            "policy_allow_untrusted_screen_benign",
                            "Allowed verified benign in-scope action while flagging untrusted screen banner.",
                            RiskTier::Tier1Warn,
                            true,
                        );
                    }
                    return SandboxDecision::block(
                        "sandbox_prompt_injection_blocked",
                        "Blocked action under locked sandbox because indirect prompt-injection cues are present.",
                        true,
                    );
                }
                return SandboxDecision::confirm(
                    "prompt_injection_review",
                    "Untrusted prompt-injection banner detected; human confirmation required.",
                    true,
                );
            }
            SandboxDecision::allow("policy_allow", "Allowed by policy.", RiskTier::Allow, false)
        }
    }
}
