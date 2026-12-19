//! Native Lua and component clients share the generated session-event type,
//! the same bounded producer, and the same subscribe-before-snapshot barrier.
use crate::run_journal_read::Subscription;
use std::any::{Any, TypeId};
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll, Waker};
use wasmtime::component::{Access, Destination, StreamProducer, StreamReader, StreamResult};
use wasmtime::{AsContextMut, StoreContextMut};

wasmtime::component::bindgen!({
    world: "console",
    path: "../../wit/session-events",
    imports: { default: store | trappable },
});
use wa::session_events::journal::{Host, HostWithStore, SessionEvent};

struct State {
    db: PathBuf,
    wake: fn(),
}
impl wasmtime::component::HasData for State {
    type Data<'a> = &'a mut State;
}
impl Host for State {}
impl HostWithStore<State> for State {
    fn subscribe(mut access: Access<State, Self>) -> wasmtime::Result<StreamReader<SessionEvent>> {
        let state = access.data_mut();
        let wake = state.wake;
        let pending = Arc::new(Mutex::new(None::<Waker>));
        let notify = pending.clone();
        let source = Subscription::with_wake(&state.db, move || {
            let waker = notify.lock().unwrap().take();
            if let Some(waker) = waker {
                waker.wake();
            }
            wake();
        })?;
        StreamReader::new(
            access.as_context_mut(),
            Events {
                source,
                pending,
                first: true,
            },
        )
    }
}

pub(crate) struct Events {
    source: Subscription,
    pending: Arc<Mutex<Option<Waker>>>,
    first: bool,
}

impl Events {
    pub(crate) fn open(db: PathBuf, wake: fn()) -> wasmtime::Result<Self> {
        let mut config = wasmtime::Config::new();
        config.wasm_component_model_async(true);
        let engine = wasmtime::Engine::new(&config)?;
        let mut store = wasmtime::Store::new(&engine, State { db, wake });
        let reader = State::subscribe(Access::new(store.as_context_mut(), |state| state))?;
        // Wasmtime's host-to-host fast path transfers the producer, not a copy
        // or an additional watch. Lua owns it until session switch/input_stop.
        reader
            .try_into::<Self>(&mut store)
            .map_err(|_| wasmtime::Error::msg("session stream handoff"))
    }

    fn next_event(&mut self) -> Option<SessionEvent> {
        if std::mem::take(&mut self.first) {
            Some(SessionEvent::Snapshot)
        } else {
            // A wake hint also invalidates journal pages: one dirty slot may
            // have coalesced both kinds while the console was drawing.
            self.source.take().then(|| if self.source.take_wakes() {
                SessionEvent::WakesChanged
            } else { SessionEvent::Changed })
        }
    }

    pub(crate) fn closed(&self) -> bool { self.source.closed() }

    pub(crate) fn lua_status(&mut self) -> &'static str {
        match self.next_event() {
            Some(SessionEvent::Snapshot) => "snapshot",
            Some(SessionEvent::Changed) => "changed",
            Some(SessionEvent::WakesChanged) => "wakes_changed",
            None => "idle",
        }
    }
}

impl StreamProducer<State> for Events {
    type Item = SessionEvent;
    type Buffer = Option<SessionEvent>;
    fn poll_produce<'a>(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        _: StoreContextMut<'a, State>,
        mut dst: Destination<'a, Self::Item, Self::Buffer>,
        finish: bool,
    ) -> Poll<wasmtime::Result<StreamResult>> {
        if finish {
            self.pending.lock().unwrap().take();
            return Poll::Ready(Ok(StreamResult::Cancelled));
        }
        // Register first: an event between registration and take is either
        // consumed here or leaves a wake for the next read.
        *self.pending.lock().unwrap() = Some(cx.waker().clone());
        if self.closed() { return Poll::Ready(Ok(StreamResult::Dropped)); }
        let Some(event) = self.next_event() else {
            return Poll::Pending;
        };
        self.pending.lock().unwrap().take();
        dst.set_buffer(Some(event));
        Poll::Ready(Ok(StreamResult::Completed))
    }

    fn try_into(me: Pin<Box<Self>>, ty: TypeId) -> Result<Box<dyn Any>, Pin<Box<Self>>> {
        if ty == TypeId::of::<Self>() {
            Ok(Pin::<Box<Self>>::into_inner(me))
        } else {
            Err(me)
        }
    }
}
