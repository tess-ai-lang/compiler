//! v0.6.28 integration tests: plugin manifest `ignore-os` flag.
//!
//! `[build] ignore-os = true` and `[plugins.<alias>] ignore-os = true` skip
//! the target-OS validation of a declared plugin's `.tlb` archive (the
//! effective flag is true when either is set). Non-boolean values fail with
//! `E9004`. A static host can therefore consume an archive built on another
//! OS and recompile its packaged sources for the host target.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::OnceLock;
use std::time::{SystemTime, UNIX_EPOCH};

use tessrc::tlb;

#[path = "support/memguard.rs"]
mod memguard;

fn fixture() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests")
        .join("fixtures")
        .join("plugins")
        .join("dyn")
}

fn temp_base(label: &str) -> PathBuf {
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_nanos())
        .unwrap_or(0);
    let dir = std::env::temp_dir().join(format!(
        "tess-v0628-ignore-os-{label}-{}-{stamp}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).expect("create temp base");
    dir
}

fn copy_dir(source: &Path, target: &Path) {
    fs::create_dir_all(target).expect("create target");
    for entry in fs::read_dir(source).expect("read dir") {
        let entry = entry.expect("entry");
        let path = entry.path();
        let destination = target.join(entry.file_name());
        if path.is_dir() {
            copy_dir(&path, &destination);
        } else {
            fs::copy(&path, &destination).expect("copy file");
        }
    }
}

fn tessrc(dir: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_tessrc"))
        .args(args)
        .current_dir(dir)
        .output()
        .expect("run tessrc")
}

fn run_exe(path: &Path, dir: &Path) -> Output {
    Command::new(path)
        .current_dir(dir)
        .output()
        .expect("run exe")
}

fn exe(dir: &Path, stem: &str) -> PathBuf {
    dir.join("host")
        .join("src")
        .join(format!("{stem}{}", std::env::consts::EXE_SUFFIX))
}

fn text(output: &Output) -> String {
    format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    )
    .replace("\r\n", "\n")
}

fn native_backend_available() -> bool {
    cfg!(all(
        target_arch = "x86_64",
        any(target_os = "linux", target_os = "windows")
    ))
}

fn manifest_path(dir: &Path) -> PathBuf {
    dir.join("tess.toml")
}

fn tlb_of(dir: &Path) -> PathBuf {
    dir.join("dist").join("math").join("math.tlb")
}

fn other_target() -> &'static str {
    if cfg!(windows) {
        "x86_64-unknown-linux-gnu"
    } else {
        "x86_64-pc-windows-msvc"
    }
}

fn set_mode(dir: &Path, mode: &str) {
    let manifest = fs::read_to_string(manifest_path(dir))
        .expect("manifest")
        .replace(
            "plugin-mode = \"dynamic\"",
            &format!("plugin-mode = \"{mode}\""),
        );
    fs::write(manifest_path(dir), manifest).expect("write manifest");
}

/// Rewrite `[plugins.math]` so the plugin is referenced only by its `.tlb`.
fn use_tlb_only(dir: &Path) {
    let manifest = fs::read_to_string(manifest_path(dir)).expect("manifest");
    let replaced = manifest
        .lines()
        .map(|line| {
            if line.trim_start().starts_with("source =") || line.trim_start().starts_with("abi =") {
                String::new()
            } else {
                line.to_string()
            }
        })
        .collect::<Vec<_>>()
        .join("\n");
    let replaced = replaced.replacen(
        "[plugins.math]",
        "[plugins.math]\ntlb = \"dist/math/math.tlb\"",
        1,
    );
    fs::write(manifest_path(dir), replaced).expect("write manifest");
    let _ = fs::remove_dir_all(dir.join("math"));
    fs::remove_file(dir.join("math.tessabi.json")).ok();
}

fn add_manifest_line(dir: &Path, anchor: &str, line: &str) {
    let manifest = fs::read_to_string(manifest_path(dir)).expect("manifest");
    assert!(manifest.contains(anchor), "anchor `{anchor}` missing");
    let patched = manifest.replacen(anchor, &format!("{anchor}\n{line}"), 1);
    fs::write(manifest_path(dir), patched).expect("write manifest");
}

