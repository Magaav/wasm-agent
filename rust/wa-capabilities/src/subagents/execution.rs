use serde_json::{json, Value};
use std::time::Instant;

fn nonblank(value: &Value) -> bool {
    value.as_str().is_some_and(|s| !s.trim().is_empty())
}

pub(super) struct Health {
    start: Instant,
    generation: String,
    step: u64,
    phase: &'static str,
    since: u64,
    beat: u64,
    progress: u64,
    progress_kind: Option<&'static str>,
    deadline: Option<u64>,
    attempts: u64,
    retries: u64,
    stalls: u64,
    first_failure: Option<u64>,
    failure_pending: bool,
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
            progress_kind: None,
            deadline: None,
            attempts: 0,
            retries: 0,
            stalls: 0,
            first_failure: None,
            failure_pending: false,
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
        // Do not stitch missed deadlines across attempts. Intentional waits
        // also break a failure sequence, but never rearm a confirmed stall.
        if phase == "wait" {
            self.first_failure = None;
            self.failure_pending = false;
        }
        if self.stalls == 1 && (phase == "wait" || self.cause != Some("repeated_failure")) {
            self.stalls = 0;
            self.cause = None;
        }
        self.deadline = (budget > 0).then(|| t.saturating_add(budget));
    }
    fn attempt(&mut self, t: u64, budget: u64) {
        self.attempts += 1;
        self.enter("provider", t, budget)
    }
    fn failure(&mut self, t: u64) {
        let first = *self.first_failure.get_or_insert(t);
        self.failure_pending = t - first >= 300_000;
    }
    fn retry(&mut self, t: u64, wait: Option<u64>) {
        self.retries += 1;
        self.failure(t);
        self.enter("backoff", t, wait.unwrap_or(30000))
    }
    fn fragment(&mut self, t: u64) {
        self.advance(t, "fragment");
        self.enter("stream", t, self.idle)
    }
    fn advance(&mut self, t: u64, kind: &'static str) {
        self.progress_kind = Some(kind);
        self.progress = t;
        self.first_failure = None;
        self.failure_pending = false;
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
            "execution_attempt" => self.attempt(t, timeout),
            "retry" | "execution_retry" if e["state"] == "attempting" => {
                // subscription_wire retries inside one provider call. They inherit
                // its original window, not a new full request budget.
                let budget = e["window_ms"].as_u64().map_or(timeout, |window| {
                    window
                        .saturating_sub(e["elapsed_ms"].as_u64().unwrap_or(0))
                        .max(1)
                });
                self.attempt(t, budget)
            }
            "execution_end" => {
                if e["meaningful"] == true {
                    self.advance(t, "reply");
                }
                self.enter("agent", t, 0)
            }
            "status" if e["provider_retry"] == "attempt" => self.retry(t, wait),
            "retry" | "execution_retry" if e["state"] == "waiting" => self.retry(t, wait),
            "execution_delta" => self.fragment(t),
            "delta" | "reasoning" | "reasoning_delta" | "commentary_delta" | "pending_delta"
                if e["complete"] != true && nonblank(&e["text"]) =>
            {
                self.fragment(t)
            }
            "tool_call_delta" if nonblank(&e["arguments"]) => self.fragment(t),
            "tool" => self.enter(
                if wait.is_some() { "wait" } else { "tool" },
                t,
                wait.unwrap_or(timeout),
            ),
            "tool_result" => {
                if e["failed"] == true
                    || e["result"]["ok"] == false
                    || !e["result"]["error"].is_null()
                {
                    self.failure(t);
                } else if self.phase != "wait"
                    && e["cancelled"] != true
                    && e["result"]["cancelled"] != true
                    && e["result"]["settled"] != false
                    && e["waiting"] != true
                    && e["result"]["deferred"] != true
                    && !e["result"].is_null()
                {
                    self.advance(t, "tool");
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
        // Measure the span of actual failures, not the age of progress.
        let failed = std::mem::take(&mut self.failure_pending);
        let due = self.deadline.unwrap_or_else(|| {
            if self.phase == "agent" {
                self.beat + 60_000
            } else {
                self.since + 300_000
            }
        });
        let cause = if failed {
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
        } else if self.cause == Some("repeated_failure") {
            // A quiet in-budget retry cannot confirm the loop. Wait for
            // another failure, even if that takes several sampler intervals.
            return;
        } else {
            self.stalls = 0;
            self.cause = None;
            return;
        };
        if self.cause != Some(cause) {
            self.stalls = 0;
        }
        self.cause = Some(cause);
        self.stalls += 1;
        if self.stalls == 2 {
            self.episode += 1;
        }
    }
    pub fn view(&self) -> Value {
        self.view_at(self.now())
    }
    fn view_at(&self, t: u64) -> Value {
        json!({
            "generation":self.generation, "step":self.step, "phase":self.phase,
            "elapsed_ms":t, "phase_ms":t-self.since,
            "heartbeat_expected":self.phase=="agent", "heartbeat_age_ms":t-self.beat,
            "last_progress_elapsed_ms":self.progress_kind.map(|_| self.progress),
            "last_progress_kind":self.progress_kind, "progress_age_ms":t-self.progress,
            "deadline_elapsed_ms":self.deadline,
            "attempts":self.attempts, "retry_count":self.retries,
            "health":match self.stalls {0=>"healthy",1=>"suspect",_=>"stalled"},
            "episode":self.episode, "cause":self.cause, "consecutive_stalls":self.stalls,
            "phase_samples_ms":self.timings
        })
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
        let view = h.view_at(100);
        assert_eq!(view["last_progress_elapsed_ms"], 10);
        assert_eq!(view["progress_age_ms"], 90);
        assert_eq!(view["heartbeat_age_ms"], 1);
        assert_eq!(view["heartbeat_expected"], false);
        assert_eq!(view["phase_ms"], 1);
        assert!(!view.to_string().contains("private"));
        let samples = view["phase_samples_ms"].as_array().unwrap();
        assert_eq!(samples.len(), 32);
        assert_eq!(samples[0], json!(["backoff", 1]));
        assert_eq!(samples[31], json!(["provider", 0]));
        h.event(&json!({"type":"tool","wait_ms":9000}), 100);
        assert_eq!(h.deadline, Some(9100));
        assert_eq!(h.progress, 10);
    }

    #[test]
    fn calibration() {
        // Session a073ee85: 720s across three failed responses. Model equal spacing,
        // not a claim to have per-attempt timestamps.
        for (phase, budget, expected) in [
            ("unknown", 0, 310),
            ("agent", 0, 70),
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
        for phase in ["tool", "wait", "stream"] {
            let mut h = Health::new("g".into());
            h.idle = 180000;
            h.enter(phase, 0, 7200000);
            for sec in (0..7100).step_by(10) {
                if phase == "stream" && sec % 120 == 0 {
                    h.event(&json!({"type":"reasoning","text":"x"}), sec * 1000);
                }
                h.observe(sec * 1000);
                assert_eq!(h.stalls, 0);
            }
        }
    }

    #[test]
    fn prefill_response_budgets() {
        // Match test-stream-cut-recovery.lua's 200k execution_attempt markers.
        // No headers, timeout return or retry before the indicated sample.
        for (budget, suspect, stalled) in [(120_000, 120, 130), (132_000, 140, 150)] {
            let mut h = Health::new("fixture".into());
            h.event(&json!({"type":"execution_attempt","timeout_ms":budget}), 0);
            assert_eq!(h.deadline, Some(budget));
            for sec in (0..=stalled).step_by(10) {
                h.observe(sec * 1000);
                if sec < suspect {
                    assert_eq!(h.stalls, 0);
                } else {
                    assert_eq!(h.stalls, if sec == suspect { 1 } else { 2 });
                    assert_eq!(h.cause, Some("response_deadline"));
                }
            }
            h.event(&json!({"type":"delta","text":"ok"}), stalled * 1000 + 1);
            assert_eq!((h.stalls, h.episode), (0, 1));
        }

        // Only the extended process cap admits a healthy 130s prefill.
        let mut h = Health::new("fixture".into());
        h.event(&json!({"type":"execution_attempt","timeout_ms":132000}), 0);
        for sec in (0..=130).step_by(10) {
            h.observe(sec * 1000);
            assert_eq!(h.stalls, 0);
        }
        h.event(&json!({"type":"execution_end","meaningful":true}), 130_000);
        assert_eq!((h.progress, h.episode), (130_000, 0));
    }

    #[test]
    fn patient_retry_and_measured_wait_are_not_loops() {
        let mut h = Health::new("fixture".into());
        // provider.lua 23e10898: replay the endpoints of the 7-16ms
        // broken-pipe range, then inject a healthy 350s subscription retry.
        h.retry(7, Some(1));
        h.retry(23, Some(1));
        h.attempt(24, 360_000);
        for t in (10000..=350000).step_by(10000) {
            h.observe(t);
            assert_eq!(h.stalls, 0);
        }
        h.event(&json!({"type":"execution_end","meaningful":true}), 350024);
        // LANDING-QUEUE.md #7: measured queue wait, synthetic budget.
        h.event(&json!({"type":"tool","wait_ms":220000}), 350025);
        h.observe(560000);
        h.event(&json!({"type":"tool_result","result":{}}), 568025);
        assert_eq!(h.timings.back(), Some(&("wait", 218000)));
        assert_eq!(h.stalls, 0);
    }

    #[test]
    fn slow_failures_need_fresh_confirmation() {
        let mut h = Health::new("fixture".into());
        for t in (0..=500000).step_by(10000) {
            if t % 100000 == 0 {
                h.event(&json!({"type":"tool_result","failed":true}), t);
                h.event(&json!({"type":"tool","timeout_ms":120000}), t);
            }
            h.observe(t);
            assert_eq!(
                h.stalls,
                match t {
                    0..=299999 => 0,
                    300000..=399999 => 1,
                    _ => 2,
                }
            );
        }
        assert_eq!(h.cause, Some("repeated_failure"));
        h.event(&json!({"type":"tool_result","result":{"ok":true}}), 500001);
        assert_eq!((h.stalls, h.episode), (0, 1));
    }

    #[test]
    fn separate_attempts_do_not_share_missed_deadlines() {
        let mut h = Health::new("fixture".into());
        h.attempt(0, 9000);
        h.observe(10000);
        h.attempt(11000, 9000);
        h.observe(20000);
        assert_eq!(h.stalls, 1);
        h.observe(30000);
        assert_eq!(h.stalls, 2);
    }

    #[test]
    fn expired_backoffs_do_not_hide_a_retry_storm() {
        let mut h = Health::new("fixture".into());
        for sec in (0..=310).step_by(10) {
            h.retry(sec * 1000, Some(500));
            h.observe(sec * 1000 + 1000);
            assert_eq!(h.stalls == 2, sec == 310);
        }
        assert_eq!(h.cause, Some("repeated_failure"));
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
    #[test]
    fn subscription_reconnect_does_not_buy_progress() {
        let mut h = Health::new("generation".into());
        h.event(&json!({"type":"round","n":5}), 0);
        let view = h.view_at(0);
        assert_eq!(view["step"], 5);
        assert_eq!(view["heartbeat_expected"], true);
        assert!(view["last_progress_elapsed_ms"].is_null());
        h.event(&json!({"type":"execution_attempt","timeout_ms":5000}), 1);
        h.event(&json!({"type":"pending_delta","text":"token"}), 10);
        h.event(&json!({"type":"retry","state":"interrupted"}), 12);
        h.event(&json!({"type":"retry","state":"waiting","wait_ms":100}), 20);
        assert_eq!((h.phase, h.deadline), ("backoff", Some(120)));
        h.event(
            &json!({"type":"retry","state":"attempting","window_ms":5000,"elapsed_ms":119}),
            120,
        );
        h.event(&json!({"type":"retry","state":"recovered"}), 200);
        assert_eq!(
            (h.deadline, h.attempts, h.retries, h.progress),
            (Some(5001), 2, 1, 10)
        );
        h.event(&json!({"type":"execution_end","meaningful":false}), 300);
        h.event(
            &json!({"type":"reasoning","complete":true,"text":"aggregate duplicate"}),
            301,
        );
        assert_eq!((h.phase, h.progress), ("agent", 10));
    }

    #[test]
    fn streamed_work_and_idle_clock() {
        let mut h = Health::new("fixture".into());
        h.idle = 1000;
        h.event(&json!({"type":"round","n":3}), 5);
        h.event(&json!({"type":"execution_attempt","timeout_ms":9000}), 10);
        for (t, event) in [
            (20, json!({"type":"reasoning_delta","text":"private"})),
            (30, json!({"type":"commentary_delta","text":"private"})),
            (40, json!({"type":"tool_call_delta","arguments":"private"})),
            (50, json!({"type":"delta","text":"private"})),
        ] {
            h.event(&event, t);
            assert_eq!((h.progress, h.deadline), (t, Some(t + 1000)));
        }
        for event in [
            json!({"type":"ping"}),
            // A cumulative UI preview can grow a truncation notice from padding alone.
            json!({"type":"decision","arguments_text":"… [preview only]","arguments_truncated":true}),
            json!({"type":"delta","text":"  "}),
            json!({"type":"tool_call_delta","arguments":""}),
            json!({"type":"status","text":"keepalive"}),
        ] {
            h.event(&event, 1049);
        }
        assert_eq!((h.beat, h.progress, h.deadline), (1049, 50, Some(1050)));
        h.observe(1050);
        h.observe(11050);
        assert_eq!((h.cause, h.stalls), (Some("stream_idle"), 2));
        h.event(&json!({"type":"execution_attempt"}), 11060);
        assert_eq!((h.progress, h.stalls), (50, 2));
        h.event(&json!({"type":"execution_end","meaningful":true}), 11100);
        assert_eq!((h.progress, h.stalls, h.phase), (11100, 0, "agent"));
    }

    #[test]
    fn await_completion_and_reconnects_do_not_rearm_a_stall() {
        let mut h = Health::new("fixture".into());
        h.event(&json!({"type":"execution_attempt","timeout_ms":1000}), 0);
        h.observe(1000);
        h.observe(11000);
        for (i, event) in [
            json!({"type":"retry","state":"waiting","wait_ms":500,"reason":"private"}),
            json!({"type":"retry","state":"attempting","window_ms":60000,"elapsed_ms":12000}),
            json!({"type":"retry","state":"recovered"}),
            json!({"type":"execution_end","meaningful":false}),
            json!({"type":"tool","name":"private","wait_ms":600000}),
            // A plain answer to an explicit await need not carry a pending marker.
            json!({"type":"tool_result","result":{"settled":true,"text":"private"}}),
        ]
        .iter()
        .enumerate()
        {
            h.event(event, 12000 + i as u64 * 1000);
        }
        let view = h.view_at(18000);
        assert_eq!(view["health"], "stalled");
        assert_eq!(view["progress_age_ms"], 18000);
        assert!(view["last_progress_kind"].is_null());
        assert!(!view.to_string().contains("private"));
        h.event(&json!({"type":"tool"}), 19000);
        h.event(&json!({"type":"tool_result","result":{"code":0}}), 20000);
        assert_eq!((h.progress, h.stalls, h.episode), (20000, 0, 1));
    }

    #[test]
    fn wait_and_non_success_are_not_progress() {
        let mut h = Health::new("fixture".into());
        h.event(&json!({"type":"tool","wait_ms":7200000}), 10);
        h.observe(7199999);
        assert_eq!((h.phase, h.deadline, h.stalls), ("wait", Some(7200010), 0));
        for event in [
            json!({"type":"tool_result","waiting":true,"result":{"state":"running"}}),
            json!({"type":"tool_result","result":{"deferred":true}}),
            json!({"type":"tool_result","result":{"settled":false}}),
            json!({"type":"tool_result","result":{"cancelled":true}}),
            json!({"type":"tool_result","result":{"ok":false}}),
            json!({"type":"tool_result","failed":true,"result":{"code":1}}),
            json!({"type":"tool_result","cancelled":true,"result":{}}),
        ] {
            h.event(&event, 7200000);
            assert_eq!(h.progress, 0);
        }
        h.event(&json!({"type":"tool_result","result":{"code":0}}), 7200001);
        assert_eq!(h.progress, 7200001);
    }
}
