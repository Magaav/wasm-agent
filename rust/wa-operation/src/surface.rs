//! One anonymous datagram pair per explicitly admitted draw. Never serialized or reopened.
use super::*;
use std::os::unix::net::UnixDatagram;

pub(super) struct Channel {
    pub receiver: Option<UnixDatagram>,
    sender: UnixDatagram,
    lifetime: Duration,
    remaining: usize,
    bounds: [f64; 2],
}

fn number(v: &Value, min: f64, max: f64) -> io::Result<f64> {
    v.as_f64()
        .filter(|n| (min..=max).contains(n))
        .ok_or_else(|| error("surface_invalid_number"))
}
impl Channel {
    fn new(scene: &Value) -> io::Result<Self> {
        let ms = scene
            .get("ms")
            .map_or(Some(8000), Value::as_u64)
            .filter(|n| (500..=60000).contains(n))
            .ok_or_else(|| error("surface_duration"))?;
        let count = scene["layers"]
            .as_array()
            .filter(|v| !v.is_empty() && v.len() <= 64)
            .ok_or_else(|| error("surface_layers"))?
            .len();
        let bounds = match scene.get("view") {
            None => [16384.; 2],
            Some(v) if v.as_array().is_some_and(|a| a.len() == 2) => {
                [number(&v[0], 1., 16384.)?, number(&v[1], 1., 16384.)?]
            }
            _ => return Err(error("surface_view")),
        };
        let (sender, receiver) = UnixDatagram::pair()?;
        sender.set_nonblocking(true)?;
        Ok(Self {
            sender,
            receiver: Some(receiver),
            remaining: 64 - count,
            lifetime: Duration::from_millis(ms),
            bounds,
        })
    }
    fn send(&mut self, layers: &Value) -> io::Result<()> {
        let invalid = || error("surface_invalid_circles");
        let list = layers
            .as_array()
            .filter(|l| !l.is_empty() && l.len() <= self.remaining)
            .ok_or_else(invalid)?;
        let [w, h] = self.bounds;
        for l in list {
            if !l.as_object().is_some_and(|m| m.len() == 3)
                || l["kind"] != "circle"
                || !l["at"].as_array().is_some_and(|a| a.len() == 2)
            {
                return Err(invalid());
            }
            number(&l["at"][0], 0., w)?;
            number(&l["at"][1], 0., h)?;
            number(&l["radius"], 1., w.max(h))?;
        }
        let bytes = serde_json::to_vec(layers)?;
        if bytes.len() > 8192 || self.sender.send(&bytes)? != bytes.len() {
            return Err(error("surface_delivery_failed"));
        }
        self.remaining -= list.len();
        Ok(())
    }
}
// Lua joins only these shipped literals. Never accept source from scene data.
fn presenter(scene: &Value) -> String {
    fn literal(lua: &str) -> &str {
        lua.split_once("return [==[\n")
            .unwrap()
            .1
            .split_once("]==]")
            .unwrap()
            .0
    }
    let base = literal(include_str!("../../../lua/core/surface_wayland.lua"));
    if scene["layers"]
        .as_array()
        .is_some_and(|layers| layers.iter().any(|layer| layer["kind"] == "mesh"))
    {
        let mesh = literal(include_str!("../../../lua/core/surface_mesh.lua"));
        format!("{mesh}{base}")
    } else {
        base.to_owned()
    }
}

