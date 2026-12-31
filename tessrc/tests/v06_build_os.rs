//! v0.6.29 integration tests: per-target `[build.<target-triple>]` overrides.
//!
//! `[build.x86_64-pc-windows-msvc]` / `[build.x86_64-unknown-linux-gnu]`
//! override the base `[build]` table field by field for the selected target
//! (`--target`, default host). Arrays (`plugin-dirs`, `copy`) replace the base
//! array when present in the target table (including an explicit empty
//! array), and `ignore-os = false` overrides a base `true`. Unknown target
//! tables, unknown keys and invalid values keep the existing diagnostics.

#![cfg(all(target_arch = "x86_64", any(target_os = "windows", target_os = "linux")))]

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::OnceLock;
use std::time::{SystemTime, UNIX_EPOCH};

use tessrc::abi;

#[path = "support/memguard.rs"]
mod memguard;

const LINUX: &str = "x86_64-unknown-linux-gnu";
const WINDOWS: &str = "x86_64-pc-windows-msvc";

fn temp_base(label: &str) -> PathBuf {
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_nanos())
        .unwrap_or(0);
    let dir = std::env::temp_dir().join(format!(
        "tess-v0629-build-os-{label}-{}-{stamp}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).expect("create temp base");
    dir
}

fn tessrc(dir: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_tessrc"))
        .args(args)
        .current_dir(dir)
        .output()
        .expect("run tessrc")
}

fn text(output: &Output) -> String {
    format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    )
    .replace("\r\n", "\n")
}

fn host_target() -> &'static str {
    tessrc::target::TargetSpec::host_triple()
}

fn other_target() -> &'static str {
    if host_target() == WINDOWS {
        LINUX
    } else {
        WINDOWS
    }
}

fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("repo root")
        .to_path_buf()
}

fn runtime_dir() -> PathBuf {
    repo_root().join("runtime")
}

fn runtime_archive() -> PathBuf {
    runtime_dir()
        .join("prebuilt")
        .join(host_target())
        .join(if cfg!(windows) { "tessrt.lib" } else { "libtessrt.a" })
}

fn parse(source: &str) -> (abi::Manifest, Vec<abi::AbiDiagnostic>) {
    let (manifest, diagnostics) = abi::parse_manifest(source, "tess.toml");
    (manifest.expect("manifest"), diagnostics)
}

#[test]
fn target_override_merges_fields_and_replaces_arrays() {
    let source = r#"
[package]
name = "host"
version = "0.3.0"

[build]
plugin-mode = "static"
plugin-output = "out/base"
plugin-dirs = ["base/plugins"]
copy = [{ from = "base.txt", to = "base.txt" }]
ignore-os = true

[build.x86_64-pc-windows-msvc]
plugin-output = "out/win"
plugin-dirs = ["win/plugins"]
ignore-os = false

[build.x86_64-unknown-linux-gnu]
plugin-dirs = []
"#;
    let (manifest, diagnostics) = parse(source);
    assert!(diagnostics.is_empty(), "unexpected diagnostics: {diagnostics:?}");

    let win = manifest.for_target(WINDOWS);
    let win_build = win.build.as_ref().expect("windows build");
    assert_eq!(win_build.plugin_output.as_deref(), Some("out/win"));
    assert_eq!(win_build.plugin_dirs, vec!["win/plugins".to_string()]);
    // Unset fields fall back to the base `[build]`.
    assert_eq!(win_build.plugin_mode.as_deref(), Some("static"));
    assert_eq!(win_build.copy.len(), 1);
    assert_eq!(win_build.copy[0].from, "base.txt");
    assert!(!win_build.ignore_os);

    let linux = manifest.for_target(LINUX);
    let linux_build = linux.build.as_ref().expect("linux build");
    // Explicit empty array clears the base list (whole-array replacement).
    assert!(linux_build.plugin_dirs.is_empty());
    assert_eq!(linux_build.plugin_output.as_deref(), Some("out/base"));
    assert!(linux_build.ignore_os);

    // Unknown target keeps the base build untouched.
    let other = manifest.for_target("x86_64-unknown-none");
    assert_eq!(
        other.build.as_ref().unwrap().plugin_output.as_deref(),
        Some("out/base")
    );
}

#[test]
fn target_override_without_base_build_uses_defaults() {
    let source = r#"
[package]
name = "host"
version = "0.3.0"

[build.x86_64-pc-windows-msvc]
plugin-mode = "static"
ignore-os = true
"#;
    let (manifest, diagnostics) = parse(source);
    assert!(diagnostics.is_empty(), "unexpected diagnostics: {diagnostics:?}");
    assert!(manifest.build.is_none());
    let win = manifest.for_target(WINDOWS);
    let build = win.build.as_ref().expect("windows build");
    assert_eq!(build.plugin_mode.as_deref(), Some("static"));
    assert!(build.ignore_os);
    assert!(manifest.for_target(LINUX).build.is_none());
}

