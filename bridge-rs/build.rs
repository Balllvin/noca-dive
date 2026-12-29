use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=src/darwin_shm.c");
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let obj = out_dir.join("darwin_shm.o");
    let lib = out_dir.join("libdarwin_shm.a");

    let status = Command::new("clang")
        .args(["-O3", "-c", "src/darwin_shm.c", "-o"])
        .arg(&obj)
        .status()
        .expect("clang failed");
    assert!(status.success(), "clang failed to compile darwin_shm.c");

    let ar = Command::new("ar")
        .args(["crs"])
        .arg(&lib)
        .arg(&obj)
        .status()
        .expect("ar failed");
    assert!(ar.success(), "ar failed to archive libdarwin_shm.a");

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=darwin_shm");
}
