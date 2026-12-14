//! The viewer's HTTP side: the page, its assets, the live feed (server-sent
//! events in Datastar's format) and the controls. The HTML comes from a
//! [`Ui`]; this only carries it.

use std::convert::Infallible;
use std::sync::Arc;

use axum::extract::{Path, Query, State};
use axum::http::header;
use axum::response::sse::{Event as SseEvent, KeepAlive, Sse};
use axum::http::StatusCode;
use axum::response::{Html, IntoResponse, Response};
use axum::routing::{get, post};
use axum::Router;
use datastar::axum::ReadSignals;
use datastar::prelude::{ElementPatchMode, ExecuteScript, PatchElements, PatchSignals};
use tokio::sync::{broadcast, mpsc};
use tokio_stream::wrappers::ReceiverStream;

use crate::site::{Action, Change, Site};
use crate::{Command, Controls, Feed, Patch, PatchMode, Ui};

const DATASTAR_JS: &str = include_str!("../assets/datastar.js");
const STYLE_CSS: &str = include_str!("../assets/style.css");
const SITE_CSS: &str = include_str!("../assets/site.css");
/// OverType (MIT; see the file's header) and legion's glue for it: Markdown
/// editors over the app pages' `textarea.md` boxes.
const OVERTYPE_JS: &str = include_str!("../assets/overtype.min.js");
const EDITOR_JS: &str = include_str!("../assets/editor.js");
const GRAPH_JS: &str = include_str!("../assets/graph.js");
const GRAPHVIZ_JS: &str = include_str!("../assets/graphviz.js");

#[derive(Clone)]
struct App {
    feed: Arc<Feed>,
    controls: Option<Controls>,
    ui: Arc<dyn Ui>,
    site: Option<Arc<Site>>,
}

/// Serve the viewer for `feed` on `addr` (such as `127.0.0.1:7777`; port 0
/// picks a free one) and return its URL. Must be called within a tokio
/// runtime; the server runs as a task on it.
///
/// With a `site`, the pages the app publishes there are served too: its
/// page at `/` takes the place of the agent viewer, which is always at
/// `/agents`.
pub async fn serve(
    feed: Arc<Feed>,
    controls: Option<Controls>,
    ui: Arc<dyn Ui>,
    site: Option<Arc<Site>>,
    addr: &str,
) -> std::io::Result<String> {
    let listener = tokio::net::TcpListener::bind(addr).await?;
    let url = format!("http://{}/", listener.local_addr()?);
    let app = Router::new()
        .route("/", get(home))
        .route("/agents", get(page))
        .route("/page-feed", get(page_feed))
        .route("/act/{*action}", post(act))
        .fallback(get(site_page))
        .route("/datastar.js", get(|| async { ([(header::CONTENT_TYPE, "text/javascript")], DATASTAR_JS) }))
        .route("/style.css", get(|| async { ([(header::CONTENT_TYPE, "text/css")], STYLE_CSS) }))
        .route("/site.css", get(|| async { ([(header::CONTENT_TYPE, "text/css")], SITE_CSS) }))
        .route("/overtype.js", get(|| async { ([(header::CONTENT_TYPE, "text/javascript")], OVERTYPE_JS) }))
        .route("/editor.js", get(|| async { ([(header::CONTENT_TYPE, "text/javascript")], EDITOR_JS) }))
        .route("/graph.js", get(|| async { ([(header::CONTENT_TYPE, "text/javascript")], GRAPH_JS) }))
        .route("/graphviz.js", get(|| async { ([(header::CONTENT_TYPE, "text/javascript"), (header::CACHE_CONTROL, "max-age=86400")], GRAPHVIZ_JS) }))
        .route("/feed", get(feed_stream))
        .route("/agents/{id}/abort", post(abort))
        .route("/agents/{id}/steer", post(steer))
        .with_state(App { feed, controls, ui, site });
    tokio::spawn(async move {
        if let Err(e) = axum::serve(listener, app).await {
            eprintln!("malachi-roc viewer stopped: {e}");
        }
    });
    Ok(url)
}

async fn page(State(app): State<App>, Query(q): Query<AgentsQuery>) -> Html<String> {
    let (history, _) = app.feed.subscribe();
    let ui = app.ui.clone();
    let live = app.feed.is_live();
    let html = tokio::task::spawn_blocking(move || ui.page(live, &history)).await.unwrap_or_default();
    // With pages of the app's beside it, a way back to them.
    match &app.site {
        Some(site) if site.page("/").is_some() => Html(with_nav(html, q.back.as_deref())),
        _ => Html(html),
    }
}

/// The app's page at `/`, or else the agent viewer.
async fn home(state: State<App>) -> Response {
    match state.site.as_ref().and_then(|s| s.page("/")) {
        Some(p) => Html(site_shell("/", &p.title, &p.body)).into_response(),
        None => page(state, Query(AgentsQuery::default())).await.into_response(),
    }
}

