//! The malachi-roc platform host: memory and effects for Roc programs, and
//! the agents they orchestrate.
//!
//! This file is the ABI layer: it turns Roc values into Rust ones and back,
//! and releases what Roc hands over. The work happens in `agents` (the
//! registry Roc talks to) and `rpc` (the `malachi -mode rpc` backend).

use std::ffi::c_void;
use std::io::{self, Write};
use std::mem::ManuallyDrop;

mod agents;
mod cmd;
mod alloc;
mod roc_platform_abi;
mod rpc;
mod ui;

use agents::{hub, Config, Outcome};
use roc_platform_abi::*;

static mut ROC_HOST: *mut RocHost = core::ptr::null_mut();

fn roc_host_ptr() -> *mut RocHost {
    unsafe {
        if ROC_HOST.is_null() {
            eprintln!("roc host error: RocHost not initialized");
            std::process::exit(1);
        }
        ROC_HOST
    }
}

fn roc_host() -> &'static RocHost {
    unsafe { &*roc_host_ptr() }
}

fn roc_str(s: &str) -> RocStr {
    RocStr::from_str(s, roc_host())
}

/// Copy an owned Roc string out and release it.
fn take_str(s: RocStr) -> String {
    let out = s.as_str().to_string();
    unsafe { s.decref(roc_host()) };
    out
}

/// Copy an owned Roc list of numbers out and release it.
fn take_u64s(list: RocListWith<u64, false>) -> Vec<u64> {
    let out = list.as_slice().to_vec();
    unsafe { list.decref(roc_host()) };
    out
}

// ---- Stdout and Stderr ------------------------------------------------------

#[no_mangle]
pub extern "C" fn roc_stdout_line(message: RocStr) -> HostStdoutLineResult {
    let result = writeln!(io::stdout(), "{}", message.as_str());
    unsafe { message.decref(roc_host()) };
    match result {
        Ok(()) => HostStdoutLineResult { payload: HostStdoutLineResultPayload { ok: [] }, tag: HostStdoutLineResultTag::Ok },
        Err(err) => HostStdoutLineResult {
            payload: HostStdoutLineResultPayload { err: ManuallyDrop::new(roc_str(&err.to_string())) },
            tag: HostStdoutLineResultTag::Err,
        },
    }
}

#[no_mangle]
pub extern "C" fn roc_stderr_line(message: RocStr) -> HostStderrLineResult {
    let result = writeln!(io::stderr(), "{}", message.as_str());
    unsafe { message.decref(roc_host()) };
    match result {
        Ok(()) => HostStderrLineResult { payload: HostStderrLineResultPayload { ok: [] }, tag: HostStderrLineResultTag::Ok },
        Err(err) => HostStderrLineResult {
            payload: HostStderrLineResultPayload { err: ManuallyDrop::new(roc_str(&err.to_string())) },
            tag: HostStderrLineResultTag::Err,
        },
    }
}

// ---- Agents -----------------------------------------------------------------

#[no_mangle]
pub extern "C" fn roc_agent_spawn(args: HostAgentSpawnArgs) -> HostAgentSpawnResult {
    let cfg = Config {
        malachi: args.malachi.as_str().to_string(),
        cwd: args.cwd.as_str().to_string(),
        model: args.model.as_str().to_string(),
        thinking: args.thinking.as_str().to_string(),
        network: args.network,
        session: args.session,
        max_turns: args.max_turns,
        max_tool_calls: args.max_tool_calls,
        max_cost: args.max_cost,
        timeout_s: args.timeout_s,
        role: args.role.as_str().to_string(),
        tools: args.tools.as_slice().iter().map(|s| s.as_str().to_string()).collect(),
        no_mcp: args.no_mcp,
        plan_mode: args.plan_mode,
    };
    unsafe { args.decref(roc_host()) };
    match hub().spawn(cfg) {
        Ok(id) => HostAgentSpawnResult { payload: HostAgentSpawnResultPayload { ok: ManuallyDrop::new(id) }, tag: HostAgentSpawnResultTag::Ok },
        Err(err) => HostAgentSpawnResult {
            payload: HostAgentSpawnResultPayload { err: ManuallyDrop::new(roc_str(&err)) },
            tag: HostAgentSpawnResultTag::Err,
        },
    }
}

