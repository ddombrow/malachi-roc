//! Run traces and the viewer's transport for malachi-roc.
//!
//! A run is a list of [`Event`]s: what each agent did, and what the
//! orchestrating program did with them. A [`Feed`] keeps a run's events,
//! appends them to `trace.jsonl` as they happen, and hands them to anyone
//! watching. [`serve`] puts a feed on a web page with Datastar: the page opens
//! one server-sent-event stream and the server sends element patches as
//! events arrive. What the page looks like is up to a [`Ui`]: the platform's
//! is written in Roc (`platform/Ui.roc`); this crate only moves its HTML.

use std::fs::File;
use std::future::Future;
use std::io::{self, BufRead, BufReader, BufWriter, Write};
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::{Arc, Mutex};

use serde::{Deserialize, Serialize};
use tokio::sync::broadcast;

mod server;
mod site;

pub use server::serve;
pub use site::{Action, Site};

/// One thing that happened in a run: one line of `trace.jsonl`.
///
/// `agent` 0 is the run itself (`run_start`, `run_end`). Agent kinds:
/// `spawned` (name: cwd, detail: model), `prompted`, `steered`, `aborted`,
/// `run_start`, `tool_start`, `tool_end`, `reply`, `usage` (tokens, cost; name:
/// model), `settled`, `failed`, `exited`, `closed`.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Event {
    /// Milliseconds since the Unix epoch.
    pub t_ms: u64,
    pub agent: u64,
    pub kind: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub name: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub detail: String,
    #[serde(default, skip_serializing_if = "is_false")]
    pub is_error: bool,
    #[serde(default, skip_serializing_if = "is_zero")]
    pub tokens: u64,
    #[serde(default, skip_serializing_if = "is_zero_f64")]
    pub cost: f64,
}

fn is_false(b: &bool) -> bool {
    !*b
}
fn is_zero(n: &u64) -> bool {
    *n == 0
}
fn is_zero_f64(n: &f64) -> bool {
    *n == 0.0
}

impl Event {
    pub fn now(agent: u64, kind: &str) -> Event {
        Event { t_ms: now_ms(), agent, kind: kind.to_string(), ..Event::default() }
    }
    pub fn name(mut self, name: impl Into<String>) -> Event {
        self.name = name.into();
        self
    }
    pub fn detail(mut self, detail: impl Into<String>) -> Event {
        self.detail = detail.into();
        self
    }
    pub fn error(mut self, is_error: bool) -> Event {
        self.is_error = is_error;
        self
    }
}

pub fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// A run's events: kept in memory, written to a trace, and broadcast live.
pub struct Feed {
    inner: Mutex<FeedInner>,
    live: broadcast::Sender<Event>,
    live_run: bool,
}

struct FeedInner {
    history: Vec<Event>,
    trace: Trace,
}

/// The trace file is created with the first agent event, so a program that
/// never starts an agent (a replay, say) leaves no run directory behind.
enum Trace {
    Off,
    Pending(PathBuf),
    Open(BufWriter<File>),
}

impl Feed {
    /// A feed for a run in progress, writing to `trace` (from the first
    /// agent event on) if given.
    pub fn new(trace: Option<&Path>) -> Feed {
        let trace = match trace {
            Some(path) => Trace::Pending(path.to_path_buf()),
            None => Trace::Off,
        };
        Feed {
            inner: Mutex::new(FeedInner { history: Vec::new(), trace }),
            live: broadcast::channel(4096).0,
            live_run: true,
        }
    }

