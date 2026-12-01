//! A ureq transport that can be interrupted while it is silent.
//!
//! A provider that accepts a request and then says nothing blocks a body read
//! until the total body timeout. Chunk-boundary cancellation checks cannot reach
//! that read, so a cancel would wait out the timeout. This module owns the TCP
//! socket for the request, registers a clone with the runtime, and lets a cancel
//! from another thread `shutdown(Both)` it - which wakes the blocked read at once.
//!
//! The timeout budget is unchanged: the socket is set to the request's remaining
//! budget, not to a small poll interval, so a long healthy pause (a reasoning
//! model thinking) is not mistaken for a stall.

use std::io::{Read, Write};
use std::net::TcpStream;
#[cfg(unix)]
use std::os::unix::io::AsRawFd;
use std::time::Duration;
use std::sync::{Arc, atomic::{AtomicBool, Ordering}};
use ureq::config::Config;
use ureq::unversioned::resolver::DefaultResolver;
use ureq::unversioned::transport::{
    Buffers, ConnectProxyConnector, ConnectionDetails, Connector, Either, LazyBuffers, NextTimeout,
    RustlsConnector, Transport,
};
use ureq::Error;

/// Which budget ended a read, so a timeout can say WHICH bound fired instead of leaving ureq's bare phase
/// words ("timeout: receive body") to be read as "the provider died" (mission
/// body-timeout-never-ends-a-run, item 1: law 6, tools tell the truth).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Bound {
    /// The silence between two body reads: the stream stopped talking.
    Idle,
    /// The whole request's own deadline.
    Total,
    /// ureq's own phase deadline before the headers arrived (connect, TLS, response).
    Phase,
}

/// A duration as a reader reads it: milliseconds under a second, seconds above it.
fn span_text(span: Duration) -> String {
    let ms = span.as_millis();
    if ms < 1000 { format!("{ms} ms") }
    else if ms % 1000 == 0 { format!("{} s", ms / 1000) }
    else { format!("{:.1} s", span.as_secs_f64()) }
}

/// ureq 3 also considers the preceding response-header deadline during body
/// reads. Once headers arrive, SSE instead needs an idle-read limit and the
/// caller's overall deadline; a talking stream must not die at 120 seconds.
#[derive(Clone, Debug)]
pub struct StreamControl {
    headers_received: Arc<AtomicBool>,
    started: std::time::Instant,
    deadline: std::time::Instant,
    idle: Duration,
    /// The whole request's own deadline - never a cap on the body of a stream that is still talking.
    total: Duration,
    /// Who set that deadline, named: the caller's own seconds, or a subagent's remaining budget.
    owner: Arc<str>,
    /// Which bound the last failed read hit, and how long the request had been running then. Written on a
    /// failure path only and read only by explain, so a healthy read never touches it.
    fired: Arc<std::sync::Mutex<Option<(Bound, Duration)>>>,
}

impl StreamControl {
    pub fn received_headers(&self) {
        self.headers_received.store(true, Ordering::SeqCst);
    }

    fn note(&self, bound: Bound) {
        if let Ok(mut slot) = self.fired.lock() {
            if slot.is_none() { *slot = Some((bound, self.started.elapsed())); }
        }
    }

    /// ureq's own words name the PHASE; this names the BOUND that fired, how long it waited and who set the
    /// request's own total. The token provider_body_stalled is one a retry classifier can match, the way
    /// provider_stalled already is for a response that never arrived - so a reader, a log line and the retry
    /// predicate all read the same fact.
    pub fn explain(&self, text: String) -> String {
        let fired = self.fired.lock().ok().and_then(|slot| *slot);
        match fired {
            Some((Bound::Idle, elapsed)) => format!(
                "{text} (provider_body_stalled: no bytes for {}, the idle bound, after {} of the request; \
                 the request is bounded by a total of {} from {}, and nothing that was cut off was executed)",
                span_text(self.idle), span_text(elapsed), span_text(self.total), self.owner),
            Some((Bound::Total, elapsed)) => format!(
                "{text} (the request's own deadline of {} from {} expired after {})",
                span_text(self.total), self.owner, span_text(elapsed)),
            Some((Bound::Phase, _)) | None => text,
        }
    }

