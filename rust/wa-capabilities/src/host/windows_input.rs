//! A console handle is signalled by *events*, not necessarily by readable bytes.
//! After a resize or key-up a Windows stdin read can still block indefinitely.
//! Keep the blocking read off the editor clock. One request at a time, never
//! read ahead of the editor (especially past Ctrl+D), and retain lookahead.
use std::io::{self, Read};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::time::Duration;

type Chunk = io::Result<([u8; 512], usize)>;

enum Request {
    Read,
    Stop,
}

// The console owns the worker separately so it can release stdin before
// handing the same console to the next process (cli_reexec on Windows).
pub(super) struct Worker {
    request: Sender<Request>,
    thread: std::thread::JoinHandle<()>,
}

impl Worker {
    pub(super) fn stop(
        &self,
        timeout: Duration,
        mut cancel: impl FnMut(&std::thread::JoinHandle<()>),
    ) -> bool {
        let _ = self.request.send(Request::Stop);
        let start = std::time::Instant::now();
        while !self.thread.is_finished() {
            if start.elapsed() >= timeout {
                return false;
            }
            // A request could still be between recv and the blocking read.
            // A successful cancel is not proof that the read has returned.
            cancel(&self.thread);
            std::thread::sleep(Duration::from_millis(2));
        }
        true
    }
}

pub(super) struct RawInput {
    request: Sender<Request>,
    reply: Receiver<Chunk>,
    pending: bool,
    buffered: Option<Chunk>,
}

impl RawInput {
    #[cfg(windows)]
    pub(super) fn new() -> (Self, Worker) {
        Self::from_reader(io::stdin())
    }

    fn from_reader(mut source: impl Read + Send + 'static) -> (Self, Worker) {
        let (request, requests) = mpsc::channel();
        let (replies, reply) = mpsc::channel();
        let thread = std::thread::spawn(move || {
            while let Ok(Request::Read) = requests.recv() {
                let mut bytes = [0; 512];
                let chunk = source.read(&mut bytes).map(|n| (bytes, n));
                if replies.send(chunk).is_err() {
                    break;
                }
            }
        });
        let worker = Worker {
            request: request.clone(),
            thread,
        };
        (
            Self {
                request,
                reply,
                pending: false,
                buffered: None,
            },
            worker,
        )
    }

    // Repeated waits (opening frames, a limits panel, Esc) all observe the
    // same read. A dead worker counts as ready so the caller sees EOF/error.
    pub(super) fn ready(&mut self, ms: i32) -> bool {
        if self.buffered.is_some() {
            return true;
        }
        if !self.pending {
            if self.request.send(Request::Read).is_err() {
                return true;
            }
            self.pending = true;
        }
        match self.reply.recv_timeout(Duration::from_millis(ms as u64)) {
            Ok(chunk) => self.buffered = Some(chunk),
            Err(RecvTimeoutError::Timeout) => return false,
            Err(RecvTimeoutError::Disconnected) => return true,
        }
        self.pending = false;
        true
    }

    pub(super) fn read_chunk(&mut self, buffer: &mut [u8; 512]) -> io::Result<usize> {
        let (bytes, n) = self.buffered.take().ok_or(io::ErrorKind::BrokenPipe)??;
        buffer[..n].copy_from_slice(&bytes[..n]);
        Ok(n)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Keys(Receiver<Vec<u8>>, Sender<()>);
    impl Read for Keys {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            self.1.send(()).unwrap();
            let bytes = self.0.recv().map_err(|_| io::ErrorKind::BrokenPipe)?;
            buf[..bytes.len()].copy_from_slice(&bytes);
            Ok(bytes.len())
        }
    }

    #[test]
    fn idle_ticks_and_escape_lookahead_share_one_read() {
        let (keys, source) = mpsc::channel();
        let (started, reads) = mpsc::channel();
        let (mut input, worker) = RawInput::from_reader(Keys(source, started));
        let mut bytes = [0; 512];
        for _ in 0..3 {
            assert!(!input.ready(1));
        }
        reads.recv_timeout(Duration::from_secs(2)).unwrap();
        keys.send(vec![27]).unwrap();
        assert!(input.ready(2000));
        assert!(input.ready(0));
        assert_eq!(input.read_chunk(&mut bytes).unwrap(), 1);
        assert_eq!(bytes[0], 27);
        // A lone Esc times out, but does not discard the next key.
        assert!(!input.ready(1));
        reads.recv_timeout(Duration::from_secs(2)).unwrap();
        keys.send("é\x1b[200~paste\x1b[201~".as_bytes().to_vec())
            .unwrap();
        assert!(input.ready(2000));
        let n = input.read_chunk(&mut bytes).unwrap();
        assert_eq!(&bytes[..n], "é\x1b[200~paste\x1b[201~".as_bytes());
        drop(input);
        assert!(worker.stop(Duration::from_secs(2), |_| {}));
        assert_eq!(
            reads.recv_timeout(Duration::from_secs(2)),
            Err(RecvTimeoutError::Disconnected)
        );
    }

    #[test]
    fn continuation_survives_multiple_probes_and_eof_is_not_a_timeout() {
        let (mut input, _worker) = RawInput::from_reader(&b"[A"[..]);
        let mut bytes = [0; 512];
        assert!(input.ready(2000));
        assert!(input.ready(0));
        assert_eq!(input.read_chunk(&mut bytes).unwrap(), 2);
        assert_eq!(&bytes[..2], b"[A");
        assert!(input.ready(2000));
        assert_eq!(input.read_chunk(&mut bytes).unwrap(), 0);
    }

    #[test]
    fn stop_is_bounded_and_waits_for_a_blocked_read_to_release_stdin() {
        let (keys, source) = mpsc::channel();
        let (started, reads) = mpsc::channel();
        let (mut input, worker) = RawInput::from_reader(Keys(source, started));
        assert!(!input.ready(1));
        reads.recv_timeout(Duration::from_secs(2)).unwrap();
        assert!(!worker.stop(Duration::ZERO, |_| {}));
        let mut release = Some(keys);
        assert!(worker.stop(Duration::from_secs(2), |_| drop(release.take())));
        assert_eq!(reads.try_recv(), Err(mpsc::TryRecvError::Disconnected));
    }

    #[test]
    fn a_failed_read_reaches_the_editor() {
        let (keys, source) = mpsc::channel();
        let (started, _reads) = mpsc::channel();
        let (mut input, _worker) = RawInput::from_reader(Keys(source, started));
        drop(keys);
        assert!(input.ready(2000));
        assert_eq!(
            input.read_chunk(&mut [0; 512]).unwrap_err().kind(),
            io::ErrorKind::BrokenPipe
        );
    }
}
