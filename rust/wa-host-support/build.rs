// Compile the vendored Lua 5.4 C sources into a static library for this crate.
//
// This half of `wa-host/build.rs` moved here with `vendor/lua`: the crate that declares the ABI has
// to own the C objects it links, or `cargo test -p wa-host-support` would leave the symbols undefined
// in a test binary that does not link the host. `wa-host/build.rs` keeps the embedded Lua tree and the
// code-mode assets, which the binary embeds and no library needs.
fn main() {
    println!("cargo:rerun-if-changed=vendor/lua");
    // Lua's configuration is selected by defines, and the platform matters:
    // LUA_USE_LINUX pulls in LUA_USE_POSIX, which switches the error handling to
    // _setjmp/_longjmp. mingw-w64 declares `_setjmp(jmp_buf, void *)` - two
    // arguments - so on Windows that does not compile at all. Let Windows use
    // the portable setjmp/longjmp path instead.
    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let mut build = cc::Build::new();
    build.include("vendor/lua");
    if target_os == "linux" {
        build.define("LUA_USE_LINUX", None);
    }
    build.warnings(false);
    for entry in std::fs::read_dir("vendor/lua").expect("vendor/lua") {
        let path = entry.expect("entry").path();
        if path.extension().and_then(|e| e.to_str()) != Some("c") {
            continue;
        }
        let name = path.file_stem().unwrap().to_string_lossy().to_string();
        // lua.c / luac.c are the standalone interpreters; onelua.c is a bundler.
        if name == "lua" || name == "luac" || name == "onelua" {
            continue;
        }
        build.file(path);
    }
    build.compile("lua");
    // musl supplies math and dl symbols in libc. Rust's self-contained musl
    // targets do not ship the empty libm/libdl archives some toolchains add.
    let target_env = std::env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    if target_os != "windows" && target_env != "musl" {
        println!("cargo:rustc-link-lib=m");
        println!("cargo:rustc-link-lib=dl");
    }
}