impl Manager {
    pub fn start_surface(&self, spec: Spec) -> io::Result<String> {
        let scene: Value = serde_json::from_str(spec.stdin.as_deref().unwrap_or_default())?;
        if spec.session.is_empty()
            || spec.program != "/usr/bin/env"
            || spec.args
                != [
                    "LD_PRELOAD=libgtk4-layer-shell.so.0",
                    "GDK_BACKEND=wayland",
                    "GSK_RENDERER=cairo",
                    "GTK_A11Y=none",
                    "/usr/bin/python3",
                    "-I",
                    "-B",
                    "-c",
                    presenter(&scene).as_str(),
                ]
            || scene["action"] != "draw"
        {
            return Err(error("surface_presenter_required"));
        }
        self.admit(spec, Some(Channel::new(&scene)?))
    }
    pub fn surface_circles(&self, id: &str, session: &str, layers: &Value) -> io::Result<()> {
        let closed = || error("surface_closed");
        // Serialize with cancel; never consult a persisted receipt for an endpoint.
        let entries = self.entries.lock().map_err(error)?;
        let entry = entries.get(id).ok_or_else(closed)?;
        let mut channel = entry.surface.lock().map_err(error)?;
        let c = channel.as_mut().ok_or_else(closed)?;
        let state = entry.state.lock().map_err(error)?;
        let age = entry.started.elapsed();
        if session.is_empty()
            || state["session"] != session
            || state["state"] != "running"
            || state["settled"] != false
            || entry.cancel.load(Ordering::Acquire)
            || age >= c.lifetime
            || age.as_millis() >= entry.deadline_ms.load(Ordering::Acquire) as u128
        {
            return Err(closed());
        }
        c.send(layers)
    }
}
#[test]
fn surface_mesh_source_is_fixed_and_opt_in() {
    let base = presenter(&json!({"layers":[{"kind":"label","text":"mesh"}]}));
    let mesh = presenter(&json!({"layers":[{"kind":"circle"},{"kind":"mesh"}]}));
    assert!(!base.contains("class GLTile:"));
    assert!(mesh.strip_suffix(&base).unwrap().contains("class GLTile:"));
    assert_eq!(
        mesh,
        presenter(&json!({"layers":[{"kind":"mesh", "shader":"ignored"}]}))
    );
}

#[test]
fn surface_transport() {
    let root = std::env::current_dir()
        .unwrap()
        .join(format!("target/surface-{}", std::process::id()));
    let m = Manager::new(&root);
    let mut spec = Spec::command(
        "/usr/bin/python3",
        vec![
            "-I".into(),
            "-c".into(),
            r#"import os,socket,sys,time
assert sys.stdin.read()=='launch'
if 'WA_SURFACE_FD' in os.environ:
 s=socket.socket(fileno=int(os.environ['WA_SURFACE_FD']))
 print(s.recv(8192).decode(),flush=True)
else: print('ordinary',flush=True)
time.sleep(5)"#
                .into(),
        ],
    );
    spec.stdin = Some("launch".into());
    spec.session = "A".into();
    let circles = json!([{"kind":"circle","at":[1,2],"radius":4}]);
    let scene = json!({"layers":[{}]});
    for typed in [false, true] {
        let id = if typed {
            m.admit(spec.clone(), Some(Channel::new(&scene).unwrap()))
                .unwrap()
        } else {
            m.start(spec.clone()).unwrap()
        };
        let limit = Instant::now() + Duration::from_secs(3);
        while m.snapshot(&id).unwrap()["state"] != "running" {
            assert!(Instant::now() < limit);
            std::thread::sleep(Duration::from_millis(10));
        }
        let send = |session: &str, l: &Value| m.surface_circles(&id, session, l);
        assert!(send("B", &circles).is_err());
        assert!(send(
            "A",
            &json!([{"kind":"circle","at":[1,2],"radius":4,"cmd":"x"}])
        )
        .is_err());
        assert_eq!(send("A", &circles).is_ok(), typed);
        let path = root.join(&id).join("stdout");
        while fs::read_to_string(&path).unwrap_or_default().trim()
            != if typed {
                circles.to_string()
            } else {
                "ordinary".into()
            }
        {
            assert!(Instant::now() < limit);
            std::thread::sleep(Duration::from_millis(10));
        }
        if typed {
            let entries = m.entries.lock().unwrap();
            entries[&id]
                .surface
                .lock()
                .unwrap()
                .as_mut()
                .unwrap()
                .lifetime = Duration::ZERO;
            drop(entries);
            assert!(send("A", &circles).is_err());
            m.entries.lock().unwrap()[&id]
                .surface
                .lock()
                .unwrap()
                .as_mut()
                .unwrap()
                .lifetime = Duration::from_secs(8);
        }
        m.cancel(&id).unwrap();
        assert!(send("A", &circles).is_err());
        assert_eq!(
            m.wait(&id, Duration::from_secs(3)).unwrap()["settled"],
            true
        );
    }
    drop(m);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn surface_packet_budget_is_shared_and_atomic() {
    let mut c = Channel::new(&json!({"view":[80,100],"layers":vec![json!({});63]})).unwrap();
    let circle = json!({"kind":"circle","at":[80,100],"radius":100});
    assert!(c.send(&json!([circle, circle])).is_err());
    assert!(c
        .send(&json!([{"kind":"circle","at":[81,1],"radius":2}]))
        .is_err());
    assert!(c.send(&json!([circle])).is_ok());
    assert!(c.send(&json!([circle])).is_err());
}
