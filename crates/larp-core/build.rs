//! Build the Zig keyboard/gamepad mapping used by larp-core.
use std::{env, path::PathBuf, process::Command};

fn main() {
    println!("cargo:rerun-if-changed=../../src/pad.zig");
    println!("cargo:rerun-if-env-changed=ZIG");
    let target = env::var("TARGET").expect("Cargo TARGET");
    let zig_target = match target.as_str() {
        "x86_64-pc-windows-msvc" => "x86_64-windows-msvc",
        "x86_64-unknown-linux-gnu" => "x86_64-linux-gnu",
        _ => panic!("Zig pad module does not support target {target}"),
    };
    let out = PathBuf::from(env::var_os("OUT_DIR").expect("Cargo OUT_DIR"));
    let lib = out.join(if target.contains("windows") { "larp_zig_pad.lib" } else { "liblarp_zig_pad.a" });
    let zig = env::var_os("ZIG").unwrap_or_else(|| "zig".into());
    let status = Command::new(zig).arg("build-lib").arg("../../src/pad.zig")
        .args(["-O", "ReleaseFast", "-target", zig_target])
        .args(if target.contains("linux") { &["-fPIC"][..] } else { &[][..] })
        .arg(format!("-femit-bin={}", lib.display()))
        .status().expect("could not run Zig: install Zig 0.14.0-dev.2456 or set ZIG");
    assert!(status.success(), "Zig pad library failed to compile");
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=larp_zig_pad");
}