#[no_mangle]
pub extern "C" fn roc_agent_prompt(id: u64, message: RocStr, answer: RocStr) -> HostAgentPromptResult {
    let message = take_str(message);
    let answer = take_str(answer);
    match hub().prompt(id, message, answer) {
        Ok(()) => HostAgentPromptResult { payload: HostAgentPromptResultPayload { ok: [] }, tag: HostAgentPromptResultTag::Ok },
        Err(err) => HostAgentPromptResult {
            payload: HostAgentPromptResultPayload { err: ManuallyDrop::new(roc_str(&err)) },
            tag: HostAgentPromptResultTag::Err,
        },
    }
}

#[no_mangle]
pub extern "C" fn roc_agent_answer(id: u64) -> HostAgentAnswerResult {
    match hub().answer(id) {
        Ok(json) => HostAgentAnswerResult { payload: HostAgentAnswerResultPayload { ok: ManuallyDrop::new(roc_str(&json)) }, tag: HostAgentAnswerResultTag::Ok },
        Err(why) => HostAgentAnswerResult {
            payload: HostAgentAnswerResultPayload { err: ManuallyDrop::new(roc_str(&why)) },
            tag: HostAgentAnswerResultTag::Err,
        },
    }
}

#[no_mangle]
pub extern "C" fn roc_agent_usage(id: u64) -> HostAgentUsageResult {
    match hub().usage(id) {
        Ok(u) => HostAgentUsageResult {
            payload: HostAgentUsageResultPayload {
                ok: ManuallyDrop::new(AnonStructC3a9ba158fbe09c2 { cost: u.cost, ms: u.ms(), tokens: u.tokens, turns: u.turns, model: roc_str(&u.model) }),
            },
            tag: HostAgentUsageResultTag::Ok,
        },
        Err(why) => HostAgentUsageResult { payload: HostAgentUsageResultPayload { err: ManuallyDrop::new(roc_str(&why)) }, tag: HostAgentUsageResultTag::Err },
    }
}

#[no_mangle]
pub extern "C" fn roc_agent_wait(id: u64, timeout_ms: u64) -> FailedOrSettledOrTimedOut {
    use FailedOrSettledOrTimedOutPayload as P;
    use FailedOrSettledOrTimedOutTag as T;
    match hub().wait(id, timeout_ms) {
        Some(Outcome::Settled(text)) => FailedOrSettledOrTimedOut { payload: P { settled: ManuallyDrop::new(roc_str(&text)) }, tag: T::Settled },
        Some(Outcome::Failed(err)) => FailedOrSettledOrTimedOut { payload: P { failed: ManuallyDrop::new(roc_str(&err)) }, tag: T::Failed },
        None => FailedOrSettledOrTimedOut { payload: P { timed_out: [] }, tag: T::TimedOut },
    }
}

#[no_mangle]
pub extern "C" fn roc_agent_wait_any(ids: RocListWith<u64, false>, timeout_ms: u64) -> FinishedOrTimedOut {
    let ids = take_u64s(ids);
    match hub().wait_any(&ids, timeout_ms) {
        Some((agent, outcome)) => {
            let (failed, text) = match outcome {
                Outcome::Settled(text) => (false, text),
                Outcome::Failed(err) => (true, err),
            };
            FinishedOrTimedOut {
                payload: FinishedOrTimedOutPayload {
                    finished: ManuallyDrop::new(FinishedOrTimedOutFinished { agent, text: roc_str(&text), failed }),
                },
                tag: FinishedOrTimedOutTag::Finished,
            }
        }
        None => FinishedOrTimedOut { payload: FinishedOrTimedOutPayload { timed_out: [] }, tag: FinishedOrTimedOutTag::TimedOut },
    }
}

#[no_mangle]
pub extern "C" fn roc_agent_next_event(ids: RocListWith<u64, false>, timeout_ms: u64) -> EventOrTimedOut {
    let ids = take_u64s(ids);
    match hub().next_event(&ids, timeout_ms) {
        Some(e) => EventOrTimedOut {
            payload: EventOrTimedOutPayload {
                event: ManuallyDrop::new(EventOrTimedOutEvent {
                    agent: e.agent,
                    detail: roc_str(&e.detail),
                    kind: roc_str(&e.kind),
                    name: roc_str(&e.name),
                    is_error: e.is_error,
                }),
            },
            tag: EventOrTimedOutTag::Event,
        },
        None => EventOrTimedOut { payload: EventOrTimedOutPayload { timed_out: [] }, tag: EventOrTimedOutTag::TimedOut },
    }
}

