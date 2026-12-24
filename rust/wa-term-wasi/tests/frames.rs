//! Exercise the compiled component, not a native call into its adapter.
use wa_term::{opening::Opening, terminal_editor::Editor, transcript::Transcript};
use wasmtime::{
    component::{Component, Linker, ResourceTable},
    Engine, Store, StoreLimits, StoreLimitsBuilder,
};
use wasmtime_wasi::{WasiCtx, WasiCtxView, WasiView};

wasmtime::component::bindgen!({path: "../../wit/term-view", world: "renderer"});
use exports::wa::term_view::display::{Refusal, Viewport};

struct Host {
    wasi: WasiCtx,
    table: ResourceTable,
    limits: StoreLimits,
}
impl WasiView for Host {
    fn ctx(&mut self) -> WasiCtxView<'_> {
        WasiCtxView {
            ctx: &mut self.wasi,
            table: &mut self.table,
        }
    }
}

fn screen(size: Viewport) -> Editor {
    let mut e = Editor::default();
    e.width = size.columns.into();
    e.height = size.rows.into();
    e.row = e.height - 1;
    e
}

fn size(columns: u16, rows: u16) -> Viewport {
    Viewport { columns, rows }
}

#[test]
fn frames() -> wasmtime::Result<()> {
    let engine = Engine::default();
    let wasm = std::env::var_os("WA_TERM_COMPONENT").expect("run bash rust/wa-term-wasi/check.sh");
    let component = Component::from_file(&engine, wasm)?;
    let mut linker = Linker::new(&engine);
    wasmtime_wasi::p2::add_to_linker_sync(&mut linker)?;
    let mut store = Store::new(
        &engine,
        Host {
            wasi: WasiCtx::builder().build(),
            table: ResourceTable::new(),
            limits: StoreLimitsBuilder::new().memory_size(32 << 20).build(),
        },
    );
    store.limiter(|host| &mut host.limits);
    let instance = Renderer::instantiate(&mut store, &component, &linker)?;
    let display = instance.wa_term_view_display();
    let header = [
        "───────────────────────────────".to_owned(),
        "\x1b[38;2;158;206;106m✦\x1b[0m wasm-agent · 東京".into(),
        " notes · skills · a long line that wraps at phone width".into(),
    ];
    let phone = size(34, 14);
    let desk = size(100, 32);
    let mut count = 0;
    for (start, end, seed) in [
        (phone, phone, 281),
        (desk, desk, 987),
        (size(42, 24), phone, 42),
        (phone, desk, 9),
    ] {
        let e = screen(start);
        let mut local = Opening::new(e.width, e.height, seed);
        local.region_bottom(e.out_bottom() - 1);
        local.header(&header);
        let planned = display
            .call_begin(&mut store, start, seed, &header)?
            .unwrap();
        assert_eq!(u64::from(planned), local.planned_ms());
        let mut current = start;
        let mut frames = 0;
        loop {
            if frames == 7 && start.columns != end.columns {
                // A transient undersize or rejected restart must not consume a tick
                // or replace the active opening. The native reference never saw them.
                assert!(matches!(
                    display.call_step(&mut store, size(33, 14))?,
                    Err(Refusal::Size)
                ));
                assert!(matches!(
                    display.call_begin(&mut store, end, seed + 1, &["x".repeat(513)])?,
                    Err(Refusal::Text)
                ));
                current = end;
                let resized = screen(end);
                local.resize(resized.width, resized.height);
                local.region_bottom(resized.out_bottom() - 1);
            }
            let actual = display.call_step(&mut store, current)?.unwrap();
            let Some(vt) = local.step() else {
                assert!(actual.is_none());
                break;
            };
            let frame = actual.expect("opening ended early");
            assert_eq!(u64::from(frame.hold_ms), local.delay());
            assert!(
                frame.vt == vt,
                "VT mismatch seed={seed} frame={frames} at byte {:?}",
                frame.vt.bytes().zip(vt.bytes()).position(|(a, b)| a != b)
            );
            frames += 1;
            assert!(frames < 200);
        }
        assert!(frames > 7);
        assert!(matches!(
            display.call_step(&mut store, current)?,
            Err(Refusal::NoOpening)
        ));
        count += frames;
    }
    let log = "\x1b[1;32mready\x1b[0m\n東京 · λ\n";
    let draft = "summarize\nthese changes";
    for size in [phone, size(60, 14), desk, size(240, 100)] {
        let mut e = screen(size);
        e.insert_text(draft);
        e.footer = "local · ready".into();
        let mut chat = Transcript::default();
        chat.write(log);
        let expected = chat.render(e.width, e.out_bottom()) + &e.render();
        let actual = display
            .call_paint(&mut store, size, log, draft, &e.footer)?
            .unwrap();
        assert_eq!(actual, expected);
        assert!(actual.contains("ready") && actual.contains("these changes"));
    }
    display.call_begin(&mut store, phone, 1, &header)?.unwrap();
    assert!(display.call_step(&mut store, phone)?.unwrap().is_some());
    display.call_cancel(&mut store)?;
    assert!(matches!(
        display.call_step(&mut store, phone)?,
        Err(Refusal::NoOpening)
    ));
    for bad in [size(33, 14), size(60, 13), size(241, 30), size(40, 101)] {
        assert!(matches!(
            display.call_begin(&mut store, bad, 1, &header)?,
            Err(Refusal::Size)
        ));
    }
    for text in [
        "\x1b]52;c;eA==\x07",
        "\x1b[2J",
        "\x1b[",
        "\u{9b}m",
        "\r",
        "\x00",
    ] {
        assert!(matches!(
            display.call_paint(&mut store, phone, text, "", "")?,
            Err(Refusal::Text)
        ));
        assert!(matches!(
            display.call_begin(&mut store, phone, 0, &[text.into()])?,
            Err(Refusal::Text)
        ));
    }
    for (log, draft, footer) in [
        ("", "\x1b[m", ""),
        ("", "", "\n"),
        (&"a".repeat(32769), "", ""),
        ("", &"a".repeat(4097), ""),
        ("", "", &"a".repeat(513)),
    ] {
        assert!(matches!(
            display.call_paint(&mut store, phone, log, draft, footer)?,
            Err(Refusal::Text)
        ));
    }
    println!("{count} native/WASI frames and delays, 4 snapshots, resize, cancel and refusal checks passed");
    Ok(())
}
