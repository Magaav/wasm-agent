//! Standalone text chat. No server, credential output, configurable origin or fallback.
use super::*;
use std::io::{self, BufRead, IsTerminal, Write};
use std::time::Duration;

const ENDPOINT: &str = "https://opencode.ai/zen/go/v1/chat/completions";
const MODEL: &str = "deepseek-v4.1-flash";

fn credential(state: &Value) -> Result<&str, String> {
    let meta = &state["meta"]["opencode-go"];
    if meta["configured"] != true || meta["enabled"] != true {
        return Err("go_chat_unavailable".into());
    }
    text(&state["values"], "opencode-go.key")
}

fn request(
    mut vault: Vault,
    actor: &Actor,
    mut body: Value,
    expected: Option<&str>,
    session: &str,
) -> Result<Value, String> {
    let (entry, state) = operator_state(&vault)?;
    if entry != LOCAL {
        return Err("go_chat_requires_standalone".into());
    }
    let key = credential(&state)?;
    if expected.is_some_and(|g| state["meta"]["opencode-go"]["generation"] != g) {
        return Err("go_stale_generation".into());
    }
    let stream = body["stream"] == true;
    let secrets: Vec<_> = state["values"]
        .as_object()
        .ok_or("broker_values")?
        .values()
        .filter_map(Value::as_str)
        .collect();
    scrub(&mut body, &secrets, false)?;
    if serde_json::to_vec(&body)
        .map_err(|_| "go_chat_encode")?
        .len()
        > LIMIT
    {
        return Err("go_chat_history_full".into());
    }
    let version = vault.get_meta(entry).ok_or("broker_missing")?.version;
    vault.note("provider-chat", actor, entry, version, "request")?;
    drop(vault);
    let config = ureq::Agent::config_builder()
        .proxy(None)
        .max_redirects(0)
        .http_status_as_error(false)
        .timeout_global(Some(Duration::from_secs(120)))
        .build();
    let agent = match std::env::var("WA_GO_RESOLVED_IP") {
        Ok(ip) => ureq::Agent::with_parts(
            config,
            ureq::unversioned::transport::DefaultConnector::default(),
            GoAddress(ip.parse().map_err(|_| "go_chat_dns")?),
        ),
        Err(_) => ureq::Agent::new_with_config(config),
    };
    let mut response = agent
        .post(ENDPOINT)
        .header("x-opencode-session", session)
        .header("Authorization", format!("Bearer {key}"))
        .send_json(&body)
        .map_err(|_| "go_chat_transport")?;
    if !response.status().is_success() {
        let status = response.status().as_u16();
        let msg = response
            .body_mut()
            .with_config()
            .limit(8192)
            .read_to_string()
            .unwrap_or_default()
            .to_lowercase();
        let categories = [
            "invalid api key",
            "invalid_api_key",
            "expired",
            "unauthorized",
            "balance",
            "quota",
            "subscription",
            "billing",
            "not supported",
            "disabled",
            "workspace",
            "model",
            "stream",
            "messages",
            "authentication",
            "invalid",
            "rate limit",
            "access",
            "plan",
            "blocked",
            "missing",
        ];
        let kind = categories
            .iter()
            .copied()
            .filter(|k| msg.contains(k))
            .collect::<Vec<_>>()
            .join(",");
        return Err(format!("go_chat_http_{status}:{kind}"));
    }
    if stream {
        use std::io::Read;
        let mut input = io::BufReader::new(response.body_mut().as_reader().take(32 << 20));
        let mut line = String::new();
        let mut out = io::stdout().lock();
        while input.read_line(&mut line).map_err(|_| "go_stream_read")? > 0 {
            if let Some(data) = line.trim_end().strip_prefix("data:") {
                if data.trim() == "[DONE]" {
                    writeln!(out, "data: [DONE]\n").map_err(|_| "go_stream_write")?;
                    return Ok(Value::Null);
                }
                let mut event: Value = serde_json::from_str(data).map_err(|_| "go_stream_json")?;
                scrub(&mut event, &secrets, false)?;
                writeln!(out, "data: {event}\n")
                    .and_then(|_| out.flush())
                    .map_err(|_| "go_stream_write")?;
            }
            line.clear();
        }
        return Err("go_stream_incomplete".into());
    }
    let mut result: Value = response
        .body_mut()
        .with_config()
        .limit(LIMIT as u64)
        .read_json()
        .map_err(|_| "go_chat_response")?;
    scrub(&mut result, &secrets, false)?;
    Ok(result)
}