#[no_mangle]
pub extern "C" fn roc_agent_close(id: u64) {
    hub().close(id);
}

/// What the host knows of malachi's models: asked once in the background,
/// and again a minute after a failed ask.
enum Models {
    Unasked,
    Asking,
    Known(Vec<(String, String)>),
    Failed(std::time::Instant),
}

static MODELS: std::sync::Mutex<Models> = std::sync::Mutex::new(Models::Unasked);

#[no_mangle]
pub extern "C" fn roc_agent_models(malachi: RocStr) -> RocList<AnonStructDcb0fee91e2603d8> {
    let malachi = take_str(malachi);
    let known = {
        let mut state = MODELS.lock().unwrap();
        let ask = match &*state {
            Models::Unasked => true,
            Models::Failed(at) => at.elapsed() > std::time::Duration::from_secs(60),
            _ => false,
        };
        if ask {
            *state = Models::Asking;
            hub().run_in_background(async move {
                let next = match rpc::available_models(&malachi).await {
                    Ok(models) => Models::Known(models),
                    Err(e) => {
                        eprintln!("listing malachi's models: {e}");
                        Models::Failed(std::time::Instant::now())
                    }
                };
                *MODELS.lock().unwrap() = next;
            });
        }
        match &*state {
            Models::Known(models) => models.clone(),
            _ => Vec::new(),
        }
    };
    if known.is_empty() {
        return RocList::empty();
    }
    let list = unsafe { RocList::<AnonStructDcb0fee91e2603d8>::allocate(known.len(), roc_host()) };
    for (i, (provider, id)) in known.iter().enumerate() {
        unsafe { list.elements.add(i).write(AnonStructDcb0fee91e2603d8 { provider: roc_str(provider), id: roc_str(id) }) };
    }
    list
}

#[no_mangle]
pub extern "C" fn roc_agent_steer(id: u64, message: RocStr) -> HostAgentSteerResult {
    let message = take_str(message);
    match hub().block_on(hub().steer(id, message)) {
        Ok(()) => HostAgentSteerResult { payload: HostAgentSteerResultPayload { ok: [] }, tag: HostAgentSteerResultTag::Ok },
        Err(err) => HostAgentSteerResult {
            payload: HostAgentSteerResultPayload { err: ManuallyDrop::new(roc_str(&err)) },
            tag: HostAgentSteerResultTag::Err,
        },
    }
}

#[no_mangle]
pub extern "C" fn roc_agent_abort(id: u64) -> HostAgentAbortResult {
    match hub().block_on(hub().abort(id)) {
        Ok(()) => HostAgentAbortResult { payload: HostAgentAbortResultPayload { ok: [] }, tag: HostAgentAbortResultTag::Ok },
        Err(err) => HostAgentAbortResult {
            payload: HostAgentAbortResultPayload { err: ManuallyDrop::new(roc_str(&err)) },
            tag: HostAgentAbortResultTag::Err,
        },
    }
}

// ---- Commands and the clock -------------------------------------------------

/// The `cmd::Spec` in a hosted function's arguments, which it consumes
/// (`cmd_run!`'s and `cmd_start!`'s are the same record, as two types).
macro_rules! cmd_spec {
    ($args:ident) => {{
        let spec = cmd::Spec {
            program: $args.program.as_str().to_string(),
            args: $args.args.as_slice().iter().map(|s| s.as_str().to_string()).collect(),
            cwd: $args.cwd.as_str().to_string(),
            timeout: std::time::Duration::from_secs($args.timeout_s),
            sandbox: $args.sandbox,
            readable: $args.readable.as_slice().iter().map(|s| s.as_str().to_string()).collect(),
            network: $args.network,
        };
        unsafe { $args.decref(roc_host()) };
        spec
    }};
}

