//! The agent registry: what Roc's `Agent` and `Viewer` modules talk to.
//!
//! Every agent is driven by a backend. Today that's [`rpc::RpcAgent`], a
//! `malachi -mode rpc` child process; an in-process backend can sit beside it
//! later without changing anything above this module. Backends report what
//! happens by updating their [`Status`] and emitting [`Event`]s through the
//! [`Hub`], which records them in the run's [`Feed`] (memory, `trace.jsonl`,
//! the viewer), queues the ones Roc asks about, and wakes whoever is waiting.
//!
//! Roc calls in from one thread and blocks on [`Hub::block_on`]; the agents'
//! I/O and the viewer run on the tokio runtime's worker threads.

use std::collections::{HashMap, VecDeque};
use std::future::Future;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use tokio::runtime::Runtime;
use tokio::sync::Notify;
use tokio::time::Instant;
use viewer::{Command, Controls, Event, Feed, Site};

use crate::rpc::RpcAgent;
use crate::ui::RocUi;

/// How to start an agent (Roc's `Agent.Config`).
pub struct Config {
    pub malachi: String,
    pub cwd: String,
    pub model: String,
    pub thinking: String,
    pub network: bool,
    pub session: bool,
    /// Run limits; 0 keeps malachi's default from its settings.
    pub max_turns: u64,
    pub max_tool_calls: u64,
    pub max_cost: f64,
    pub timeout_s: u64,
    /// Text opening the system prompt (`-role`); "" keeps malachi's.
    pub role: String,
    /// The built-in tools offered (`-tools`); empty offers all.
    pub tools: Vec<String>,
    pub no_mcp: bool,
    /// Start in plan mode: a read-only workspace.
    pub plan_mode: bool,
}

/// How a run ended.
#[derive(Clone, Debug)]
pub enum Outcome {
    Settled(String),
    Failed(String),
}

/// Where an agent is between runs.
#[derive(Default)]
pub struct Status {
    /// A run was started and hasn't settled.
    pub running: bool,
    /// How the latest run ended; `None` before the first one and while one runs.
    pub outcome: Option<Outcome>,
    /// Why the agent's process is gone, once it is.
    pub exited: Option<String>,
    /// The latest run's answer (JSON) or why it has none, when it asked
    /// for one; `None` when it asked for none.
    pub answer: Option<Result<String, String>>,
    /// What the latest run used, so far.
    pub usage: Usage,
}

/// A run's model calls: the model, how many turns (assistant messages),
/// tokens and cost, and when it started and settled (`Instant`s, so the
/// duration is right however the clock moves).
#[derive(Clone, Default)]
pub struct Usage {
    pub model: String,
    pub turns: u64,
    pub tokens: u64,
    pub cost: f64,
    pub started: Option<std::time::Instant>,
    pub ended: Option<std::time::Instant>,
}

impl Usage {
    /// How long the run took, or has taken so far, in milliseconds.
    pub fn ms(&self) -> u64 {
        match (self.started, self.ended) {
            (Some(start), Some(end)) => end.duration_since(start).as_millis() as u64,
            (Some(start), None) => start.elapsed().as_millis() as u64,
            _ => 0,
        }
    }
}

/// The event kinds Roc's `next_event!` returns; the rest only go to the feed.
const ROC_KINDS: &[&str] = &["run_start", "tool_start", "tool_end", "reply", "limit", "answer", "settled", "failed", "exited"];

/// Events Roc hasn't collected are dropped, oldest first, past this many.
const MAX_QUEUED_EVENTS: usize = 100_000;

pub enum Backend {
    Rpc(RpcAgent),
}

pub struct AgentHandle {
    pub status: Mutex<Status>,
    backend: OnceLock<Backend>,
}

impl AgentHandle {
    fn backend(&self) -> &Backend {
        self.backend.get().expect("agent backend set at spawn")
    }
}

pub struct Hub {
    rt: Runtime,
    agents: Mutex<HashMap<u64, Arc<AgentHandle>>>,
    next_id: AtomicU64,
    /// Events for Roc's `next_event!`.
    queue: Mutex<VecDeque<Event>>,
    /// Signalled on every status change and every new event.
    changed: Notify,
    feed: Arc<Feed>,
    /// Pages the app publishes beside the agent viewer.
    site: Arc<Site>,
    trace_path: Option<PathBuf>,
    ended: AtomicBool,
}