async fn site_page(State(app): State<App>, uri: axum::http::Uri) -> Response {
    let path = uri.path();
    match app.site.as_ref().and_then(|s| s.page(path)) {
        Some(p) => Html(site_shell(path, &p.title, &p.body)).into_response(),
        None => (StatusCode::NOT_FOUND, "no such page").into_response(),
    }
}

/// A published page: its body, kept up to date over `/page-feed`.
fn site_shell(path: &str, title: &str, body: &str) -> String {
    format!(
        "<!doctype html><html lang='en'><head><meta charset='utf-8'><meta name='viewport' content='width=device-width, initial-scale=1'>\
         <title>{}</title><link rel='stylesheet' href='/site.css'><script type='module' src='/datastar.js'></script>\
         <script src='/overtype.js' defer></script><script src='/editor.js' defer></script><script type='module' src='/graph.js'></script></head>\
         <body data-signals:tab=\"'{tab}'\" data-init=\"@get('/page-feed?path={}&tab={tab}', {{openWhenHidden: true}})\">{body}<div id='toast'></div></body></html>",
        escape(title),
        encode(path),
        tab = new_tab(),
    )
}

/// The agent viewer's page with a link to the app's pages at its top.
/// `back`: the app's page that sent people here (`?back=/items/3`), to
/// return to; else its front page.
fn with_nav(html: String, back: Option<&str>) -> String {
    let back = back.filter(|b| b.starts_with('/') && !b.starts_with("//")).unwrap_or("/");
    let nav = format!(
        "<nav class='site-nav'><a href='{}'>← Back</a><span class='here'>Live agents</span>\
         <span class='about'>Every agent this run started, as it works: its prompts, tool calls and replies. Steer one, or stop it.</span></nav>",
        escape(back)
    );
    match html.find("<body").and_then(|at| html[at..].find('>').map(|end| at + end + 1)) {
        Some(at) => format!("{}{nav}{}", &html[..at], &html[at..]),
        None => html,
    }
}

fn escape(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('\'', "&#39;").replace('"', "&quot;")
}

/// A path as a URL query value.
fn encode(s: &str) -> String {
    s.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'/' | b'-' | b'_' | b'.' => (b as char).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect()
}

#[derive(serde::Deserialize)]
struct PageQuery {
    path: String,
    /// The tab's id, for sending it elsewhere ([`Change::Go`]).
    #[serde(default)]
    tab: String,
}

/// A new id for a browser tab: each page load gets one.
fn new_tab() -> String {
    use std::sync::atomic::{AtomicU64, Ordering};
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos() as u64).unwrap_or(0);
    format!("t{:x}{:x}", nanos, NEXT.fetch_add(1, Ordering::Relaxed))
}

#[derive(serde::Deserialize, Default)]
struct AgentsQuery {
    back: Option<String>,
}

/// A published page's stream: its body now, then again whenever the app
/// publishes a different one, and the app's messages.
async fn page_feed(State(app): State<App>, Query(q): Query<PageQuery>) -> impl IntoResponse {
    let (tx, rx) = mpsc::channel::<Result<SseEvent, Infallible>>(64);
    tokio::spawn(async move {
        let Some(site) = app.site.clone() else { return };
        let mut changes = site.subscribe();
        let send_body = |tx: Tx, site: Arc<Site>, path: String| async move {
            match site.page(&path) {
                Some(p) => tx.send(Ok(PatchElements::new(p.body).into())).await.is_ok(),
                None => true,
            }
        };
        if !send_body(tx.clone(), site.clone(), q.path.clone()).await {
            return;
        }
        loop {
            let ok = match changes.recv().await {
                Ok(Change::Page(p)) if p == q.path => send_body(tx.clone(), site.clone(), q.path.clone()).await,
                Ok(Change::Page(_)) => true,
                Ok(Change::Toast(message, is_error)) => tx.send(Ok(toast(&app, message, is_error).await)).await.is_ok(),
                Ok(Change::Go(tab, path)) if tab == q.tab => {
                    let to = serde_json::to_string(&path).unwrap_or_default();
                    tx.send(Ok(ExecuteScript::new(format!("window.location.assign({to})")).into())).await.is_ok()
                }
                Ok(Change::Go(..)) => true,
                Err(broadcast::error::RecvError::Lagged(_)) => send_body(tx.clone(), site.clone(), q.path.clone()).await,
                Err(broadcast::error::RecvError::Closed) => return,
            };
            if !ok {
                return;
            }
        }
    });
    Sse::new(ReceiverStream::new(rx)).keep_alive(KeepAlive::default())
}