    fn read_budget(&self, timeout: NextTimeout) -> (Option<Duration>, ureq::Timeout, Bound) {
        let remaining = self.deadline.saturating_duration_since(std::time::Instant::now());
        if self.headers_received.load(Ordering::SeqCst) {
            if remaining <= self.idle { (Some(remaining), ureq::Timeout::Global, Bound::Total) }
            else { (Some(self.idle), ureq::Timeout::RecvBody, Bound::Idle) }
        } else {
            let phase = timeout.not_zero().map(|value| *value);
            if phase.is_none_or(|value| remaining <= value) {
                (Some(remaining), ureq::Timeout::Global, Bound::Total)
            } else { (phase, timeout.reason, Bound::Phase) }
        }
    }
}

fn is_timeout(error: &std::io::Error) -> bool {
    // Windows reports a socket timeout as `TimedOut`; Unix as `WouldBlock`.
    matches!(error.kind(), std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock)
}

/// Only set the OS timeout when it actually changes, the way ureq's own transport does.
fn update_timeout(
    timeout: NextTimeout,
    previous: &mut Option<std::time::Duration>,
    stream: &TcpStream,
    set: impl Fn(&TcpStream, Option<std::time::Duration>) -> std::io::Result<()>,
) -> std::io::Result<()> {
    // `not_zero` returns ureq's internal Duration; it derefs to std's.
    let next = timeout.not_zero().map(|value| *value);
    if next != *previous {
        set(stream, next)?;
        *previous = next;
    }
    Ok(())
}

#[derive(Debug)]
pub struct ShutdownTcpTransport {
    stream: TcpStream,
    buffers: LazyBuffers,
    timeout_write: Option<Duration>,
    timeout_read: Option<Duration>,
    stream_control: Option<StreamControl>,
    /// The slot entry this transport owns, released when it drops: a clone left in the slot keeps the
    /// connection open (see subagents::NEXT_SOCKET_ID).
    registered: Option<u64>,
}

impl Drop for ShutdownTcpTransport {
    fn drop(&mut self) {
        if let Some(id) = self.registered {
            crate::subagents::unregister_active_socket(id);
        }
    }
}

impl ShutdownTcpTransport {
    fn new(stream: TcpStream, stream_control: Option<StreamControl>) -> Self {
        // The registration happens here, not at connect(), so the clone and the transport that owns it
        // live and die together.
        let registered = crate::subagents::register_active_socket(&stream);
        ShutdownTcpTransport {
            stream,
            buffers: LazyBuffers::new(128 * 1024, 128 * 1024),
            timeout_write: None,
            timeout_read: None,
            stream_control,
            registered,
        }
    }
}

impl Transport for ShutdownTcpTransport {
    fn buffers(&mut self) -> &mut dyn Buffers {
        &mut self.buffers
    }

    fn transmit_output(&mut self, amount: usize, timeout: NextTimeout) -> Result<(), Error> {
        if let Some(control) = &self.stream_control {
            let remaining = control.deadline.saturating_duration_since(std::time::Instant::now());
            if remaining.is_zero() { return Err(Error::Timeout(ureq::Timeout::Global)); }
            let wait = timeout.not_zero().map(|value| (*value).min(remaining)).unwrap_or(remaining);
            self.stream.set_write_timeout(Some(wait)).map_err(Error::Io)?;
            self.timeout_write = Some(wait);
            let output = &self.buffers.output()[..amount];
            return self.stream.write_all(output).map_err(|error| {
                if is_timeout(&error) { Error::Timeout(ureq::Timeout::Global) } else { Error::Io(error) }
            });
        }
        update_timeout(timeout, &mut self.timeout_write, &self.stream, |stream, value| {
            stream.set_write_timeout(value)
        })
        .map_err(Error::Io)?;
        let output = &self.buffers.output()[..amount];
        match self.stream.write_all(output) {
            Ok(()) => Ok(()),
            Err(error) if is_timeout(&error) => Err(Error::Timeout(timeout.reason)),
            Err(error) => Err(Error::Io(error)),
        }
    }