static HUB: OnceLock<Hub> = OnceLock::new();

pub fn hub() -> &'static Hub {
    HUB.get_or_init(|| {
        let trace_path = trace_path();
        let feed = Feed::new(trace_path.as_deref());
        Hub {
            rt: tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .thread_name("malachi-roc")
                .enable_all()
                .build()
                .expect("start the tokio runtime"),
            agents: Mutex::new(HashMap::new()),
            next_id: AtomicU64::new(1),
            queue: Mutex::new(VecDeque::new()),
            changed: Notify::new(),
            feed: Arc::new(feed),
            site: Arc::new(Site::default()),
            trace_path,
            ended: AtomicBool::new(false),
        }
    })
}

/// Where this run's trace goes: `$MALACHI_ROC_RUNS` (default `runs`) /
/// `<UTC date and time>-<pid>/trace.jsonl`, or nowhere with
/// `MALACHI_ROC_TRACE=off`.
fn trace_path() -> Option<PathBuf> {
    if std::env::var("MALACHI_ROC_TRACE").is_ok_and(|v| v == "off" || v == "0") {
        return None;
    }
    let dir = std::env::var("MALACHI_ROC_RUNS").unwrap_or_else(|_| "runs".into());
    let stamp = utc_stamp(viewer::now_ms() / 1000);
    Some(PathBuf::from(dir).join(format!("{stamp}-{}", std::process::id())).join("trace.jsonl"))
}

/// `2026-12-12T16-20-05` for a Unix time, in UTC.
fn utc_stamp(secs: u64) -> String {
    let days = (secs / 86_400) as i64;
    let rem = secs % 86_400;
    // Howard Hinnant's civil_from_days.
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{day:02}T{:02}-{:02}-{:02}", rem / 3600, (rem / 60) % 60, rem % 60)
}

impl Hub {
    pub fn site(&self) -> &Site {
        &self.site
    }

    /// Run a future to completion from Roc's thread.
    pub fn block_on<F: Future>(&self, fut: F) -> F::Output {
        self.rt.block_on(fut)
    }

