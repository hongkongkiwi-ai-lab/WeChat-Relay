fn main() {
    println!("cargo:rerun-if-changed=native/macos_bridge.h");
    println!("cargo:rerun-if-changed=native/macos_bridge.m");

    #[cfg(target_os = "macos")]
    {
        cc::Build::new()
            .file("native/macos_bridge.m")
            .flag("-fobjc-arc")
            .flag("-Wno-deprecated-declarations")
            .compile("wechat_macos_bridge");

        println!("cargo:rustc-link-lib=framework=Foundation");
        println!("cargo:rustc-link-lib=framework=AppKit");
        println!("cargo:rustc-link-lib=framework=CoreGraphics");
        println!("cargo:rustc-link-lib=framework=CoreFoundation");
        println!("cargo:rustc-link-lib=framework=ApplicationServices");
        println!("cargo:rustc-link-lib=framework=Vision");
        println!("cargo:rustc-link-lib=framework=ImageIO");
    }
}
