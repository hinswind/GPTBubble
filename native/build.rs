fn main() {
    println!("cargo:rerun-if-changed=src/windows.cpp");
    println!("cargo:rerun-if-changed=src/bubble.hpp");
    let mut build = cc::Build::new();
    build
        .cpp(true)
        .file("src/windows.cpp")
        .flag("/std:c++17")
        .flag("/utf-8")
        .flag("/EHsc");
    if std::env::var_os("CARGO_FEATURE_FIXTURE").is_some() {
        build.define("BUBBLE_FIXTURE", None);
    }
    build.compile("bubble_windows");
    for lib in [
        "user32", "shell32", "gdi32", "gdiplus", "ole32", "oleaut32", "wbemuuid", "rstrtmgr",
        "wtsapi32", "iphlpapi", "dwmapi", "comctl32", "ws2_32",
    ] {
        println!("cargo:rustc-link-lib={lib}");
    }
}
