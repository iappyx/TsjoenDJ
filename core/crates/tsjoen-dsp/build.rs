fn main() {
    println!("cargo::rerun-if-changed=src/stretch.cpp");
    cc::Build::new()
        .cpp(true)
        .std("c++17")
        .file("src/stretch.cpp")
        .include("vendor")
        .define("SIGNALSMITH_USE_ACCELERATE", None)
        .define("ACCELERATE_NEW_LAPACK", None)
        .opt_level(3)
        .warnings(false)
        .compile("tsjoen_stretch");
    println!("cargo::rustc-link-lib=framework=Accelerate");
}