/// Build a project whose `math` `.tlb` targets the other OS, referenced only
/// by `tlb = "dist/math/math.tlb"` in static mode.
fn wrong_target_project(label: &str) -> PathBuf {
    let dir = temp_base(label);
    copy_dir(&fixture(), &dir);
    let build = tessrc(
        &dir,
        &["build", "--manifest", "tess.toml", "host/src/main.tess"],
    );
    assert!(
        build.status.success(),
        "initial build failed: {}",
        text(&build)
    );
    let bytes = fs::read(tlb_of(&dir)).expect("read built tlb");
    let archive = tlb::unpack_tlb(&bytes).expect("valid tlb");
    let contract = archive
        .entry("math.tessabi.json")
        .expect("contract entry")
        .to_vec();
    let header = archive.entry("math.h").expect("header entry").to_vec();
    let mb = archive.entry("plugin.mb").expect("mb entry").to_vec();
    let source = archive
        .entry("src/math.tess")
        .expect("source entry")
        .to_vec();
    let source_text = String::from_utf8(source).expect("source utf8");
    let repacked = tlb::pack_tlb(
        "math",
        other_target(),
        archive.meta.entry.strip_prefix("src/").unwrap_or(&archive.meta.entry),
        archive.meta.abi_version,
        &archive.meta.hash,
        &contract,
        &header,
        &mb,
        &[("math.tess".to_string(), source_text)],
        &archive.meta.references,
    )
    .expect("repack wrong-target tlb");
    fs::write(tlb_of(&dir), &repacked).expect("write wrong-target tlb");
    use_tlb_only(&dir);
    set_mode(&dir, "static");
    let _ = fs::remove_file(exe(&dir, "main"));
    let _ = fs::remove_file(dir.join("host").join("src").join(format!(
        "math.0.3.0.{}",
        if cfg!(windows) { "dll" } else { "so" }
    )));
    dir
}

fn assert_static_build_runs(dir: &Path, output: &Output) {
    assert!(
        output.status.success(),
        "static build with ignore-os failed: {}",
        text(output)
    );
    assert!(
        text(output).contains("bundled math"),
        "expected bundled math: {}",
        text(output)
    );
    let run = run_exe(&exe(dir, "main"), dir);
    assert!(run.status.success(), "static run failed: {}", text(&run));
    let stdout = String::from_utf8_lossy(&run.stdout).replace("\r\n", "\n");
    assert!(stdout.contains("3\n"), "stdout: {stdout}");
}

#[test]
fn mismatched_tlb_target_still_fails_without_ignore_os() {
    if !native_backend_available() {
        return;
    }
    let dir = wrong_target_project("negative");
    let build = tessrc(
        &dir,
        &["build", "--manifest", "tess.toml", "host/src/main.tess"],
    );
    assert!(!build.status.success(), "target mismatch must fail");
    let combined = text(&build);
    assert!(
        combined.contains("E9007") && combined.contains(other_target()),
        "expected E9007 target diagnostic: {combined}"
    );
    assert!(!exe(&dir, "main").exists(), "no exe may be written");
}

#[test]
fn plugin_ignore_os_skips_tlb_target_check() {
    if !native_backend_available() {
        return;
    }
    let dir = wrong_target_project("plugin");
    add_manifest_line(&dir, "[plugins.math]", "ignore-os = true");
    let build = tessrc(
        &dir,
        &["build", "--manifest", "tess.toml", "host/src/main.tess"],
    );
    assert_static_build_runs(&dir, &build);
}

#[test]
fn build_ignore_os_skips_tlb_target_check() {
    if !native_backend_available() {
        return;
    }
    let dir = wrong_target_project("build");
    add_manifest_line(&dir, "[build]", "ignore-os = true");
    let build = tessrc(
        &dir,
        &["build", "--manifest", "tess.toml", "host/src/main.tess"],
    );
    assert_static_build_runs(&dir, &build);
}

#[test]
fn non_boolean_ignore_os_fails_with_e9004() {
    if !native_backend_available() {
        return;
    }
    let dir = wrong_target_project("invalid-plugin");
    add_manifest_line(&dir, "[plugins.math]", "ignore-os = \"yes\"");
    let build = tessrc(
        &dir,
        &["build", "--manifest", "tess.toml", "host/src/main.tess"],
    );
    assert!(!build.status.success(), "non-boolean ignore-os must fail");
    let combined = text(&build);
    assert!(
        combined.contains("E9004") && combined.contains("ignore-os"),
        "expected E9004 ignore-os diagnostic: {combined}"
    );

    let dir = wrong_target_project("invalid-build");
    add_manifest_line(&dir, "[build]", "ignore-os = 1");
    let build = tessrc(
        &dir,
        &["build", "--manifest", "tess.toml", "host/src/main.tess"],
    );
    assert!(!build.status.success(), "non-boolean build ignore-os must fail");
    let combined = text(&build);
    assert!(
        combined.contains("E9004") && combined.contains("ignore-os"),
        "expected E9004 ignore-os diagnostic: {combined}"
    );
}