    fn await_input(&mut self, timeout: NextTimeout) -> Result<bool, Error> {
        // EVERY caller of this transport has a cancellation to observe: a child through its own flag,
        // the interactive CLI and a node run through the same probe (host::run_cancel_requested reads
        // the CLI interrupt too). The read that used to be one blocking call for a caller with no task
        // is what made Esc wait for the provider next byte (measured 23/11: 21 s, and a mid-stream
        // silence outlasted the run) - so every read that HAS a phase budget now polls it, and the
        // interrupt also shuts the socket down. The one remaining blocking read is the phase with no
        // budget at all (a TLS handshake), handled below by name.
        // A task may be cancelled while this read is silent. `shutdown` on a
        // duplicated handle does not wake a blocked `recv` on Windows (measured: the
        // read stays blocked with the socket open), so wait in short slices and
        // re-check the cancellation flag. A slice timeout is a POLL, not a failure:
        // the read is retried, so a long healthy pause before the first token is not
        // cut short, and the request's own budget still bounds the whole wait.
        let (budget, reason, bound) = self.stream_control.as_ref().map(|control| control.read_budget(timeout))
            .unwrap_or_else(|| (timeout.not_zero().map(|value| *value), timeout.reason, Bound::Phase));
        let started = std::time::Instant::now();
        // A phase with NO budget of its own (ureq passes none during a TLS handshake, and none for a
        // caller that configured no timeout): one read on the socket's own timeout, exactly as ureq's
        // own transport does. Polling here was a bug with a name - see the TLS anchor test: the slices
        // swallowed the phase deadline, the handshake never finished and the caller was told the
        // CONNECT had timed out. A cancel still reaches this read, because the interrupt shuts the
        // socket down (subagents::shutdown_foreground_sockets) rather than waiting to be polled.
        if budget.is_none() {
            self.stream.set_read_timeout(None).map_err(Error::Io)?;
            self.timeout_read = None;
            let input = self.buffers.input_append_buf();
            let amount = match self.stream.read(input) {
                Ok(amount) => amount,
                Err(error) if is_timeout(&error) => return Err(Error::Timeout(reason)),
                Err(error) => return Err(Error::Io(error)),
            };
            self.buffers.input_appended(amount);
            return Ok(amount > 0);
        }
        // 50 ms, not 250: this slice is the fallback wake (where shutting the socket down does not
        // wake a blocked read), and it is inside the 300 ms a stop is allowed to take. A silent wait
        // costs twenty wakeups a second, which is nothing beside the read it is polling.
        let slice = std::time::Duration::from_millis(50);
        loop {
            if crate::host::run_cancel_requested() {
                return Err(Error::Timeout(reason));
            }
            let wait = match budget {
                Some(total) => {
                    let elapsed = started.elapsed();
                    if elapsed >= total {
                        // Which bound fired travels with the error out to the host, which names it in the
                        // failure text: a body stall and the request's own deadline are different facts.
                        if let Some(control) = &self.stream_control { control.note(bound); }
                        return Err(Error::Timeout(reason));
                    }
                    (total - elapsed).min(slice)
                }
                None => slice,
            };
            self.stream.set_read_timeout(Some(wait)).map_err(Error::Io)?;
            self.timeout_read = Some(wait);
            let input = self.buffers.input_append_buf();
            match self.stream.read(input) {
                Ok(amount) => {
                    self.buffers.input_appended(amount);
                    return Ok(amount > 0);
                }
                Err(error) if is_timeout(&error) => continue,
                Err(error) => return Err(Error::Io(error)),
            }
        }
    }

