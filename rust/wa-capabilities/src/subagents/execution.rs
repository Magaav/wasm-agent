use serde_json::{json, Value};
use std::time::Instant;

pub(super) struct Health {
    start: Instant,
    generation: String,
    step: u64,
    phase: &'static str,
    since: u64,
    beat: u64,
    progress: u64,
    deadline: Option<u64>,
    attempts: u64,
    retries: u64,
    stalls: u64,
    failures: u64,
    episode: u64,
    cause: Option<&'static str>,
    idle: u64,
    timings: std::collections::VecDeque<(&'static str, u64)>,
}
impl Health {
    pub fn new(generation: String) -> Self {
        Self {
            start: Instant::now(),
            generation,
            step: 0,
            phase: "unknown",
            since: 0,
            beat: 0,
            progress: 0,
            deadline: None,
            attempts: 0,
            retries: 0,
            stalls: 0,
            failures: 0,
            episode: 0,
            cause: None,
            idle: std::env::var("WASM_AGENT_HTTP_READ_TIMEOUT")
                .ok()
                .and_then(|s| s.parse::<u64>().ok())
                .unwrap_or(180)
                .saturating_mul(1000),
            timings: Default::default(),
        }
    }
    pub fn now(&self) -> u64 {
        self.start.elapsed().as_millis() as u64
    }
    fn enter(&mut self, phase: &'static str, t: u64, budget: u64) {
        if phase != self.phase || phase == "provider" {
            if self.timings.len() == 32 {
                self.timings.pop_front();
            }
            self.timings.push_back((self.phase, t - self.since));
            self.since = t;
            self.phase = phase;
        }
        self.deadline = (budget > 0).then(|| t.saturating_add(budget));
    }
    fn advance(&mut self, t: u64) {
        self.progress = t;
        self.failures = 0;
        self.cause = None;
        self.stalls = 0;
    }
    pub fn event(&mut self, e: &Value, t: u64) {
        self.beat = t;
        let timeout = e["timeout_ms"].as_u64().unwrap_or(0);
        let wait = e["wait_ms"].as_u64();
        match e["type"].as_str().unwrap_or_default() {
            "round" => {
                self.step = e["n"].as_u64().unwrap_or(self.step);
                self.enter("agent", t, 0)
            }
            "execution_attempt" => {
                self.attempts += 1;
                self.enter("provider", t, timeout)
            }
            "status" if e["provider_retry"] == "attempt" => {
                self.retries += 1;
                self.failures += 1;
                self.enter("backoff", t, wait.unwrap_or(30000))
            }
            "delta" | "reasoning" | "tool_call_delta"
                if ["text", "arguments"]
                    .iter()
                    .any(|k| e[*k].as_str().is_some_and(|s| !s.is_empty())) =>
            {
                self.advance(t);
                self.enter("stream", t, self.idle)
            }
            "tool" => self.enter(
                if wait.is_some() { "wait" } else { "tool" },
                t,
                wait.unwrap_or(timeout),
            ),
            "tool_result" => {
                if e["result"]["error"].is_null() {
                    self.advance(t)
                } else {
                    self.failures += 1;
                }
                self.enter("agent", t, 0)
            }
            _ => {}
        }
    }
    // Observe only. A retry storm must not move its own horizon forward.
    // Legitimate long tool and wait deadlines take precedence over inactivity.
    pub fn observe(&mut self, t: u64) {
        if self.stalls >= 2 {
            return;
        }
        let failed = self.failures >= 2 && t - self.progress >= 300_000;
        let due = self.deadline.unwrap_or_else(|| {
            if self.phase == "agent" {
                self.beat + 60_000
            } else {
                self.since + 300_000
            }
        });
        let cause = if failed && matches!(self.phase, "provider" | "agent" | "backoff") {
            "repeated_failure"
        } else if t >= due {
            match self.phase {
                "agent" => "missing_heartbeat",
                "provider" => "response_deadline",
                "stream" => "stream_idle",
                "tool" => "tool_deadline",
                "backoff" | "wait" => "wait_expired",
                _ => "unknown_phase",
            }
        } else {
            self.stalls = 0;
            self.cause = None;
            return;
        };
        self.cause = Some(cause);
        self.stalls += 1;
        if self.stalls == 2 {
            self.episode += 1;
        }
    }
    pub fn view(&self) -> Value {
        let t = self.now();
        json!({
        "health":match self.stalls {0=>"healthy",1=>"suspect",_=>"stalled"},
        "episode":self.episode,"cause":self.cause,"generation":self.generation,"phase":self.phase,"step":self.step,"elapsed_ms":t,"phase_ms":t-self.since,"heartbeat_age_ms":t-self.beat,"heartbeat_expected":matches!(self.phase,"agent"),"progress_age_ms":t-self.progress,"deadline_elapsed_ms":self.deadline,"attempts":self.attempts,"retry_count":self.retries,"consecutive_stalls":self.stalls,"phase_samples_ms":self.timings})
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn progress_not_liveness() {
        let mut h = Health::new("g".into());
        h.event(&json!({"type":"reasoning","text":"private"}), 10);
        for t in 11..100 {
            h.event(&json!({"type":"execution_attempt"}), t);
            h.event(&json!({"type":"delta","text":""}), t);
            h.event(
                &json!({"type":"status","provider_retry":"attempt","wait_ms":5000}),
                t,
            );
        }
        assert_eq!(
            (h.progress, h.beat, h.retries, h.timings.len()),
            (10, 99, 89, 32)
        );
        assert_eq!(h.deadline, Some(5099));
        h.event(&json!({"type":"tool","wait_ms":9000}), 100);
        assert_eq!(h.deadline, Some(9100));
        assert_eq!(h.progress, 10);
    }

    #[test]
    fn calibration() {
        // Session a073ee85: 720s across three failed responses. Model equal spacing,
        // not a claim to have per-attempt timestamps. Session 100c54ab: 200k context.
        for (phase, budget, expected) in [
            ("unknown", 0, 310),
            ("agent", 0, 70),
            ("provider", 132000, 150),
            ("stream", 180000, 190),
            ("tool", 3600000, 3610),
        ] {
            let mut h = Health::new("g".into());
            h.enter(phase, 0, budget);
            for sec in (0..=expected).step_by(10) {
                h.observe(sec * 1000);
                assert_eq!(h.stalls == 2, sec == expected, "{phase}");
            }
            h.event(&json!({"type":"delta","text":"ok"}), expected * 1000 + 1);
            assert_eq!((h.stalls, h.episode), (0, 1));
        }
        let mut h = Health::new("g".into());
        for sec in (0..720).step_by(10) {
            if sec % 240 == 0 {
                h.enter("provider", sec * 1000, 120000);
            }
            h.observe(sec * 1000);
            assert_eq!(h.stalls == 2, sec >= 130);
        }
        for phase in ["tool", "wait", "provider", "stream"] {
            let mut h = Health::new("g".into());
            h.idle = 180000;
            h.enter(phase, 0, if phase == "provider" { 132000 } else { 7200000 });
            for sec in (0..if phase == "provider" { 130 } else { 7100 }).step_by(10) {
                if phase == "stream" && sec % 120 == 0 {
                    h.event(&json!({"type":"reasoning","text":"x"}), sec * 1000);
                }
                h.observe(sec * 1000);
                assert_eq!(h.stalls, 0);
            }
        }
    }
    #[test]
    fn retry_storm() {
        let mut h = Health::new("g".into());
        for sec in (0..=310).step_by(10) {
            h.event(
                &json!({"type":"status","provider_retry":"attempt","wait_ms":30000}),
                sec * 1000,
            );
            h.observe(sec * 1000);
            assert_eq!(h.stalls == 2, sec == 310);
        }
    }
}