#[no_mangle]
pub extern "C" fn roc_cmd_run(args: HostCmdRunArgs) -> ExitedOrFailedOrTimedOut {
    let spec = cmd_spec!(args);
    match hub().block_on(cmd::run(spec)) {
        cmd::Outcome::Exited { code, stdout, stderr } => ExitedOrFailedOrTimedOut {
            payload: ExitedOrFailedOrTimedOutPayload {
                exited: ManuallyDrop::new(AnonStructEd630ae9e00a1683 { code, stdout: roc_str(&stdout), stderr: roc_str(&stderr) }),
            },
            tag: ExitedOrFailedOrTimedOutTag::Exited,
        },
        cmd::Outcome::TimedOut => ExitedOrFailedOrTimedOut { payload: ExitedOrFailedOrTimedOutPayload { timed_out: [] }, tag: ExitedOrFailedOrTimedOutTag::TimedOut },
        cmd::Outcome::Failed(msg) => ExitedOrFailedOrTimedOut {
            payload: ExitedOrFailedOrTimedOutPayload { failed: ManuallyDrop::new(roc_str(&msg)) },
            tag: ExitedOrFailedOrTimedOutTag::Failed,
        },
    }
}

#[no_mangle]
pub extern "C" fn roc_cmd_start(args: HostCmdStartArgs) -> u64 {
    let spec = cmd_spec!(args);
    hub().block_on(async { cmd::start(spec) })
}

#[no_mangle]
pub extern "C" fn roc_cmd_wait(id: u64, timeout_ms: u64) -> ExitedOrFailedOrRunningOrTimedOut {
    use ExitedOrFailedOrRunningOrTimedOutPayload as P;
    use ExitedOrFailedOrRunningOrTimedOutTag as T;
    let (payload, tag) = match hub().block_on(cmd::wait(id, std::time::Duration::from_millis(timeout_ms))) {
        Some(cmd::Outcome::Exited { code, stdout, stderr }) => {
            let out = AnonStructEd630ae9e00a1683 { code, stdout: roc_str(&stdout), stderr: roc_str(&stderr) };
            (P { exited: ManuallyDrop::new(out) }, T::Exited)
        }
        Some(cmd::Outcome::TimedOut) => (P { timed_out: [] }, T::TimedOut),
        Some(cmd::Outcome::Failed(msg)) => (P { failed: ManuallyDrop::new(roc_str(&msg)) }, T::Failed),
        None => (P { running: [] }, T::Running),
    };
    ExitedOrFailedOrRunningOrTimedOut { payload, tag }
}

#[no_mangle]
pub extern "C" fn roc_cmd_cancel(id: u64) {
    cmd::cancel(id);
}

#[no_mangle]
pub extern "C" fn roc_clock_now_ms() -> u64 {
    viewer::now_ms()
}

#[no_mangle]
pub extern "C" fn roc_clock_sleep_ms(ms: u64) {
    std::thread::sleep(std::time::Duration::from_millis(ms));
}

// ---- Files ------------------------------------------------------------------

#[no_mangle]
pub extern "C" fn roc_file_read(path: RocStr) -> FailedOrMissingOrRead {
    let path = take_str(path);
    match std::fs::read_to_string(&path) {
        Ok(text) => FailedOrMissingOrRead {
            payload: FailedOrMissingOrReadPayload { read: ManuallyDrop::new(roc_str(&text)) },
            tag: FailedOrMissingOrReadTag::Read,
        },
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            FailedOrMissingOrRead { payload: FailedOrMissingOrReadPayload { missing: [] }, tag: FailedOrMissingOrReadTag::Missing }
        }
        Err(e) => FailedOrMissingOrRead {
            payload: FailedOrMissingOrReadPayload { failed: ManuallyDrop::new(roc_str(&format!("reading {path}: {e}"))) },
            tag: FailedOrMissingOrReadTag::Failed,
        },
    }
}

#[no_mangle]
pub extern "C" fn roc_file_write(path: RocStr, text: RocStr, append: bool) -> HostAgentAbortResult {
    let path = take_str(path);
    let result = write_file(&path, text.as_str(), append);
    unsafe { text.decref(roc_host()) };
    match result {
        Ok(()) => HostAgentAbortResult { payload: HostAgentAbortResultPayload { ok: [] }, tag: HostAgentAbortResultTag::Ok },
        Err(e) => HostAgentAbortResult {
            payload: HostAgentAbortResultPayload { err: ManuallyDrop::new(roc_str(&format!("writing {path}: {e}"))) },
            tag: HostAgentAbortResultTag::Err,
        },
    }
}

