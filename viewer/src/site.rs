//! Pages an app publishes beside the agent viewer, such as a project's
//! items, and the actions people take on them.
//!
//! The app renders each page's body (HTML whose outermost element has an
//! id) and publishes it under a path; a page open in a browser gets the new
//! body over server-sent events whenever the app publishes a different one.
//! Buttons on a page post to `/act/<action>` with Datastar's signals; the
//! app collects those with [`Site::take_actions`] and acts on them when it
//! next looks. Nothing here knows what the pages are about.

use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;

use tokio::sync::broadcast;

/// One page: what its tab says, and its body.
#[derive(Clone)]
pub struct Page {
    pub title: String,
    pub body: String,
}

/// Something a person did on a page.
pub struct Action {
    /// The path after `/act/`, such as `decide/3/approve`.
    pub action: String,
    /// The page's Datastar signals, as JSON.
    pub signals: String,
}

/// What changed, for open pages.
#[derive(Clone)]
pub enum Change {
    /// The page at this path has a new body.
    Page(String),
    /// A message for every open page: the text, and whether it's an error.
    Toast(String, bool),
    /// Send one browser tab (by its `tab` signal) to a path.
    Go(String, String),
}

/// Actions waiting for the app are dropped, oldest first, past this many.
const MAX_ACTIONS: usize = 1000;

pub struct Site {
    pages: Mutex<HashMap<String, Page>>,
    actions: Mutex<VecDeque<Action>>,
    changes: broadcast::Sender<Change>,
}

impl Default for Site {
    fn default() -> Self {
        Site { pages: Mutex::default(), actions: Mutex::default(), changes: broadcast::channel(256).0 }
    }
}

impl Site {
    /// Publish a page; open copies of it update if its body changed.
    pub fn publish(&self, path: &str, title: &str, body: &str) {
        let mut pages = self.pages.lock().unwrap();
        if pages.get(path).is_some_and(|p| p.body == body && p.title == title) {
            return;
        }
        pages.insert(path.to_string(), Page { title: title.to_string(), body: body.to_string() });
        let _ = self.changes.send(Change::Page(path.to_string()));
    }

    pub fn page(&self, path: &str) -> Option<Page> {
        self.pages.lock().unwrap().get(path).cloned()
    }

    pub fn has_pages(&self) -> bool {
        !self.pages.lock().unwrap().is_empty()
    }

    /// Show a message on every open page.
    pub fn toast(&self, message: &str, is_error: bool) {
        let _ = self.changes.send(Change::Toast(message.to_string(), is_error));
    }

    /// Send the browser tab whose `tab` signal is `tab` to `path`, a path
    /// on this site.
    pub fn go(&self, tab: &str, path: &str) {
        if !tab.is_empty() && path.starts_with('/') && !path.starts_with("//") {
            let _ = self.changes.send(Change::Go(tab.to_string(), path.to_string()));
        }
    }

    pub fn subscribe(&self) -> broadcast::Receiver<Change> {
        self.changes.subscribe()
    }

    pub fn push_action(&self, action: Action) {
        let mut actions = self.actions.lock().unwrap();
        if actions.len() >= MAX_ACTIONS {
            actions.pop_front();
        }
        actions.push_back(action);
    }

    /// Everything people did since the last call, oldest first.
    pub fn take_actions(&self) -> Vec<Action> {
        self.actions.lock().unwrap().drain(..).collect()
    }
}