    fn is_open(&mut self) -> bool {
        // ureq's own probe reads a byte to find out whether the peer is gone, which CONSUMES it. That is
        // survivable for a pooled plain-text connection and fatal for a TLS one: the byte can be the first
        // of a ServerHello, and dropping it leaves rustls waiting for a record that will never come
        // (measured 23/11: the private-CA anchor test stalled in the handshake for the whole connect
        // budget and was reported as Timeout(Connect) - the symptom that led here). This peeks instead:
        // MSG_PEEK answers the same question and consumes nothing.
        #[cfg(unix)]
        {
            let mut byte = [0u8];
            let peeked = unsafe {
                libc::recv(self.stream.as_raw_fd(), byte.as_mut_ptr() as *mut libc::c_void, 1, libc::MSG_PEEK)
            };
            if peeked > 0 { return false; } // bytes already here: the peer spoke unprompted at EOF
            if peeked == 0 { return false; } // an orderly close
            let error = std::io::Error::last_os_error();
            matches!(error.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::Interrupted
                | std::io::ErrorKind::TimedOut)
        }
        #[cfg(not(unix))]
        {
            // Windows has no MSG_PEEK on a std TcpStream and a consuming probe is the hazard above, so
            // the answer is the safe one: a transport this module built is open until a read says else.
            true
        }
    }

    fn is_tls(&self) -> bool {
        false
    }
}

/// Opens TCP sockets and registers them so a cancel can wake a silent read.
#[derive(Debug)]
pub struct ShutdownTcpConnector {
    stream_control: Option<StreamControl>,
}

impl<In: Transport> Connector<In> for ShutdownTcpConnector {
    type Out = Either<In, ShutdownTcpTransport>;

    fn connect(
        &self,
        details: &ConnectionDetails,
        chained: Option<In>,
    ) -> Result<Option<Self::Out>, Error> {
        if let Some(transport) = chained {
            // A proxy connector already opened a socket (and my connector ran for
            // it through `run_connector`), so pass it through.
            return Ok(Some(Either::A(transport)));
        }
        let connect = details
            .timeout
            .not_zero()
            .map(|value| *value)
            .unwrap_or(std::time::Duration::from_secs(10));
        let connect = self.stream_control.as_ref().map(|control|
            connect.min(control.deadline.saturating_duration_since(std::time::Instant::now()))).unwrap_or(connect);
        if connect.is_zero() { return Err(Error::Timeout(ureq::Timeout::Global)); }
        let mut last_error = None;
        for address in details.addrs.iter() {
            match TcpStream::connect_timeout(address, connect) {
                Ok(stream) => {
                    if details.config.no_delay() {
                        let _ = stream.set_nodelay(true);
                    }
                    // The handle that lets another thread shut this read down: registered inside
                    // ShutdownTcpTransport::new, which takes it back when the transport drops.
                    // Close the window between a cancel arriving and this socket being
                    // registered: if it was already requested, the read that is about to
                    // block must not wait for a chunk that may never come.
                    if crate::host::run_cancel_requested() {
                        let _ = stream.shutdown(std::net::Shutdown::Both);
                    }
                    return Ok(Some(Either::B(ShutdownTcpTransport::new(stream, self.stream_control.clone()))));
                }
                Err(error) => last_error = Some(error),
            }
        }
        Err(match last_error {
            Some(error) => Error::Io(error),
            None => Error::ConnectionFailed,
        })
    }
}

/// Build an agent whose TCP reads can be interrupted by `shutdown`.
pub fn agent(config: Config) -> ureq::Agent {
    let chain = ConnectProxyConnector::default()
        .chain(ShutdownTcpConnector { stream_control: None })
        .chain(RustlsConnector::default());
    ureq::Agent::with_parts(config, chain, DefaultResolver::default())
}