#[no_mangle]
pub extern "C" fn roc_file_append_at(path: RocStr, at: u64, text: RocStr) -> AppendedOrFailedOrMoved {
    let path = take_str(path);
    let result = append_at(&path, at, text.as_str());
    unsafe { text.decref(roc_host()) };
    let (payload, tag) = match result {
        Ok(Ok(len)) => (AppendedOrFailedOrMovedPayload { appended: ManuallyDrop::new(len) }, AppendedOrFailedOrMovedTag::Appended),
        Ok(Err(len)) => (AppendedOrFailedOrMovedPayload { moved: ManuallyDrop::new(len) }, AppendedOrFailedOrMovedTag::Moved),
        Err(e) => (
            AppendedOrFailedOrMovedPayload { failed: ManuallyDrop::new(roc_str(&format!("appending to {path}: {e}"))) },
            AppendedOrFailedOrMovedTag::Failed,
        ),
    };
    AppendedOrFailedOrMoved { payload, tag }
}

/// Append `text` if the file is `at` bytes long, under an exclusive lock
/// (released when the file closes): `Ok(Ok(new length))`, or
/// `Ok(Err(length))` when it is not that long.
fn append_at(path: &str, at: u64, text: &str) -> io::Result<Result<u64, u64>> {
    if let Some(dir) = std::path::Path::new(path).parent().filter(|d| !d.as_os_str().is_empty()) {
        std::fs::create_dir_all(dir)?;
    }
    let mut file = std::fs::OpenOptions::new().create(true).append(true).open(path)?;
    file.lock()?;
    let len = file.metadata()?.len();
    if len != at {
        return Ok(Err(len));
    }
    file.write_all(text.as_bytes())?;
    file.sync_data()?;
    Ok(Ok(len + text.len() as u64))
}

/// Write or append, creating directories, and sync before returning: an
/// append that returned is on disk.
fn write_file(path: &str, text: &str, append: bool) -> io::Result<()> {
    if let Some(dir) = std::path::Path::new(path).parent().filter(|d| !d.as_os_str().is_empty()) {
        std::fs::create_dir_all(dir)?;
    }
    let mut file = std::fs::OpenOptions::new().create(true).write(true).append(append).truncate(!append).open(path)?;
    file.write_all(text.as_bytes())?;
    file.sync_data()
}

// ---- Viewer -----------------------------------------------------------------

#[no_mangle]
pub extern "C" fn roc_viewer_serve(addr: RocStr) -> HostViewerServeResult {
    let addr = take_str(addr);
    match hub().serve_viewer(&addr) {
        Ok(url) => HostViewerServeResult { payload: HostViewerServeResultPayload { ok: ManuallyDrop::new(roc_str(&url)) }, tag: HostViewerServeResultTag::Ok },
        Err(err) => HostViewerServeResult {
            payload: HostViewerServeResultPayload { err: ManuallyDrop::new(roc_str(&err)) },
            tag: HostViewerServeResultTag::Err,
        },
    }
}

#[no_mangle]
pub extern "C" fn roc_viewer_replay(trace: RocStr, addr: RocStr) -> HostViewerServeResult {
    let trace = take_str(trace);
    let addr = take_str(addr);
    match hub().serve_replay(&trace, &addr) {
        Ok(url) => HostViewerServeResult { payload: HostViewerServeResultPayload { ok: ManuallyDrop::new(roc_str(&url)) }, tag: HostViewerServeResultTag::Ok },
        Err(err) => HostViewerServeResult {
            payload: HostViewerServeResultPayload { err: ManuallyDrop::new(roc_str(&err)) },
            tag: HostViewerServeResultTag::Err,
        },
    }
}

#[no_mangle]
pub extern "C" fn roc_viewer_publish(path: RocStr, title: RocStr, body: RocStr) {
    let (path, title, body) = (take_str(path), take_str(title), take_str(body));
    hub().site().publish(&path, &title, &body);
}

