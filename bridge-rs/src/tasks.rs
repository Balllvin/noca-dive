//! Per-turn and long-running multi-step task spawner & lifecycle manager.

use std::collections::{BTreeMap, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;

use crate::json::{self, Json};
use crate::protocol::now_ms;
use crate::sandbox::{PolicyPreset, SandboxPolicy};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TaskStatus {
    Queued,
    Running,
    Paused,
    Confirming,
    Completed,
    Failed,
    Blocked,
    Cancelled,
}

impl TaskStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            TaskStatus::Queued => "queued",
            TaskStatus::Running => "running",
            TaskStatus::Paused => "paused",
            TaskStatus::Confirming => "confirming",
            TaskStatus::Completed => "completed",
            TaskStatus::Failed => "failed",
            TaskStatus::Blocked => "blocked",
            TaskStatus::Cancelled => "cancelled",
        }
    }

    pub fn is_active(self) -> bool {
        matches!(self, TaskStatus::Queued | TaskStatus::Running | TaskStatus::Paused | TaskStatus::Confirming)
    }
}

#[derive(Clone, Debug)]
pub struct TaskStepEvent {
    pub step: u32,
    pub ts_ms: i64,
    pub kind: String,
    pub summary: String,
    pub policy_rule: String,
    pub ok: bool,
}

impl TaskStepEvent {
    pub fn to_json(&self) -> Json {
        json::obj(vec![
            ("step", Json::Num(self.step as f64)),
            ("ts_ms", Json::Num(self.ts_ms as f64)),
            ("kind", Json::Str(self.kind.clone())),
            ("summary", Json::Str(self.summary.clone())),
            ("policy_rule", Json::Str(self.policy_rule.clone())),
            ("ok", Json::Bool(self.ok)),
        ])
    }
}

#[derive(Clone, Debug)]
pub struct TaskRecord {
    pub task_id: String,
    pub goal: String,
    pub kind: String, // "turn" | "task"
    pub policy: SandboxPolicy,
    pub step_count: u32,
    pub status: TaskStatus,
    pub last_summary: String,
    pub steer_notes: VecDeque<String>,
    pub timeline: Vec<TaskStepEvent>,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
}

impl TaskRecord {
    pub fn to_json(&self, include_timeline: bool) -> Json {
        let mut pairs = vec![
            ("task_id", Json::Str(self.task_id.clone())),
            ("goal", Json::Str(self.goal.clone())),
            ("kind", Json::Str(self.kind.clone())),
            ("policy", self.policy.to_json()),
            ("policy_preset", Json::Str(self.policy.preset.as_str().into())),
            ("step_count", Json::Num(self.step_count as f64)),
            ("max_steps", Json::Num(self.policy.max_steps as f64)),
            ("status", Json::Str(self.status.as_str().into())),
            ("last_summary", Json::Str(self.last_summary.clone())),
            ("created_at_ms", Json::Num(self.created_at_ms as f64)),
            ("updated_at_ms", Json::Num(self.updated_at_ms as f64)),
        ];
        if include_timeline {
            pairs.push((
                "timeline",
                Json::Arr(self.timeline.iter().map(TaskStepEvent::to_json).collect()),
            ));
        }
        json::obj(pairs)
    }
}

pub struct TaskManager {
    seq: AtomicU64,
    tasks: Mutex<BTreeMap<String, TaskRecord>>,
}

impl Default for TaskManager {
    fn default() -> Self {
        Self::new()
    }
}

impl TaskManager {
    pub fn new() -> Self {
        Self {
            seq: AtomicU64::new(0),
            tasks: Mutex::new(BTreeMap::new()),
        }
    }

    pub fn spawn_turn(&self, instruction: &str, policy: SandboxPolicy) -> TaskRecord {
        self.spawn_inner(instruction, "turn", policy)
    }

    pub fn spawn_task(&self, goal: &str, policy: SandboxPolicy) -> TaskRecord {
        self.spawn_inner(goal, "task", policy)
    }

    fn spawn_inner(&self, goal: &str, kind: &str, mut policy: SandboxPolicy) -> TaskRecord {
        if kind == "turn" && policy.max_steps > 4 {
            policy.max_steps = 4;
        }
        let n = self.seq.fetch_add(1, Ordering::Relaxed) + 1;
        let id = format!("tsk_{n:04}");
        let ts = now_ms();
        let rec = TaskRecord {
            task_id: id.clone(),
            goal: goal.to_string(),
            kind: kind.to_string(),
            policy,
            step_count: 0,
            status: TaskStatus::Running,
            last_summary: "Started.".into(),
            steer_notes: VecDeque::new(),
            timeline: Vec::new(),
            created_at_ms: ts,
            updated_at_ms: ts,
        };
        let mut guard = self.tasks.lock().unwrap();
        // Bound retained completed history to 64 records.
        if guard.len() >= 64 {
            if let Some(oldest) = guard
                .iter()
                .find(|(_, r)| !r.status.is_active())
                .map(|(k, _)| k.clone())
            {
                guard.remove(&oldest);
            }
        }
        guard.insert(id, rec.clone());
        rec
    }