/// One stream owns its phase marker and deadline; pooled requests never share it.
///
/// THE BODY HAS NO UREQ TOTAL (29/11). ureq's `timeout_recv_body` is "max total duration for receiving the response
/// body ... not restarted for each read" (ureq 3.4.2, config.rs), and the node configured it with the READ timeout
/// (180 s) meaning "each read": every provider stream that talked for longer than that was cut mid-answer with
/// "timeout: receive body". Measured here: a body sending a chunk every 100 ms died at exactly the configured
/// 500 ms. A stream's body is bounded by THIS transport instead - `idle` per read once the headers are in, and
/// `total` as the whole request's deadline (StreamControl::read_budget) - so the builder's body total is
/// removed here, whatever the caller set, and a caller cannot hand one in by mistake.
pub fn stream_agent(
    config: ureq::config::ConfigBuilder<ureq::typestate::AgentScope>,
    idle: Duration,
    total: Duration,
    owner: impl Into<Arc<str>>,
) -> (ureq::Agent, StreamControl) {
    let config = config.timeout_recv_body(None).build();
    let started = std::time::Instant::now();
    let control = StreamControl {
        headers_received: Arc::new(AtomicBool::new(false)),
        started,
        deadline: started + total,
        idle,
        total,
        owner: owner.into(),
        fired: Arc::new(std::sync::Mutex::new(None)),
    };
    let chain = ConnectProxyConnector::default()
        .chain(ShutdownTcpConnector { stream_control: Some(control.clone()) })
        .chain(RustlsConnector::default());
    (ureq::Agent::with_parts(config, chain, DefaultResolver::default()), control)
}

#[cfg(test)]
mod streaming_timeout_tests {
    use super::*;
    use std::net::TcpListener;