pub(crate) fn forward(vault: Vault, actor: &Actor) -> Result<(), String> {
    use std::io::Read;
    let req: Value = serde_json::from_reader(io::stdin().lock().take((LIMIT + 1) as u64))
        .map_err(|_| "go_request")?;
    let session = text(&req, "session")?;
    if session.len() > 128
        || !session
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_:.".contains(&b))
    {
        return Err("go_session".into());
    }
    let body = req["body"].clone();
    if !body["messages"].is_array() || !body["model"].is_string() {
        return Err("go_request".into());
    }
    let result = request(vault, actor, body, Some(text(&req, "generation")?), session)?;
    if !result.is_null() {
        writeln!(io::stdout(), "{result}").map_err(|_| "go_output")?;
    }
    Ok(())
}

pub(crate) fn go_chat(
    open: impl Fn() -> Result<Vault, String>,
    actor: &Actor,
) -> Result<(), String> {
    let stdin = io::stdin();
    let session = rand_hex(16)?;
    let mut history = Vec::new();
    let mut lines = stdin.lock().lines();
    loop {
        if stdin.is_terminal() {
            eprint!("Go> ");
        }
        let Some(line) = lines.next() else { break };
        let prompt = line.map_err(|_| "go_chat_input")?;
        if prompt.trim() == "/exit" {
            break;
        }
        if prompt.trim().is_empty() {
            continue;
        }
        history.push(json!({"role":"user", "content":prompt}));
        let result = request(
            open()?,
            actor,
            json!({"model":MODEL,"messages":history,"stream":false}),
            None,
            &session,
        )?;
        let answer = text(&result["choices"][0]["message"], "content")?;
        let clean: String = answer
            .chars()
            .filter(|c| !c.is_control() || matches!(c, '\n' | '\t'))
            .collect();
        writeln!(io::stdout(), "{clean}").map_err(|_| "go_chat_output")?;
        history.push(json!({"role":"assistant", "content":answer}));
    }
    Ok(())
}

#[test]
fn go_chat_requires_enabled_credential() {
    let mut state = json!({"meta":{"opencode-go":{"configured":true,"enabled":false}},
        "values":{"opencode-go.key":"fixture"}});
    assert!(credential(&state).is_err());
    state["meta"]["opencode-go"]["enabled"] = json!(true);
    assert_eq!(credential(&state).unwrap(), "fixture");
    state["values"] = Value::Null;
    assert!(credential(&state).is_err());
}

// Static musl on Android has no resolv.conf. Only override DNS, not the TLS name or port.
#[derive(Debug)]
struct GoAddress(std::net::IpAddr);
impl ureq::unversioned::resolver::Resolver for GoAddress {
    fn resolve(
        &self,
        uri: &ureq::http::Uri,
        _: &ureq::config::Config,
        _: ureq::unversioned::transport::NextTimeout,
    ) -> Result<ureq::unversioned::resolver::ResolvedSocketAddrs, ureq::Error> {
        if uri.host() != Some("opencode.ai") || uri.scheme_str() != Some("https") {
            return Err(ureq::Error::HostNotFound);
        }
        let mut addresses = self.empty();
        addresses.push(std::net::SocketAddr::new(self.0, 443));
        Ok(addresses)
    }
}