/// Something a person did on a published page, for the app to collect.
async fn act(
    State(app): State<App>,
    Path(action): Path<String>,
    ReadSignals(signals): ReadSignals<serde_json::Value>,
) -> impl IntoResponse {
    let reply = match &app.site {
        Some(site) => {
            site.push_action(Action { action, signals: signals.to_string() });
            None
        }
        None => Some(toast(&app, "This viewer has no pages to act on.".into(), true).await),
    };
    Sse::new(tokio_stream::iter(reply.into_iter().map(Ok::<_, Infallible>)))
}

type Tx = mpsc::Sender<Result<SseEvent, Infallible>>;

/// The page's one long-lived stream: the whole run first, then the patches
/// each new event makes.
async fn feed_stream(State(app): State<App>) -> impl IntoResponse {
    let (tx, rx) = mpsc::channel::<Result<SseEvent, Infallible>>(256);
    tokio::spawn(async move {
        let live = app.feed.is_live();
        let (history, mut events) = app.feed.subscribe();
        // The UI's calls are synchronous (and may wait for each other), so
        // they run off the async workers.
        let ui = app.ui.clone();
        let Ok((mut view, patches)) = tokio::task::spawn_blocking(move || {
            let mut view = ui.view(live, &history);
            let patches = view.whole();
            (view, patches)
        })
        .await
        else {
            return;
        };
        if !send(&tx, patches).await {
            return;
        }
        loop {
            let event = match events.recv().await {
                Ok(event) => event,
                // Fell behind: start over from everything so far.
                Err(broadcast::error::RecvError::Lagged(_)) => {
                    let (history, rx) = app.feed.subscribe();
                    events = rx;
                    let ui = app.ui.clone();
                    let Ok((v, patches)) = tokio::task::spawn_blocking(move || {
                        let mut view = ui.view(live, &history);
                        let patches = view.whole();
                        (view, patches)
                    })
                    .await
                    else {
                        return;
                    };
                    view = v;
                    if !send(&tx, patches).await {
                        return;
                    }
                    continue;
                }
                Err(broadcast::error::RecvError::Closed) => return,
            };
            let Ok((v, patches)) = tokio::task::spawn_blocking(move || {
                let patches = view.apply(&event);
                (view, patches)
            })
            .await
            else {
                return;
            };
            view = v;
            if !send(&tx, patches).await {
                return;
            }
        }
    });
    Sse::new(ReceiverStream::new(rx)).keep_alive(KeepAlive::default())
}

/// Send patches; false once the page has gone.
async fn send(tx: &Tx, patches: Vec<Patch>) -> bool {
    for patch in patches {
        if tx.send(Ok(to_sse(patch))).await.is_err() {
            return false;
        }
    }
    true
}

fn to_sse(patch: Patch) -> SseEvent {
    match patch.mode {
        PatchMode::Outer => PatchElements::new(patch.html).into(),
        PatchMode::Append => PatchElements::new(patch.html).selector(patch.selector).mode(ElementPatchMode::Append).into(),
    }
}

async fn toast(app: &App, message: String, is_error: bool) -> SseEvent {
    let ui = app.ui.clone();
    let html = tokio::task::spawn_blocking(move || ui.toast(&message, is_error)).await.unwrap_or_default();
    PatchElements::new(html).into()
}

async fn run_command(app: &App, command: Command) -> Result<(), String> {
    match &app.controls {
        Some(controls) => controls(command).await,
        None => Err("This is a replay: there's nothing to control.".into()),
    }
}

async fn abort(State(app): State<App>, Path(id): Path<u64>) -> impl IntoResponse {
    let reply = match run_command(&app, Command::Abort(id)).await {
        Ok(()) => toast(&app, format!("Asked agent {id} to stop."), false).await,
        Err(e) => toast(&app, e, true).await,
    };
    Sse::new(tokio_stream::iter([Ok::<_, Infallible>(reply)]))
}

async fn steer(
    State(app): State<App>,
    Path(id): Path<u64>,
    ReadSignals(signals): ReadSignals<serde_json::Value>,
) -> impl IntoResponse {
    let key = format!("steer{id}");
    let message = signals[&key].as_str().unwrap_or("").trim().to_string();
    let mut out = Vec::new();
    if message.is_empty() {
        out.push(toast(&app, "Type a message to steer with.".into(), true).await);
    } else {
        match run_command(&app, Command::Steer(id, message)).await {
            Ok(()) => {
                out.push(PatchSignals::new(format!(r#"{{"{key}": ""}}"#)).into());
                out.push(toast(&app, format!("Steered agent {id}."), false).await);
            }
            Err(e) => out.push(toast(&app, e, true).await),
        }
    }
    Sse::new(tokio_stream::iter(out.into_iter().map(Ok::<_, Infallible>)))
}
