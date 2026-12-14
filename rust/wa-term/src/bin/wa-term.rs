//! `wa-term`: THE TERMINAL PROGRAM.
//!
//! A display-only change (the pinned request, the copy notice, the scrollbar) is built here and
//! installed here; the node is not rebuilt for it. It speaks `wa-term-proto` on stdin/stdout: one JSON
//! message per line, one message = one call the node makes on the transcript.
//!
//!   node -> program  {"v":3,"op":"hello","protocol":3,"wire":"stream",...}
//!   program -> node  {"v":3,"ok":{"protocol":3,"program":"wa-term"},"dirty":false}
//!
//! THE TWO WIRES (protocol 3, console-stream-2 phase C). The node's hello names one:
//!
//! * `reply` - the path of protocols 1 and 2, kept selectable for one release: every call is answered, in turn,
//!   and the program never speaks first.
//! * `stream` - every call carries its `seq`; only a call that asks (`reply: true`) is answered, the rest are
//!   acknowledged in batches (`ack`, sent once everything the node wrote so far has been read and applied); and
//!   the program SPEAKS FIRST when a frame is due without a call: a notice whose time is up, the spawned-agents
//!   strip's carousel. Those were the node's 8 Hz wire poll (`expire_notice`, `editor_tick`, `last_is_code`): the
//!   clock only LOOKS and says so, and the node makes the one real call when it hears it.
//!   Two threads write stdout - the main loop and the clock - so stdout is one mutex, and neither thread holds
//!   the session while it writes: a node that is slow to read can block a write, never the session.
//!
//! A program that speaks another protocol refuses AT THE HANDSHAKE, by name
//! (`term_protocol_mismatch`, both numbers in the message) and exits 2, so the node stops before it
//! draws anything. Everything this program writes to stderr is for a human; the node never parses it.

use std::io::{BufRead, BufReader, BufWriter, Write};
use std::sync::{Arc, Mutex};

use wa_term::session::Session;
use wa_term_proto as proto;

/// How often the clock looks at what only time changes (a notice's two seconds, the strip's carousel): the
/// node's idle wait asked on the same cadence, so an animation runs at the speed it always had.
const CLOCK_MS: u64 = 150;

fn main() {
    let mut out = BufWriter::new(std::io::stdout());
    let mut input = BufReader::new(std::io::stdin());
    let mut reason = 0;
    let mut wire = proto::Wire::Reply;

    match proto::recv(&mut input) {
        Ok(Some(message)) => match proto::parse_hello(&message) {
            Ok(hello) if hello.protocol == proto::PROTOCOL => {
                wire = hello.wire;
                let _ = proto::send(&proto::hello_ok(), &mut out);
            }
            // A node that speaks another protocol is told OURS - never by an error message alone,
            // because the node must be able to name both numbers (`term_protocol_mismatch`).
            Ok(hello) => {
                eprintln!("{}: {}", proto::PROGRAM, proto::Failure::mismatch(hello.protocol));
                let _ = proto::send(&proto::hello_ok(), &mut out);
                reason = 2;
            }
            Err(failure) => { refuse(&failure, &mut out); reason = 2; }
        },
        // A node that closes the pipe before saying hello asked nothing of this program.
        Ok(None) => {}
        Err(failure) => { refuse(&failure, &mut out); reason = 2; }
    }

    if reason == 0 {
        reason = match wire {
            proto::Wire::Reply => reply_wire(input, &mut out),
            proto::Wire::Stream => { let _ = out.flush(); stream_wire(input, out) }
        };
    } else {
        let _ = out.flush();
    }
    if reason != 0 { std::process::exit(reason) }
}

/// One call, one answer, in turn (protocols 1 and 2).
fn reply_wire(mut input: impl BufRead, out: &mut impl Write) -> i32 {
    let mut session = Session::new();
    let mut reason = 0;
    loop {
        let message = match proto::recv(&mut input) {
            Ok(Some(message)) => message,
            Ok(None) => break,
            Err(failure) => { refuse(&failure, out); reason = 2; break }
        };
        let answer = match proto::parse_call(&message) {
            Ok(call) => match session.handle(&call) {
                Ok(value) => proto::ok(value, session.dirty()),
                Err(failure) => proto::err(&failure),
            },
            Err(failure) => proto::err(&failure),
        };
        if proto::send(&answer, out).is_err() { break }
    }
    let _ = out.flush();
    reason
}

/// Whether the transcript's last block is code: carried on every answer, ack and event of the stream wire, so the
/// node never asks (`last_is_code` was a third of its 8 Hz poll).
fn last_is_code(session: &mut Session) -> bool {
    let ask = proto::Call { method: "last_is_code".into(), args: Vec::new(), seq: None, reply: true };
    session.handle(&ask).ok().and_then(|value| value.as_bool()).unwrap_or(false)
}

