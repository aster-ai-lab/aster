//! `aster completions` must not panic when its stdout reader is already closed.
//!
//! Bash, fish, Elvish, and PowerShell cover the original clap_complete direct-output
//! path; zsh covers the in-memory path that post-processes the generated script.

use std::path::Path;
use std::process::{Command, Stdio};

fn aster_completions(home: &Path, shell: &str) -> Command {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_aster"));
    cmd.args(["completions", shell])
        .env_clear()
        .env("HOME", home)
        .env("GROK_HOME", home)
        .env("PATH", std::env::var("PATH").unwrap_or_default())
        .env("GROK_MANAGED_CONFIG", "0")
        .stdin(Stdio::null());
    cmd
}

fn assert_closed_stdout_is_handled(shell: &str) {
    let home = tempfile::tempdir().expect("isolated home");
    let (reader, writer) = std::io::pipe().expect("pipe");
    drop(reader);

    let output = aster_completions(home.path(), shell)
        .stdout(writer)
        .stderr(Stdio::piped())
        .output()
        .expect("run completions with closed stdout");
    let stderr = String::from_utf8_lossy(&output.stderr);

    assert_eq!(
        output.status.code(),
        Some(0),
        "{shell}: closed stdout must not cause a panic/SIGABRT\nstderr:\n{stderr}"
    );
    assert!(
        !stderr.contains("panicked at"),
        "{shell}: closed stdout emitted a panic\nstderr:\n{stderr}"
    );
}

macro_rules! closed_stdout_tests {
    ($($name:ident => $shell:literal),+ $(,)?) => {
        $(
            #[test]
            fn $name() {
                assert_closed_stdout_is_handled($shell);
            }
        )+
    };
}

closed_stdout_tests! {
    bash_closed_stdout_is_handled => "bash",
    zsh_closed_stdout_is_handled => "zsh",
    fish_closed_stdout_is_handled => "fish",
    elvish_closed_stdout_is_handled => "elvish",
    powershell_closed_stdout_is_handled => "powershell",
}
