//! Programs run to completion for Roc's `Cmd`, optionally under malachi's
//! sandbox (`malachi -exec`, malachi 0.24+).

use std::collections::HashMap;
use std::process::Stdio;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::Duration;

use tokio::process::Command;
use tokio::sync::oneshot;
use tokio::task::JoinHandle;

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

/// How long a cancelled program gets to stop after the interrupt.
const CANCEL_GRACE: Duration = Duration::from_secs(5);

/// A program running in the background (`start`).
struct Job {
    outcome: JoinHandle<Outcome>,
    cancel: Option<oneshot::Sender<()>>,
}

static JOBS: Mutex<Option<HashMap<u64, Job>>> = Mutex::new(None);
static NEXT_JOB: AtomicU64 = AtomicU64::new(1);

/// Start a program in the background; call within the runtime.
pub fn start(spec: Spec) -> u64 {
    let id = NEXT_JOB.fetch_add(1, Ordering::Relaxed);
    let (cancel, cancelled) = oneshot::channel();
    let outcome = tokio::spawn(run_until(spec, cancelled));
    JOBS.lock().unwrap().get_or_insert_with(HashMap::new).insert(id, Job { outcome, cancel: Some(cancel) });
    id
}

/// Wait up to `timeout` for a started program; `None` while it runs.
pub async fn wait(id: u64, timeout: Duration) -> Option<Outcome> {
    let job = JOBS.lock().unwrap().as_mut().and_then(|jobs| jobs.remove(&id));
    let Some(mut job) = job else {
        return Some(Outcome::Failed("no such program is running".into()));
    };
    match tokio::time::timeout(timeout, &mut job.outcome).await {
        Ok(Ok(outcome)) => Some(outcome),
        Ok(Err(e)) => Some(Outcome::Failed(format!("waiting for a program: {e}"))),
        Err(_) => {
            JOBS.lock().unwrap().get_or_insert_with(HashMap::new).insert(id, job);
            None
        }
    }
}

pub fn cancel(id: u64) {
    let cancel = JOBS.lock().unwrap().as_mut().and_then(|jobs| jobs.get_mut(&id)).and_then(|job| job.cancel.take());
    if let Some(cancel) = cancel {
        let _ = cancel.send(());
    }
}

pub async fn run(spec: Spec) -> Outcome {
    // Nobody can cancel it: the sender lives as long as the run.
    let (_cancel, cancelled) = oneshot::channel();
    run_until(spec, cancelled).await
}

async fn run_until(mut spec: Spec, cancelled: oneshot::Receiver<()>) -> Outcome {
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
    let pid = child.id();
    // Dropping the future on timeout drops the child, which kills it.
    let output = child.wait_with_output();
    let finished = async {
        if spec.timeout.is_zero() {
            Ok(output.await)
        } else {
            tokio::time::timeout(spec.timeout, output).await
        }
    };
    tokio::pin!(finished);
    let waited = tokio::select! {
        waited = &mut finished => waited,
        Ok(()) = cancelled => {
            // An interrupt is what malachi -exec passes on to everything the
            // command started; killing it would leave that running.
            if let Some(pid) = pid {
                unsafe { libc::kill(pid as libc::pid_t, libc::SIGINT) };
            }
            let _ = tokio::time::timeout(CANCEL_GRACE, &mut finished).await;
            return Outcome::Failed("cancelled".into());
        }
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

#[cfg(test)]
mod tests {
    use super::*;

    fn bash(script: &str) -> Spec {
        Spec { program: "bash".into(), args: vec!["-c".into(), script.into()], cwd: ".".into(), timeout: Duration::from_secs(20), sandbox: false, readable: vec![], network: false }
    }

    #[tokio::test]
    async fn a_started_program_is_polled_and_cancelled() {
        let id = start(bash("echo hi; exit 3"));
        match wait(id, Duration::from_secs(10)).await {
            Some(Outcome::Exited { code, stdout, .. }) => assert_eq!((code, stdout.as_str()), (3, "hi\n")),
            _ => panic!("did not exit"),
        }
        assert!(matches!(wait(id, Duration::ZERO).await, Some(Outcome::Failed(_))));

        let started = std::time::Instant::now();
        let id = start(bash("exec sleep 15"));
        assert!(wait(id, Duration::from_millis(200)).await.is_none());
        cancel(id);
        cancel(id);
        assert!(matches!(wait(id, Duration::from_secs(10)).await, Some(Outcome::Failed(why)) if why == "cancelled"));
        assert!(started.elapsed() < Duration::from_secs(3));
    }
}
