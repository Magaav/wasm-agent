use serde_json::json;
use std::process::Command;
use wa_vault::cli::{control_string, open_vault, Flags};

#[test]
fn string_operator() {
    // This integration binary has one test, with a private environment and directory.
    let dir = std::env::temp_dir().join(format!("wa-string-{}", std::process::id()));
    std::fs::create_dir(&dir).unwrap();
    std::env::set_var("WASM_AGENT_VAULT_DIR", &dir);
    std::env::set_var("WASM_AGENT_VAULT_KEYSTORE", "passphrase");
    std::env::set_var("WASM_AGENT_VAULT_PASSPHRASE", "scratch-passphrase");
    let planted = "synthetic-bridge-only";
    let add = json!({"action":"add","name":"sample","value":planted});
    let held = open_vault(&Flags::parse(&[]).unwrap()).unwrap();
    let out = Command::new(env!("CARGO_BIN_EXE_wa-vault")).args(["vault", "list"]).output().unwrap();
    assert!(!out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("vault_busy"));
    assert!(control_string(&add).is_err());
    drop(held);
    let update = json!({"action":"update","name":"sample","value":planted,"expected":1});
    for request in [add, json!({"action":"get","name":"sample"}), update.clone()] {
        let reply = control_string(&request).unwrap();
        assert_eq!(reply["ok"], true);
        assert!(!reply.to_string().contains(planted));
    }
    assert_eq!(control_string(&update).unwrap_err(), "key_changed");
    control_string(&json!({"action":"delete","name":"sample","confirm":"sample"})).unwrap();
    assert_eq!(control_string(&json!({"action":"list"})).unwrap()["names"], json!([]));
    for file in ["audit.log", "vault.json"] {
        assert!(!std::fs::read_to_string(dir.join(file)).unwrap().contains(planted));
    }
    std::fs::remove_dir_all(dir).unwrap();
}
