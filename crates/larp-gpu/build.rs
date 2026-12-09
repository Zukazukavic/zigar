//! Compiles D3D12 Memory Allocator and the layer's two C functions over it (`d3d12ma/`), for
//! `src/texheap.rs`. Only a Windows target has D3D12.

fn main() {
    println!("cargo:rerun-if-changed=d3d12ma");
    println!("cargo:rerun-if-changed=../../src/pso_scheduler.zig");
    println!("cargo:rerun-if-changed=../../src/vram_manager.zig");
    println!("cargo:rerun-if-changed=../../src/vram_heap.zig");
    println!("cargo:rerun-if-changed=../../src/vram_heap_abi.zig");
    println!("cargo:rerun-if-changed=../../src/upload_ring.zig");
    println!("cargo:rerun-if-env-changed=ZIG");
    if matches!(std::env::var("CARGO_CFG_TARGET_OS").as_deref(), Ok("windows" | "linux")) || std::env::var_os("CARGO_FEATURE_ZIG_PSO_PROTOTYPE").is_some() {
        let target = std::env::var("TARGET").expect("Cargo TARGET");
        let zig_target = match target.as_str() {
            "x86_64-pc-windows-msvc" => "x86_64-windows-msvc",
            "x86_64-unknown-linux-gnu" => "x86_64-linux-gnu",
            _ => panic!("zig-pso-prototype does not support target {target}"),
        };
        let out = std::path::PathBuf::from(std::env::var_os("OUT_DIR").expect("Cargo OUT_DIR"));
        let file = out.join(if target.contains("windows") { "larp_zig_pso.lib" } else { "liblarp_zig_pso.a" });
        let zig = std::env::var_os("ZIG").unwrap_or_else(|| "zig".into());
        let status = std::process::Command::new(zig)
            .arg("build-lib").arg("../../src/pso_scheduler.zig")
            .args(["-O", "ReleaseFast", "-target", zig_target, "-lc"])
            .args(if target.contains("linux") { &["-fPIC"][..] } else { &[][..] })
            .arg(format!("-femit-bin={}", file.display()))
            .status().expect("install Zig 0.14.0-dev.2456 or set ZIG");
        assert!(status.success(), "Zig PSO library failed to compile");
        let vram_file = out.join(if target.contains("windows") { "larp_zig_vram.lib" } else { "liblarp_zig_vram.a" });
        let status = std::process::Command::new(std::env::var_os("ZIG").unwrap_or_else(|| "zig".into()))
            .arg("build-lib").arg("../../src/vram_heap_abi.zig")
            .args(["-O", "ReleaseFast", "-target", zig_target, "-lc"])
            .args(if target.contains("linux") { &["-fPIC"][..] } else { &[][..] })
            .arg(format!("-femit-bin={}", vram_file.display()))
            .status().expect("install Zig 0.14.0-dev.2456 or set ZIG");
        assert!(status.success(), "Zig VRAM library failed to compile");
        println!("cargo:rustc-link-lib=static=larp_zig_vram");
        println!("cargo:rustc-link-search=native={}", out.display());
        println!("cargo:rustc-link-lib=static=larp_zig_pso");
        if target.contains("windows") {
            println!("cargo:rustc-link-lib=ntdll");
            println!("cargo:rustc-link-lib=kernel32");
        }
    }
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }
    cc::Build::new()
        .cpp(true)
        .std("c++17")
        .include("d3d12ma")
        .file("d3d12ma/D3D12MemAlloc.cpp")
        .file("d3d12ma/shim.cpp")
        .warnings(false)
        .compile("larp_d3d12ma");
}