    pub fn get(&self, task_id: &str) -> Option<TaskRecord> {
        self.tasks.lock().unwrap().get(task_id).cloned()
    }

    pub fn list(&self) -> Vec<TaskRecord> {
        let guard = self.tasks.lock().unwrap();
        let mut out: Vec<TaskRecord> = guard.values().cloned().collect();
        out.sort_by(|a, b| b.updated_at_ms.cmp(&a.updated_at_ms));
        out
    }

    pub fn pause(&self, task_id: &str) -> Option<TaskRecord> {
        let mut guard = self.tasks.lock().unwrap();
        let rec = guard.get_mut(task_id)?;
        if rec.status.is_active() {
            rec.status = TaskStatus::Paused;
            rec.last_summary = "Paused by user.".into();
            rec.updated_at_ms = now_ms();
        }
        Some(rec.clone())
    }

    pub fn resume(&self, task_id: &str) -> Option<TaskRecord> {
        let mut guard = self.tasks.lock().unwrap();
        let rec = guard.get_mut(task_id)?;
        if rec.status == TaskStatus::Paused {
            rec.status = TaskStatus::Running;
            rec.last_summary = "Resumed.".into();
            rec.updated_at_ms = now_ms();
        }
        Some(rec.clone())
    }

    pub fn steer(&self, task_id: &str, note: &str) -> Option<TaskRecord> {
        let mut guard = self.tasks.lock().unwrap();
        let rec = guard.get_mut(task_id)?;
        let clean = note.trim();
        if !clean.is_empty() && rec.status.is_active() {
            rec.steer_notes.push_back(clean.to_string());
            rec.timeline.push(TaskStepEvent {
                step: rec.step_count,
                ts_ms: now_ms(),
                kind: "steer".into(),
                summary: clean.chars().take(200).collect(),
                policy_rule: String::new(),
                ok: true,
            });
            rec.last_summary = format!("Steered: {}", clean.chars().take(120).collect::<String>());
            rec.updated_at_ms = now_ms();
        }
        Some(rec.clone())
    }

    pub fn take_steer(&self, task_id: &str) -> Option<String> {
        self.tasks.lock().unwrap().get_mut(task_id)?.steer_notes.pop_front()
    }

    pub fn cancel(&self, task_id: &str, reason: &str) -> Option<TaskRecord> {
        let mut guard = self.tasks.lock().unwrap();
        let rec = guard.get_mut(task_id)?;
        if rec.status.is_active() {
            rec.status = TaskStatus::Cancelled;
            rec.last_summary = reason.to_string();
            rec.updated_at_ms = now_ms();
        }
        Some(rec.clone())
    }

    pub fn record_step(&self, task_id: &str, kind: &str, summary: &str, policy_rule: &str, ok: bool) {
        let mut guard = self.tasks.lock().unwrap();
        if let Some(rec) = guard.get_mut(task_id) {
            rec.step_count += 1;
            rec.last_summary = summary.chars().take(240).collect();
            rec.updated_at_ms = now_ms();
            rec.timeline.push(TaskStepEvent {
                step: rec.step_count,
                ts_ms: rec.updated_at_ms,
                kind: kind.to_string(),
                summary: rec.last_summary.clone(),
                policy_rule: policy_rule.to_string(),
                ok,
            });
        }
    }

    pub fn finish(&self, task_id: &str, status: TaskStatus, summary: &str) {
        let mut guard = self.tasks.lock().unwrap();
        if let Some(rec) = guard.get_mut(task_id) {
            if rec.status.is_active() {
                rec.status = status;
                rec.last_summary = summary.chars().take(240).collect();
                rec.updated_at_ms = now_ms();
            }
        }
    }

    pub fn set_status(&self, task_id: &str, status: TaskStatus) {
        let mut guard = self.tasks.lock().unwrap();
        if let Some(rec) = guard.get_mut(task_id) {
            rec.status = status;
            rec.updated_at_ms = now_ms();
        }
    }

    pub fn default_policy_for_mode(mode: &str) -> SandboxPolicy {
        let preset = if mode == "guide" {
            PolicyPreset::GuideOnly
        } else {
            PolicyPreset::AllowAll
        };
        SandboxPolicy::from_preset(preset)
    }
}
