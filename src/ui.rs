//! The viewer's [`Ui`], backed by `platform/Ui.roc`.
//!
//! These Roc functions run on the viewer's threads while the app's `main!`
//! runs Roc on its own. That is sound because nothing Roc owns is shared
//! between them: each page's state lives in its own Box that only its
//! connection touches, every argument is built fresh here, and literals in
//! Roc's code are static data whose counts are never written. One lock keeps
//! the viewer's calls one at a time all the same; they're fast.

use std::sync::Mutex;

use viewer::{Event, Patch, PatchMode, Ui, UiView};

use crate::roc_platform_abi::{
    roc_ui_apply, roc_ui_drop, roc_ui_new, roc_ui_page, roc_ui_toast, roc_ui_whole, AnonStruct70d22d7d9b6ca56aRelease,
    RocList, UiApplyForHost as Applied, UiApplyForHostArg1 as RocEvent, UiApplyForHostState as RocState,
};
use crate::{roc_host, roc_str, take_str};

static LOCK: Mutex<()> = Mutex::new(());

pub struct RocUi;

impl Ui for RocUi {
    fn page(&self, live: bool, history: &[Event]) -> String {
        let _guard = LOCK.lock().unwrap();
        let state = unsafe { roc_ui_new(live, events_list(history)) };
        take_str(unsafe { roc_ui_page(state) })
    }

    fn view(&self, live: bool, history: &[Event]) -> Box<dyn UiView> {
        let _guard = LOCK.lock().unwrap();
        Box::new(RocView { state: unsafe { roc_ui_new(live, events_list(history)) } })
    }

    fn toast(&self, message: &str, is_error: bool) -> String {
        let _guard = LOCK.lock().unwrap();
        take_str(unsafe { roc_ui_toast(roc_str(message), is_error) })
    }
}

/// One page's view: the Roc state it has folded the run into.
struct RocView {
    state: *mut RocState,
}

// The Box is only ever used by the connection that owns this view.
unsafe impl Send for RocView {}

impl UiView for RocView {
    fn whole(&mut self) -> Vec<Patch> {
        let _guard = LOCK.lock().unwrap();
        let applied = unsafe { roc_ui_whole(self.state) };
        self.take(applied)
    }

    fn apply(&mut self, event: &Event) -> Vec<Patch> {
        let _guard = LOCK.lock().unwrap();
        let applied = unsafe { roc_ui_apply(self.state, to_roc(event)) };
        self.take(applied)
    }
}

impl RocView {
    /// Keep the new state; copy the patches out and release them.
    fn take(&mut self, applied: Applied) -> Vec<Patch> {
        self.state = applied.state;
        let patches = applied
            .patches
            .as_slice()
            .iter()
            .filter_map(|p| {
                let mode = match p.mode.as_str() {
                    "outer" => PatchMode::Outer,
                    "append" => PatchMode::Append,
                    _ => return None,
                };
                Some(Patch { selector: p.selector.as_str().to_string(), mode, html: p.html.as_str().to_string() })
            })
            .collect();
        unsafe { applied.patches.release_with::<AnonStruct70d22d7d9b6ca56aRelease>(roc_host()) };
        patches
    }
}

impl Drop for RocView {
    fn drop(&mut self) {
        let _guard = LOCK.lock().unwrap();
        unsafe { roc_ui_drop(self.state) };
    }
}

fn to_roc(e: &Event) -> RocEvent {
    // Replies are Markdown; the UI gets them as HTML too.
    let html = if e.kind == "reply" { viewer::markdown(&e.detail) } else { String::new() };
    RocEvent {
        agent: e.agent,
        cost: e.cost,
        t_ms: e.t_ms,
        tokens: e.tokens,
        detail: roc_str(&e.detail),
        html: roc_str(&html),
        kind: roc_str(&e.kind),
        name: roc_str(&e.name),
        is_error: e.is_error,
    }
}

fn events_list(events: &[Event]) -> RocList<RocEvent> {
    if events.is_empty() {
        return RocList::empty();
    }
    let list = unsafe { RocList::<RocEvent>::allocate(events.len(), roc_host()) };
    for (i, e) in events.iter().enumerate() {
        unsafe { list.elements.add(i).write(to_roc(e)) };
    }
    list
}
