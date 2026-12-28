use std::path::PathBuf;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR")?);
    let proto_dir = manifest_dir.join("../../proto");
    let proto_file = proto_dir.join("mote.proto");

    println!("cargo:rerun-if-changed={}", proto_file.display());

    // Compile .proto using pure-Rust protox (no external protoc binary required).
    let file_descriptors = protox::compile([&proto_file], [&proto_dir])?;
    prost_build::Config::new().compile_fds(file_descriptors)?;
    Ok(())
}
