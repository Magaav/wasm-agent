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
    let src = dir.join("scratch.txt");
    let exact = "synthetic key\r\nline 2  \n";
    std::fs::write(&src, exact).unwrap();
    let import = || Command::new(env!("CARGO_BIN_EXE_wa-vault"))
        .args(["import-string", "mail", "--from"]).arg(&src).output().unwrap();
    let answer = import();
    assert!(answer.status.success());
    assert_eq!(answer.stdout, b"vault:mail [...masked]\n");
    assert!(!import().status.success());
    assert_eq!(std::fs::read_to_string(&src).unwrap(), exact);
    assert!(open_vault(&Flags::parse(&[]).unwrap()).unwrap().value_matches("string/mail", exact.as_bytes()));
    let rule = json!({"action":"mask_add","name":"test","value":"FOO-[0-9]+"});
    assert!(control_string(&rule).unwrap()["ok"] == true);
    assert!(control_string(&rule).is_err());
    let listed = control_string(&json!({"action":"mask_list"})).unwrap();
    assert_eq!(listed["names"], json!(["test"]));
    assert!(!listed.to_string().contains("FOO"));
    let mut fields = [planted.into(), exact.trim_end_matches('\n').into(), "test FOO-123".into()];
    wa_vault::masking::mask_batch(&dir, &mut fields);
    assert_eq!(fields, ["[...masked]", "[...masked]", "test [...masked]"]);
    let files = dir.join("keys");
    std::fs::create_dir(&files).unwrap();
    let file = files.join("provider.key");
    let legacy = "synthetic-bridge-only-with-suffix";
    std::fs::write(&file, format!("{legacy}\n")).unwrap();
    let batch = |value: &str| {
        let mut fields = [value.to_owned()];
        wa_vault::masking::mask_node_batch(&dir, &files, &mut fields);
        fields.into_iter().next().unwrap()
    };
    assert_eq!(batch(legacy), "[...masked]");
    assert_eq!(batch("safe"), "safe");
    std::fs::write(&file, "old-file-credential\n").unwrap();
    assert_eq!(batch("token old-file-credential"), "token [...masked]");
    {
        let mut vault = open_vault(&Flags::parse(&[]).unwrap()).unwrap();
        let report = wa_vault::migrate::import_keys(&mut vault, &files, &wa_vault::Actor::Kernel).unwrap();
        assert_eq!(report.imported, ["provider"]);
    }
    std::fs::remove_file(&file).unwrap();
    assert_eq!(batch("token old-file-credential"), "token [...masked]");
    std::fs::create_dir(&file).unwrap();
    assert_eq!(batch("all text hidden on invalid file"), "[...masked]");
    std::fs::remove_dir(&file).unwrap();
    #[cfg(unix)] {
        std::os::unix::fs::symlink(&src, &file).unwrap();
        assert_eq!(batch("must not follow links"), "[...masked]");
        std::fs::remove_file(&file).unwrap();
    }
    control_string(&json!({"action":"mask_remove","name":"test","confirm":"test"})).unwrap();
    assert_eq!(wa_vault::masking::masked(&dir, "FOO-123"), "FOO-123");
    control_string(&json!({"action":"delete","name":"mail","confirm":"mail"})).unwrap();
    control_string(&json!({"action":"delete","name":"sample","confirm":"sample"})).unwrap();
    assert_eq!(control_string(&json!({"action":"list"})).unwrap()["names"], json!([]));
    for file in ["audit.log", "vault.json"] {
        assert!(!std::fs::read_to_string(dir.join(file)).unwrap().contains(planted));
    }
    std::fs::remove_dir_all(dir).unwrap();
}
