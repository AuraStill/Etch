fn main() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    build_vision();
    let native = "../../native/NativeSupport";
    println!("cargo:rerun-if-changed={native}/include/EtchNativeSupport.h");
    println!("cargo:rerun-if-changed={native}/etch_capture.m");
    println!("cargo:rerun-if-changed=src/capture.m");
    println!("cargo:rerun-if-changed=src/hotkey.m");
    let mut build = cc::Build::new();
    build
        .include(format!("{native}/include"))
        .files([format!("{native}/etch_capture.m"), "src/capture.m".into()])
        .file("src/hotkey.m")
        .flag("-fobjc-arc")
        .flag("-fblocks")
        .flag("-mmacosx-version-min=13.0")
        .flag("-Wno-deprecated-declarations")
        .flag("-Werror=unguarded-availability-new")
        .compile("etch_capture");
    // Rust links with -nodefaultlibs. The ObjC @available checks need
    // compiler-rt even when LTO removes the last Rust reference to it.
    let clang = build
        .get_compiler()
        .to_command()
        .arg("-print-resource-dir")
        .output()
        .expect("query Apple Clang runtime location");
    assert!(clang.status.success(), "unable to locate compiler-rt");
    let resource = String::from_utf8(clang.stdout).expect("invalid Clang resource directory");
    println!(
        "cargo:rustc-link-search=native={}/lib/darwin",
        resource.trim()
    );
    println!("cargo:rustc-link-lib=static:-bundle=clang_rt.osx");
    for framework in [
        "AppKit",
        "Carbon",
        "ApplicationServices",
        "Accelerate",
        "Foundation",
        "CoreGraphics",
        "CoreVideo",
        "CoreMedia",
        "ScreenCaptureKit",
    ] {
        println!("cargo:rustc-link-lib=framework={framework}");
    }
}

fn build_vision() {
    use std::{env, path::PathBuf, process::Command};
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let src =
        PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap()).join("../../native/Sources");
    let lines = src.join("EtchText/RecognizedLine.swift");
    let main = src.join("EtchOCRHelper/main.swift");
    let target = env::var("TARGET")
        .unwrap()
        .replace("aarch64", "arm64")
        .replace("-darwin", "-macosx13.0");
    let swift = || {
        let mut c = Command::new("xcrun");
        c.current_dir(&out).args([
            "swiftc",
            "-target",
            &target,
            "-O",
            "-module-cache-path",
            "modules",
        ]);
        c
    };
    println!("cargo:rerun-if-changed={}", lines.display());
    println!("cargo:rerun-if-changed={}", main.display());
    assert!(
        swift()
            .args([
                "-parse-as-library",
                "-emit-module",
                "-module-name",
                "EtchText",
                "-emit-object",
                "-o",
                "EtchText.o"
            ])
            .arg(lines)
            .status()
            .unwrap()
            .success(),
        "build text layout module"
    );
    assert!(
        swift()
            .args(["-I", ".", "EtchText.o", "-o", "EtchOCRHelper"])
            .arg(main)
            .status()
            .unwrap()
            .success(),
        "build Vision helper"
    );
    // Keep cargo run, tests, examples and the bundle on the same helper build.
    let profile = out
        .ancestors()
        .find(|p| p.ends_with("build"))
        .unwrap()
        .parent()
        .unwrap();
    let helper = profile.join("EtchOCRHelper");
    // Replace the inode atomically. Never truncate a running signed helper
    // or expose a partially copied executable to an OCR request.
    let staged = out.join("EtchOCRHelper.staged");
    std::fs::copy(out.join("EtchOCRHelper"), &staged).unwrap();
    std::fs::rename(staged, helper).unwrap();
}
