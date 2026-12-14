//! Programs run to completion for Roc's `Cmd`, optionally under malachi's
//! sandbox (`malachi -exec`, malachi 0.24+).

use std::process::Stdio;
use std::time::Duration;

use tokio::process::Command;

/// Each of stdout and stderr is cut to this many bytes.
const MAX_OUTPUT: usize = 4 << 20;

pub struct Spec {
    pub program: String,
    pub args: Vec<String>,
    pub cwd: String,
    pub timeout: Duration,
    pub sandbox: bool,
    pub readable: Vec<String>,
    pub network: bool,
}

pub enum Outcome {
    Exited { code: i32, stdout: String, stderr: String },
    TimedOut,
    Failed(String),
}

/// `malachi -exec`'s own exit statuses: the command ran past its timeout,
/// or malachi could not run it (bad flags, no sandbox on this machine).
const EXEC_TIMED_OUT: i32 = 124;
const EXEC_CANNOT_RUN: i32 = 125;

/// How much longer than the command's own timeout malachi gets to report it.
const EXEC_GRACE: Duration = Duration::from_secs(30);

pub async fn run(mut spec: Spec) -> Outcome {
    if spec.sandbox && !spec.timeout.is_zero() {
        // malachi times the command out itself (and says so with 124);
        // this one only catches a malachi that hangs.
        spec.timeout += EXEC_GRACE;
    }
    let mut cmd = if spec.sandbox { confined(&spec) } else { plain(&spec) };
    cmd.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).kill_on_drop(true);
    let child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => {
            let what = if spec.sandbox { malachi() } else { spec.program.clone() };
            return Outcome::Failed(format!("starting {what}: {e}"));
        }
    };
    // Dropping the future on timeout drops the child, which kills it.
    let waited = if spec.timeout.is_zero() {
        Ok(child.wait_with_output().await)
    } else {
        tokio::time::timeout(spec.timeout, child.wait_with_output()).await
    };
    match waited {
        Err(_) => Outcome::TimedOut,
        Ok(Err(e)) => Outcome::Failed(format!("running {}: {e}", spec.program)),
        Ok(Ok(out)) if spec.sandbox && out.status.code() == Some(EXEC_TIMED_OUT) => Outcome::TimedOut,
        Ok(Ok(out)) if spec.sandbox && out.status.code() == Some(EXEC_CANNOT_RUN) => {
            Outcome::Failed(format!("malachi -exec could not run {}: {}", spec.program, text(&out.stderr).trim()))
        }
        Ok(Ok(out)) => Outcome::Exited {
            // Killed by a signal: report it as the shell would, 128 + signal.
            code: out.status.code().unwrap_or_else(|| {
                use std::os::unix::process::ExitStatusExt;
                128 + out.status.signal().unwrap_or(0)
            }),
            stdout: text(&out.stdout),
            stderr: text(&out.stderr),
        },
    }
}

fn plain(spec: &Spec) -> Command {
    let mut cmd = Command::new(&spec.program);
    cmd.args(&spec.args).current_dir(&spec.cwd);
    cmd
}

/// The malachi that runs sandboxed commands: `$MALACHI`, or `malachi` on the
/// PATH.
fn malachi() -> String {
    std::env::var("MALACHI").ok().filter(|m| !m.is_empty()).unwrap_or_else(|| "malachi".into())
}

/// The program under `malachi -exec`: malachi's sandbox from its settings,
/// writable only in the working directory (and caches, and a private temp
/// directory), with the readable directories added and the network as asked.
fn confined(spec: &Spec) -> Command {
    let abs = |p: &str| std::fs::canonicalize(p).map(|p| p.display().to_string()).unwrap_or_else(|_| p.to_string());
    let mut cmd = Command::new(malachi());
    cmd.args(["-exec", "-cwd", &abs(&spec.cwd), "-network", if spec.network { "on" } else { "off" }]);
    for dir in &spec.readable {
        cmd.args(["-readable", &abs(dir)]);
    }
    if !spec.timeout.is_zero() {
        cmd.args(["-timeout", &format!("{}s", spec.timeout.saturating_sub(EXEC_GRACE).as_secs().max(1))]);
    }
    cmd.arg("--").arg(&spec.program).args(&spec.args);
    cmd
}

fn text(bytes: &[u8]) -> String {
    let cut = &bytes[..bytes.len().min(MAX_OUTPUT)];
    let mut s = String::from_utf8_lossy(cut).into_owned();
    if bytes.len() > MAX_OUTPUT {
        s.push_str("\n[… output cut]");
    }
    s
}