    /// A finished run, read back from its trace.
    pub fn replay(path: &Path) -> io::Result<Feed> {
        let mut history = Vec::new();
        for (n, line) in BufReader::new(File::open(path)?).lines().enumerate() {
            let line = line?;
            if line.trim().is_empty() {
                continue;
            }
            let event = serde_json::from_str(&line)
                .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, format!("line {}: {e}", n + 1)))?;
            history.push(event);
        }
        Ok(Feed {
            inner: Mutex::new(FeedInner { history, trace: Trace::Off }),
            live: broadcast::channel(1).0,
            live_run: false,
        })
    }

    /// Whether this is a run in progress (not a replay).
    pub fn is_live(&self) -> bool {
        self.live_run
    }

    /// Record an event.
    pub fn push(&self, event: Event) {
        let mut inner = self.inner.lock().unwrap();
        inner.history.push(event.clone());
        if event.agent != 0 {
            if let Trace::Pending(path) = &inner.trace {
                inner.trace = match open_trace(path, &inner.history[..inner.history.len() - 1]) {
                    Ok(file) => Trace::Open(file),
                    Err(e) => {
                        eprintln!("malachi-roc: can't write a trace to {} ({e}); continuing without one", path.display());
                        Trace::Off
                    }
                };
            }
        }
        if let Trace::Open(trace) = &mut inner.trace {
            // A trace that can't be written isn't worth stopping the run for.
            if write_event(trace, &event).is_err() {
                eprintln!("malachi-roc: can't write the trace any more; continuing without it");
                inner.trace = Trace::Off;
            }
        }
        // Sent under the lock, so a subscriber's snapshot and its stream
        // neither overlap nor leave a gap.
        let _ = self.live.send(event);
    }

    /// Everything so far, and a receiver for what comes next.
    pub fn subscribe(&self) -> (Vec<Event>, broadcast::Receiver<Event>) {
        let inner = self.inner.lock().unwrap();
        (inner.history.clone(), self.live.subscribe())
    }
}

fn open_trace(path: &Path, earlier: &[Event]) -> io::Result<BufWriter<File>> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let mut file = BufWriter::new(File::create(path)?);
    for event in earlier {
        write_event(&mut file, event)?;
    }
    Ok(file)
}

fn write_event(file: &mut BufWriter<File>, event: &Event) -> io::Result<()> {
    serde_json::to_writer(&mut *file, event)?;
    file.write_all(b"\n")?;
    file.flush()
}

/// A change to the page, as a Datastar element patch.
pub struct Patch {
    /// For [`PatchMode::Append`]: where to add `html`.
    pub selector: String,
    pub mode: PatchMode,
    pub html: String,
}

pub enum PatchMode {
    /// Replace the element whose id matches `html`'s outermost element.
    Outer,
    /// Add `html` at the end of the element `selector` picks.
    Append,
}

/// What the page looks like. One [`UiView`] per open page follows the run.
pub trait Ui: Send + Sync {
    /// The whole page, for a run with these events so far.
    fn page(&self, live: bool, history: &[Event]) -> String;
    /// A view of the run that has taken in these events.
    fn view(&self, live: bool, history: &[Event]) -> Box<dyn UiView>;
    /// A short message for the `#toast` element.
    fn toast(&self, message: &str, is_error: bool) -> String;
}

pub trait UiView: Send {
    /// Patches that draw the whole run.
    fn whole(&mut self) -> Vec<Patch>;
    /// Take in an event; patches for what it changed.
    fn apply(&mut self, event: &Event) -> Vec<Patch>;
}

/// A reply's Markdown as HTML. Raw HTML in it is shown as text, not run.
pub fn markdown(text: &str) -> String {
    use pulldown_cmark::{html, Event as Md, Options, Parser};
    let parser = Parser::new_ext(text, Options::ENABLE_TABLES | Options::ENABLE_STRIKETHROUGH).map(|event| match event {
        Md::Html(raw) | Md::InlineHtml(raw) => Md::Text(raw),
        other => other,
    });
    let mut out = String::new();
    html::push_html(&mut out, parser);
    out
}

/// What the page can ask a live run to do.
pub enum Command {
    Abort(u64),
    Steer(u64, String),
}

/// The live run's answer to a [`Command`]; `None` for a replay.
pub type Controls =
    Arc<dyn Fn(Command) -> Pin<Box<dyn Future<Output = Result<(), String>> + Send>> + Send + Sync>;