#[test]
fn target_override_diagnostics_mirror_base_errors() {
    let source = r#"
[package]
name = "host"
version = "0.3.0"

[build.windows]
plugin-output = "out/win"

[build.x86_64-pc-windows-msvc]
unknown = "x"
ignore-os = "yes"
plugin-mode = "lazy"
plugin-output = "../escape"
"#;
    let (_, diagnostics) = parse(source);
    let rendered: Vec<String> = diagnostics
        .iter()
        .map(|d| format!("{} {}", d.diagnostic.code, d.diagnostic.message))
        .collect();
    let joined = rendered.join("\n");
    assert!(
        joined.contains("E9004 unknown table `[build.windows]`")
            && joined.contains("supported targets are"),
        "expected unknown target table E9004:\n{joined}"
    );
    assert!(
        joined.contains("E9004 unknown key `unknown` in `[build.x86_64-pc-windows-msvc]`"),
        "expected unknown key E9004:\n{joined}"
    );
    assert!(
        joined.contains(
            "E9004 `[build.x86_64-pc-windows-msvc] ignore-os` must be `true` or `false`"
        ),
        "expected ignore-os E9004:\n{joined}"
    );
    assert!(
        joined.contains(
            "E9008 `[build.x86_64-pc-windows-msvc] plugin-mode` must be `dynamic` or `static`, found `lazy`"
        ),
        "expected plugin-mode E9008:\n{joined}"
    );
    assert!(
        joined.contains("E9007 `[build.x86_64-pc-windows-msvc] plugin-output` `../escape`"),
        "expected plugin-output E9007:\n{joined}"
    );
}

/// Host project whose base `copy` points at a missing file while each target
/// table copies its own existing asset.
fn copy_project(label: &str) -> PathBuf {
    let project = temp_base(label);
    fs::create_dir_all(project.join("assets")).expect("create assets");
    fs::create_dir_all(project.join("host").join("src")).expect("create src");
    fs::write(project.join("assets").join("win.txt"), "win\n").expect("write win asset");
    fs::write(project.join("assets").join("linux.txt"), "linux\n").expect("write linux asset");
    fs::write(
        project.join("host").join("src").join("main.tess"),
        "fn main() -> Unit {\n    print(\"ok\");\n}\n",
    )
    .expect("write main");
    let manifest = "[package]\nname = \"host\"\nversion = \"0.3.0\"\n\n[build]\ncopy = [{ from = \"assets/missing.txt\", to = \"missing.txt\" }]\n\n[build.x86_64-pc-windows-msvc]\ncopy = [{ from = \"assets/win.txt\", to = \"win.txt\" }]\n\n[build.x86_64-unknown-linux-gnu]\ncopy = [{ from = \"assets/linux.txt\", to = \"linux.txt\" }]\n";
    fs::write(project.join("tess.toml"), manifest).expect("write manifest");
    project
}

fn copy_name(target: &str) -> &'static str {
    if target == WINDOWS {
        "win.txt"
    } else {
        "linux.txt"
    }
}

#[test]
fn build_selects_target_override_for_host_and_cross() {
    let project = copy_project("select");
    // Host default target: only the host override is applied; the missing
    // base copy entry is never validated.
    let build = tessrc(
        &project,
        &["build", "--manifest", "tess.toml", "-o", "out/host", "host/src/main.tess"],
    );
    assert!(build.status.success(), "host build failed: {}", text(&build));
    let copied = project.join("out").join(copy_name(host_target()));
    assert_eq!(
        fs::read_to_string(&copied).expect("read host copied file").trim(),
        if host_target() == WINDOWS { "win" } else { "linux" }
    );

    // Cross target: the other target table is applied instead.
    let build = tessrc(
        &project,
        &[
            "build",
            "--manifest",
            "tess.toml",
            "--target",
            other_target(),
            "-o",
            "out/cross",
            "host/src/main.tess",
        ],
    );
    assert!(build.status.success(), "cross build failed: {}", text(&build));
    let copied = project.join("out").join(copy_name(other_target()));
    assert_eq!(
        fs::read_to_string(&copied).expect("read cross copied file").trim(),
        if other_target() == WINDOWS { "win" } else { "linux" }
    );
}

fn bootstrap_compiler(skip: &mut bool) -> Option<&'static Path> {
    static BUILT: OnceLock<Option<PathBuf>> = OnceLock::new();
    let built = BUILT.get_or_init(|| {
        let cap = memguard::budget_for(1536, "v06_build_os bootstrap")?;
        let dir = std::env::temp_dir().join(format!(
            "tess-v0629-build-os-boot-{}",
            std::process::id()
        ));
        let output = dir.join(if cfg!(windows) { "tessc.exe" } else { "tessc" });
        let entry = repo_root().join("tessc").join("src").join("90_main.tess");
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
fn bootstrap_selects_host_target_override() {
    let mut skip = false;
    let Some(compiler) = bootstrap_compiler(&mut skip) else {
        eprintln!("skipped bootstrap_selects_host_target_override: memory budget");
        return;
    };
    let project = copy_project("boot");
    let build = bootstrap_build(compiler, &project);
    assert!(
        build.status.success(),
        "bootstrap host build failed: {}",
        text(&build)
    );
    let copied = project
        .join("host")
        .join("src")
        .join(copy_name(host_target()));
    assert!(
        copied.is_file(),
        "expected host override copy at {}: {}",
        copied.display(),
        text(&build)
    );

    // Unknown target table fails with the same E9004 diagnostics.
    let dir = temp_base("boot-invalid");
    fs::create_dir_all(dir.join("host").join("src")).expect("create src");
    fs::write(
        dir.join("host").join("src").join("main.tess"),
        "fn main() -> Unit {\n    print(\"ok\");\n}\n",
    )
    .expect("write main");
    fs::write(
        dir.join("tess.toml"),
        "[package]\nname = \"host\"\nversion = \"0.3.0\"\n\n[build.macos]\nignore-os = true\n",
    )
    .expect("write manifest");
    let build = bootstrap_build(compiler, &dir);
    assert!(!build.status.success(), "bootstrap must reject unknown target table");
    let combined = text(&build);
    assert!(
        combined.contains("E9004") && combined.contains("[build.macos]"),
        "expected bootstrap E9004 unknown table diagnostic: {combined}"
    );
}