/// The stream wire: sequenced calls, answers only where asked, batched acks, and a clock that speaks first.
fn stream_wire(mut input: BufReader<std::io::Stdin>, out: BufWriter<std::io::Stdout>) -> i32 {
    let session = Arc::new(Mutex::new(Session::new()));
    let out = Arc::new(Mutex::new(out));
    let done = Arc::new(std::sync::atomic::AtomicBool::new(false));

    // THE CLOCK. It holds the session only to ask it, and stdout only to say what it found - never both.
    let clock = {
        let (session, out, done) = (session.clone(), out.clone(), done.clone());
        std::thread::Builder::new().name("wa-term-clock".into()).spawn(move || {
            while !done.load(std::sync::atomic::Ordering::SeqCst) {
                std::thread::sleep(std::time::Duration::from_millis(CLOCK_MS));
                // ONLY LOOKS (review finding 4): the clock changes nothing - the node makes the one real call when it
                // hears the event, under its console lock, so a notice never vanishes between two calls of a frame.
                // `code` is not the clock's to say (a tick never changes the blocks; review finding 3), so events carry
                // false and the node ignores it.
                let events: Vec<serde_json::Value> = {
                    let session = session.lock().unwrap_or_else(|e| e.into_inner());
                    let mut said = Vec::new();
                    if session.notice_due() { said.push(proto::event("notice_expired", session.dirty(), false)); }
                    if session.strip_moves() { said.push(proto::event("editor_tick", session.dirty(), false)); }
                    said
                };
                if events.is_empty() { continue }
                let mut out = out.lock().unwrap_or_else(|e| e.into_inner());
                for event in &events {
                    if proto::send(event, &mut *out).is_err() { return }
                }
            }
        }).ok()
    };

    let mut reason = 0;
    let mut unacked: Option<u64> = None;
    loop {
        let message = match proto::recv(&mut input) {
            Ok(Some(message)) => message,
            Ok(None) => break,
            Err(failure) => { refuse(&failure, &mut *out.lock().unwrap_or_else(|e| e.into_inner())); reason = 2; break }
        };
        let said = {
            let mut session = session.lock().unwrap_or_else(|e| e.into_inner());
            match proto::parse_call(&message) {
                Ok(call) => {
                    let seq = call.seq.unwrap_or(0);
                    let result = session.handle(&call);
                    let code = last_is_code(&mut session);
                    let dirty = session.dirty();
                    if call.reply {
                        unacked = None; // an answer acknowledges everything before it: the calls are applied in order
                        Some(proto::answer(seq, result.as_ref().map(|value| value.clone()), dirty, code))
                    } else {
                        unacked = Some(seq);
                        // A call nobody waits for is answered only when it failed: the node records the failure.
                        result.err().map(|failure| proto::answer(seq, Err(&failure), dirty, code))
                    }
                }
                Err(failure) => Some(proto::answer(message.get("seq").and_then(|s| s.as_u64()).unwrap_or(0), Err(&failure), session.dirty(), false)),
            }
        };
        // An answer goes out at once: someone is waiting for it.
        if let Some(said) = said {
            if proto::send(&said, &mut *out.lock().unwrap_or_else(|e| e.into_inner())).is_err() { break }
        }
        // THE BATCH ENDS when nothing more is buffered: everything the node wrote so far is applied, and one ack
        // says so - a burst of N writes costs one ack, not N answers. `buffer()` only LOOKS at what is already read
        // (`fill_buf` would block on an empty pipe and hold the ack hostage to the node's next line); a line still in
        // the OS pipe only means one more ack, never a missing one.
        let ack = match (input.buffer().is_empty(), unacked) {
            (true, Some(seq)) => {
                unacked = None;
                let mut session = session.lock().unwrap_or_else(|e| e.into_inner());
                let code = last_is_code(&mut session);
                Some(proto::ack(seq, session.dirty(), code))
            }
            _ => None,
        };
        if let Some(ack) = ack {
            if proto::send(&ack, &mut *out.lock().unwrap_or_else(|e| e.into_inner())).is_err() { break }
        }
    }
    done.store(true, std::sync::atomic::Ordering::SeqCst);
    if let Some(clock) = clock { let _ = clock.join(); }
    let _ = out.lock().unwrap_or_else(|e| e.into_inner()).flush();
    reason
}

/// Say what went wrong on stderr (a human's copy) and name it on the wire (the node's).
fn refuse(failure: &proto::Failure, out: &mut impl Write) {
    eprintln!("{PROGRAM}: {failure}", PROGRAM = proto::PROGRAM);
    let _ = proto::send(&proto::err(failure), out);
    let _ = out.flush();
}