    /// Run `fut` in the background.
    pub fn run_in_background<F: Future<Output = ()> + Send + 'static>(&self, fut: F) {
        self.rt.spawn(fut);
    }

    /// Record the run's start, named after the program.
    pub fn begin_run(&self, args: &[String]) {
        // `roc build` names a program after its file, so examples are all
        // `main`: use the directory's name for those.
        let name = args
            .first()
            .map(|p| {
                let mut parts = p.rsplit('/');
                match (parts.next(), parts.next()) {
                    (Some("main"), Some(dir)) if !dir.is_empty() && dir != "." => dir.to_string(),
                    (Some(base), _) => base.to_string(),
                    _ => p.clone(),
                }
            })
            .unwrap_or_else(|| "run".into());
        let detail = self.trace_path.as_ref().map(|p| p.display().to_string()).unwrap_or_default();
        self.emit(Event::now(0, "run_start").name(name).detail(detail));
    }

    /// Record the end of the orchestration (once).
    pub fn end_run(&self) {
        if !self.ended.swap(true, Ordering::Relaxed) {
            self.emit(Event::now(0, "run_end"));
        }
    }

    /// Record an event and wake waiters.
    pub fn emit(&self, event: Event) {
        if event.agent != 0 && ROC_KINDS.contains(&event.kind.as_str()) {
            let mut queue = self.queue.lock().unwrap();
            if queue.len() >= MAX_QUEUED_EVENTS {
                queue.pop_front();
            }
            queue.push_back(event.clone());
        }
        self.feed.push(event);
        self.changed.notify_waiters();
    }

    /// Change an agent's status and wake waiters.
    pub fn update(&self, agent: &AgentHandle, f: impl FnOnce(&mut Status)) {
        f(&mut agent.status.lock().unwrap());
        self.changed.notify_waiters();
    }

    fn get(&self, id: u64) -> Option<Arc<AgentHandle>> {
        self.agents.lock().unwrap().get(&id).cloned()
    }

    /// Wait until `check` returns something, or the timeout (0: none) passes.
    async fn wait_until<T>(&self, timeout_ms: u64, mut check: impl FnMut() -> Option<T>) -> Option<T> {
        let deadline = (timeout_ms > 0).then(|| Instant::now() + Duration::from_millis(timeout_ms));
        loop {
            // Register for the wake-up before checking, so a change between
            // the check and the await isn't missed.
            let notified = self.changed.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if let Some(v) = check() {
                return Some(v);
            }
            match deadline {
                Some(d) => {
                    if tokio::time::timeout_at(d, notified).await.is_err() {
                        return check();
                    }
                }
                None => notified.await,
            }
        }
    }

    pub fn spawn(&'static self, cfg: Config) -> Result<u64, String> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let handle = Arc::new(AgentHandle { status: Mutex::new(Status::default()), backend: OnceLock::new() });
        let backend = self.block_on(RpcAgent::spawn(self, id, handle.clone(), &cfg))?;
        let _ = handle.backend.set(Backend::Rpc(backend));
        self.agents.lock().unwrap().insert(id, handle);
        self.emit(Event::now(id, "spawned").name(&cfg.cwd).detail(&cfg.model));
        Ok(id)
    }

    /// Start a run. A non-empty `answer` is a JSON answer spec
    /// (`{"schema", "tool"?, "description"?}`) asking the run for its
    /// result as data.
    pub fn prompt(&'static self, id: u64, message: String, answer: String) -> Result<(), String> {
        let agent = self.get(id).ok_or_else(|| format!("no agent {id}"))?;
        let answer = if answer.is_empty() {
            None
        } else {
            Some(serde_json::from_str::<serde_json::Value>(&answer).map_err(|e| format!("the answer spec is not JSON: {e}"))?)
        };
        {
            let mut status = agent.status.lock().unwrap();
            if let Some(why) = &status.exited {
                return Err(format!("agent {id} has exited: {why}"));
            }
            if status.running {
                return Err(format!("agent {id} is still working on its last prompt"));
            }
            status.running = true;
            status.outcome = None;
            // Until the run says otherwise (its answer event).
            status.answer = answer.as_ref().map(|_| Err("the run has not settled".to_string()));
        }
        self.emit(Event::now(id, "prompted").detail(&message));
        let sent = match agent.backend() {
            Backend::Rpc(rpc) => self.block_on(rpc.prompt(message, answer)),
        };
        if let Err(why) = &sent {
            self.update(&agent, |s| {
                s.running = false;
                s.outcome = Some(Outcome::Failed(why.clone()));
            });
            self.emit(Event::now(id, "failed").detail(why).error(true));
        }
        sent
    }

    /// Redirect a run in progress: the message goes in before the agent's
    /// next model call.
    pub async fn steer(&self, id: u64, message: String) -> Result<(), String> {
        let agent = self.get(id).ok_or_else(|| format!("no agent {id}"))?;
        if !agent.status.lock().unwrap().running {
            return Err(format!("agent {id} isn't working on anything to steer"));
        }
        match agent.backend() {
            Backend::Rpc(rpc) => rpc.steer(message.clone()).await?,
        }
        self.emit(Event::now(id, "steered").detail(message));
        Ok(())
    }

    /// Stop a run in progress; it settles as failed.
    pub async fn abort(&self, id: u64) -> Result<(), String> {
        let agent = self.get(id).ok_or_else(|| format!("no agent {id}"))?;
        if !agent.status.lock().unwrap().running {
            return Err(format!("agent {id} isn't working on anything to abort"));
        }
        match agent.backend() {
            Backend::Rpc(rpc) => rpc.abort().await?,
        }
        self.emit(Event::now(id, "aborted"));
        Ok(())
    }

    /// The latest run's answer, as JSON, or why there is none.
    pub fn answer(&self, id: u64) -> Result<String, String> {
        let agent = self.get(id).ok_or_else(|| format!("no agent {id}"))?;
        let status = agent.status.lock().unwrap();
        if status.running {
            return Err(format!("agent {id} is still running"));
        }
        status.answer.clone().unwrap_or_else(|| Err("the run asked for no answer".into()))
    }

    /// What the agent's latest run used (so far, while it runs).
    pub fn usage(&self, id: u64) -> Result<Usage, String> {
        let agent = self.get(id).ok_or_else(|| format!("no agent {id}"))?;
        let status = agent.status.lock().unwrap();
        Ok(status.usage.clone())
    }

    /// The outcome to report for an agent that isn't running, if it isn't.
    fn finished(&self, id: u64) -> Option<Outcome> {
        let Some(agent) = self.get(id) else {
            return Some(Outcome::Failed(format!("no agent {id}")));
        };
        let status = agent.status.lock().unwrap();
        if status.running {
            return None;
        }
        Some(match (&status.outcome, &status.exited) {
            (Some(outcome), _) => outcome.clone(),
            (None, Some(why)) => Outcome::Failed(format!("agent {id} has exited: {why}")),
            (None, None) => Outcome::Failed(format!("agent {id} has not been prompted")),
        })
    }

    pub fn wait(&self, id: u64, timeout_ms: u64) -> Option<Outcome> {
        self.block_on(self.wait_until(timeout_ms, || self.finished(id)))
    }

    pub fn wait_any(&self, ids: &[u64], timeout_ms: u64) -> Option<(u64, Outcome)> {
        if ids.is_empty() {
            return None;
        }
        self.block_on(self.wait_until(timeout_ms, || {
            ids.iter().find_map(|&id| self.finished(id).map(|o| (id, o)))
        }))
    }

    pub fn next_event(&self, ids: &[u64], timeout_ms: u64) -> Option<Event> {
        self.block_on(self.wait_until(timeout_ms, || {
            let mut queue = self.queue.lock().unwrap();
            let at = queue.iter().position(|e| ids.contains(&e.agent))?;
            queue.remove(at)
        }))
    }

    pub fn close(&self, id: u64) {
        let agent = self.agents.lock().unwrap().remove(&id);
        if let Some(agent) = agent {
            match agent.backend() {
                Backend::Rpc(rpc) => rpc.kill(),
            }
            self.emit(Event::now(id, "closed"));
        }
    }

    /// Serve the viewer for this run on `addr` (or `$MALACHI_ROC_VIEWER_ADDR`,
    /// which wins, so a program can be watched from elsewhere without
    /// changing it) and return its URL.
    pub fn serve_viewer(&'static self, addr: &str) -> Result<String, String> {
        let from_env = std::env::var("MALACHI_ROC_VIEWER_ADDR").ok().filter(|a| !a.is_empty());
        let addr = from_env.as_deref().unwrap_or(addr);
        let controls: Controls = Arc::new(move |command| {
            Box::pin(async move {
                match command {
                    Command::Abort(id) => hub().abort(id).await,
                    Command::Steer(id, message) => hub().steer(id, message).await,
                }
            })
        });
        self.block_on(viewer::serve(self.feed.clone(), Some(controls), Arc::new(RocUi), Some(self.site.clone()), addr))
            .map_err(|e| format!("serving the viewer on {addr}: {e}"))
    }

    /// Serve a finished run's trace, read-only, on `addr` and return its URL.
    pub fn serve_replay(&'static self, trace: &str, addr: &str) -> Result<String, String> {
        let mut path = PathBuf::from(trace);
        if path.is_dir() {
            path.push("trace.jsonl");
        }
        let feed = Feed::replay(&path).map_err(|e| format!("reading {}: {e}", path.display()))?;
        let from_env = std::env::var("MALACHI_ROC_VIEWER_ADDR").ok().filter(|a| !a.is_empty());
        let addr = from_env.as_deref().unwrap_or(addr);
        self.block_on(viewer::serve(Arc::new(feed), None, Arc::new(RocUi), None, addr))
            .map_err(|e| format!("serving the viewer on {addr}: {e}"))
    }

    /// Mark the orchestration finished and wait for Ctrl-C, so the viewer
    /// stays up (and agents can still be steered) until then.
    pub fn hold(&self) {
        self.end_run();
        let _ = self.block_on(tokio::signal::ctrl_c());
    }

    /// Stop every agent still running, when the Roc program ends.
    pub fn shutdown(&self) {
        let ids: Vec<u64> = self.agents.lock().unwrap().keys().copied().collect();
        for id in ids {
            self.close(id);
        }
        self.end_run();
    }
}