fn runtime_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("repo root")
        .join("runtime")
}

fn runtime_archive() -> PathBuf {
    let triple = tessrc::target::TargetSpec::host_triple();
    runtime_dir()
        .join("prebuilt")
        .join(triple)
        .join(if cfg!(windows) { "tessrt.lib" } else { "libtessrt.a" })
}

fn bootstrap_compiler(skip: &mut bool) -> Option<&'static Path> {
    static BUILT: OnceLock<Option<PathBuf>> = OnceLock::new();
    let built = BUILT.get_or_init(|| {
        let cap = memguard::budget_for(1536, "v06_ignore_os bootstrap")?;
        let dir = std::env::temp_dir().join(format!(
            "tess-v0628-ignore-os-boot-{}",
            std::process::id()
        ));
        let output = dir.join(if cfg!(windows) { "tessc.exe" } else { "tessc" });
        let entry = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .expect("repo root")
            .join("tessc")
            .join("src")
            .join("90_main.tess");
        let mut command = Command::new(env!("CARGO_BIN_EXE_tessrc"));
        command.arg("build").arg("-o").arg(&output).arg(&entry);
        command.env("TESS_RUNTIME_DIR", runtime_dir());
        command.env("TESS_RUNTIME_ARCHIVE", runtime_archive());
        let result = memguard::output_limited(&mut command, cap).expect("run tessrc build");
        assert!(
            result.status.success(),
            "bootstrap build failed:\n{}{}",
            String::from_utf8_lossy(&result.stdout),
            String::from_utf8_lossy(&result.stderr)
        );
        Some(output)
    });
    if built.is_none() {
        *skip = true;
    }
    built.as_deref()
}

fn bootstrap_build(compiler: &Path, dir: &Path) -> Output {
    Command::new(compiler)
        .args(["build", "--manifest", "tess.toml", "host/src/main.tess"])
        .current_dir(dir)
        .env("PATH", "")
        .env("TESS_LINK", env!("CARGO_BIN_EXE_tessrc-link"))
        .env("TESS_RUNTIME_DIR", runtime_dir())
        .env("TESS_RUNTIME_ARCHIVE", runtime_archive())
        .output()
        .expect("bootstrap build")
}

#[test]
fn bootstrap_ignore_os_skips_tlb_target_check() {
    if !native_backend_available() {
        return;
    }
    let mut skip = false;
    let Some(compiler) = bootstrap_compiler(&mut skip) else {
        eprintln!("skipped bootstrap_ignore_os_skips_tlb_target_check: memory budget");
        return;
    };
    // Negative: without ignore-os the bootstrap compiler still rejects the
    // mismatched archive.
    let negative = wrong_target_project("boot-negative");
    let build = bootstrap_build(compiler, &negative);
    assert!(!build.status.success(), "bootstrap must reject target mismatch");
    let combined = text(&build);
    assert!(
        combined.contains("E9007") && combined.contains(other_target()),
        "expected bootstrap E9007 target diagnostic: {combined}"
    );

    // Per-plugin flag and global `[build]` flag both skip the check.
    let dir = wrong_target_project("boot-plugin");
    add_manifest_line(&dir, "[plugins.math]", "ignore-os = true");
    let build = bootstrap_build(compiler, &dir);
    assert_static_build_runs(&dir, &build);

    let dir = wrong_target_project("boot-build");
    add_manifest_line(&dir, "[build]", "ignore-os = true");
    let build = bootstrap_build(compiler, &dir);
    assert_static_build_runs(&dir, &build);

    // Invalid non-boolean value fails with E9004.
    let dir = wrong_target_project("boot-invalid");
    add_manifest_line(&dir, "[plugins.math]", "ignore-os = \"yes\"");
    let build = bootstrap_build(compiler, &dir);
    assert!(!build.status.success(), "bootstrap must reject non-boolean ignore-os");
    let combined = text(&build);
    assert!(
        combined.contains("E9004") && combined.contains("ignore-os"),
        "expected bootstrap E9004 ignore-os diagnostic: {combined}"
    );
}