#[no_mangle]
pub extern "C" fn roc_viewer_actions() -> RocList<AnonStruct5696aa4fc7e8b36> {
    let actions = hub().site().take_actions();
    if actions.is_empty() {
        return RocList::empty();
    }
    let list = unsafe { RocList::<AnonStruct5696aa4fc7e8b36>::allocate(actions.len(), roc_host()) };
    for (i, a) in actions.iter().enumerate() {
        unsafe { list.elements.add(i).write(AnonStruct5696aa4fc7e8b36 { action: roc_str(&a.action), signals: roc_str(&a.signals) }) };
    }
    list
}

#[no_mangle]
pub extern "C" fn roc_viewer_go(tab: RocStr, path: RocStr) {
    let tab = take_str(tab);
    let path = take_str(path);
    hub().site().go(&tab, &path);
}

#[no_mangle]
pub extern "C" fn roc_viewer_toast(message: RocStr, is_error: bool) {
    let message = take_str(message);
    hub().site().toast(&message, is_error);
}

#[no_mangle]
pub extern "C" fn roc_viewer_markdown(text: RocStr) -> RocStr {
    let text = take_str(text);
    roc_str(&viewer::markdown(&text))
}

#[no_mangle]
pub extern "C" fn roc_viewer_hold() {
    hub().hold();
}

// ---- Memory and the runtime hooks -------------------------------------------

#[no_mangle]
pub extern "C" fn roc_alloc(length: usize, alignment: usize) -> std::ptr::NonNull<c_void> {
    alloc::alloc(roc_host_ptr(), length, alignment)
}

#[no_mangle]
pub extern "C" fn roc_dealloc(ptr: *mut c_void, alignment: usize) {
    alloc::dealloc(ptr, alignment);
}

extern "C" fn host_dealloc(_roc_host: *mut RocHost, ptr: *mut c_void, alignment: usize) {
    alloc::dealloc(ptr, alignment);
}

#[no_mangle]
pub extern "C" fn roc_realloc(ptr: *mut c_void, new_length: usize, alignment: usize) -> std::ptr::NonNull<c_void> {
    alloc::realloc(roc_host_ptr(), ptr, new_length, alignment)
}

#[no_mangle]
pub extern "C" fn roc_dbg(bytes: *const u8, len: usize) {
    DefaultHandlers::roc_dbg(roc_host_ptr(), bytes, len);
}

#[no_mangle]
pub extern "C" fn roc_expect_failed(bytes: *const u8, len: usize) {
    DefaultHandlers::roc_expect_failed(roc_host_ptr(), bytes, len);
}

#[no_mangle]
pub extern "C" fn roc_crashed(bytes: *const u8, len: usize) {
    hub().shutdown();
    DefaultHandlers::roc_crashed(roc_host_ptr(), bytes, len);
}

fn build_args_list(args: &[String], roc_host: &RocHost) -> RocList<RocStr> {
    if args.is_empty() {
        return RocList::empty();
    }
    let list = unsafe { RocList::<RocStr>::allocate(args.len(), roc_host) };
    for (i, arg) in args.iter().enumerate() {
        unsafe { list.elements.add(i).write(RocStr::from_str(arg, roc_host)) };
    }
    list
}

/// The process entry point. Arguments come from `argc`/`argv`, not
/// `std::env::args()`, which musl leaves empty in a static binary.
#[cfg_attr(not(test), no_mangle)]
pub extern "C" fn main(argc: i32, argv: *const *const std::ffi::c_char) -> i32 {
    let args = (0..argc.max(0) as usize)
        .map(|i| {
            let arg = unsafe { *argv.add(i) };
            if arg.is_null() {
                String::new()
            } else {
                unsafe { std::ffi::CStr::from_ptr(arg) }.to_string_lossy().into_owned()
            }
        })
        .collect::<Vec<_>>();

    let roc_host: &'static mut RocHost = Box::leak(Box::new(RocHost {
        roc_alloc: alloc::alloc,
        roc_dealloc: host_dealloc,
        roc_realloc: alloc::realloc,
        ..make_roc_host(core::ptr::null_mut())
    }));
    unsafe { ROC_HOST = roc_host };
    hub().begin_run(&args);

    let code = unsafe { roc_main(build_args_list(&args, roc_host)) };
    hub().shutdown();
    let _ = io::stdout().flush();
    code
}
