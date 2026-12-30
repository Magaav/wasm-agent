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
                }
                self.enter("agent", t, 0)
            }
            _ => {}
        }
    }
    pub fn view(&self) -> Value {
        let t = self.now();
        json!({"generation":self.generation,"phase":self.phase,"step":self.step,"elapsed_ms":t,"phase_ms":t-self.since,"heartbeat_age_ms":t-self.beat,"heartbeat_expected":matches!(self.phase,"agent"),"progress_age_ms":t-self.progress,"deadline_elapsed_ms":self.deadline,"attempts":self.attempts,"retry_count":self.retries,"consecutive_stalls":self.stalls,"phase_samples_ms":self.timings})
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
}