    fn server(header_delay: Duration, gap: Duration, chunks: usize) -> (String, std::thread::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/stream", listener.local_addr().unwrap());
        let worker = std::thread::spawn(move || {
            let (mut socket, _) = listener.accept().unwrap();
            socket.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
            socket.set_write_timeout(Some(Duration::from_secs(3))).unwrap();
            let mut bytes = Vec::new();
            let mut byte = [0];
            while socket.read(&mut byte).unwrap_or(0) == 1 {
                bytes.push(byte[0]);
                if bytes.ends_with(b"\r\n\r\n") { break; }
            }
            std::thread::sleep(header_delay);
            if socket.write_all(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n").is_err() { return; }
            for _ in 0..chunks {
                std::thread::sleep(gap);
                if socket.write_all(b"3\r\nx\n\n\r\n").is_err() { return; }
            }
            let _ = socket.write_all(b"0\r\n\r\n");
        });
        (url, worker)
    }

    // The production shape: a response deadline and a body "read" timeout. stream_agent must neutralise the latter.
    fn config() -> ureq::config::ConfigBuilder<ureq::typestate::AgentScope> {
        ureq::Agent::config_builder().proxy(None)
            .timeout_recv_response(Some(Duration::from_millis(250)))
            .timeout_recv_body(Some(Duration::from_millis(500)))
    }

    #[test]
    fn healthy_stream_outlives_header_timeout() {
        let (url, worker) = server(Duration::ZERO, Duration::from_millis(100), 12);
        let (agent, control) = stream_agent(config(), Duration::from_millis(500), Duration::from_secs(5), "test body");
        let response = agent.get(&url).call().unwrap();
        control.received_headers();
        let mut body = String::new();
        response.into_body().into_reader().read_to_string(&mut body).unwrap();
        assert_eq!(body, "x\n\n".repeat(12));
        worker.join().unwrap();
    }

    /// THE NEGATIVE CONTROL, for the ureq this tree links (3.4.2 since 371c9f940, 27/11). It used to show the
    /// header deadline cutting a talking body (ureq 3.4.0 carried it into body timing, 1e1f20473); 3.4.2 does not,
    /// so that failure no longer exists to show. What the marker still decides is the IDLE bound: the same silent
    /// gap that silent_body_uses_idle_timeout cuts at 500 ms is waited out here, bounded only by the total, because
    /// nobody said the headers were in. A stream that forgets received_headers() is a stream with no idle bound.
    #[test]
    fn without_the_marker_a_silent_body_has_no_idle_bound() {
        let (url, worker) = server(Duration::ZERO, Duration::from_millis(800), 1);
        let (agent, _control) = stream_agent(config(), Duration::from_millis(500), Duration::from_secs(3), "test body");
        let response = agent.get(&url).call().unwrap();
        let mut body = String::new();
        response.into_body().into_reader().read_to_string(&mut body)
            .expect("no marker: the 800 ms gap is past the 500 ms idle bound and is still waited out");
        assert_eq!(body, "x\n\n");
        worker.join().unwrap();
    }

    #[test]
    fn silent_headers_still_timeout() {
        let (url, worker) = server(Duration::from_millis(600), Duration::ZERO, 0);
        let (agent, _) = stream_agent(config(), Duration::from_millis(500), Duration::from_secs(3), "test headers");
        let error = agent.get(&url).call().unwrap_err();
        assert!(error.to_string().contains("receive response"), "{error}");
        worker.join().unwrap();
    }

    /// THE FAILURE NAMES THE BOUND (mission body-timeout-never-ends-a-run, item 1). ureq's own words say the
    /// PHASE ("receive body"), which is the same text for a stream that went quiet and for a body killed by a
    /// total below the request's own deadline - and reading the second as the first is what sent this class
    /// looking for a stall that was not there. `explain` adds which bound fired, its size, and who set the
    /// request's total, and it carries the token the retry classifier matches.
    #[test]
    fn silent_body_uses_idle_timeout() {
        let (url, worker) = server(Duration::ZERO, Duration::from_millis(800), 1);
        let (agent, control) = stream_agent(config(), Duration::from_millis(500), Duration::from_secs(3), "test body");
        let response = agent.get(&url).call().unwrap();
        control.received_headers();
        let error = response.into_body().into_reader().read_to_string(&mut String::new()).unwrap_err();
        assert!(error.to_string().contains("receive body"), "{error}");
        let named = control.explain(error.to_string());
        assert!(named.contains("provider_body_stalled"), "{named}");
        assert!(named.contains("idle bound"), "{named}");
        assert!(named.contains("500 ms"), "the idle bound's size is in the text: {named}");
        assert!(named.contains("3 s from test body"), "and the request's own total and its owner: {named}");
        worker.join().unwrap();
    }

    /// A stream that is still talking is bounded by the REQUEST's deadline, and when that expires the text
    /// says so and says who set it - never the idle bound, and never a bare ureq phase word.
    #[test]
    fn a_request_deadline_that_expires_names_its_own_owner() {
        let (url, worker) = server(Duration::ZERO, Duration::from_millis(100), 20);
        let (agent, control) = stream_agent(config(), Duration::from_millis(500), Duration::from_millis(750), "test deadline");
        let response = agent.get(&url).call().unwrap();
        control.received_headers();
        let error = response.into_body().into_reader().read_to_string(&mut String::new()).unwrap_err();
        let named = control.explain(error.to_string());
        assert!(named.contains("the request's own deadline of 750 ms from test deadline"), "{named}");
        assert!(!named.contains("provider_body_stalled"), "a talking body is not a stall: {named}");
        worker.join().unwrap();
    }

    #[test]
    fn talking_body_still_obeys_total_deadline() {
        let (url, worker) = server(Duration::ZERO, Duration::from_millis(100), 20);
        let (agent, control) = stream_agent(config(), Duration::from_millis(500), Duration::from_millis(750), "test deadline");
        let response = agent.get(&url).call().unwrap();
        control.received_headers();
        let error = response.into_body().into_reader().read_to_string(&mut String::new()).unwrap_err();
        assert!(error.to_string().contains("global"), "{error}");
        worker.join().unwrap();
    }
}
