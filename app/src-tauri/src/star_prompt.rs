//! A one-time "star agmsg on GitHub" toast, shown only once the app is clearly in use.
//!
//! When: 20 received messages, or 7 days after the first run, whichever comes first. At that moment only (never on
//! every launch, never on a timer) two read-only checks run, once in the app's life:
//!   1. `gh auth status --hostname github.com` (gh present and logged in);
//!   2. `gh api user/starred/fujibee/agmsg` (exit 0 = already starred, "HTTP 404" = not starred).
//! gh missing, not logged in, a failed check, or already starred: no toast. Either way the prompt is recorded as
//! done *before* the checks run, so a crash or a failure never makes a check run again.
//!
//! The only other gh call is the PUT that follows a click on "Star on GitHub".
//!
//! Credentials: gh's own login only. `GH_TOKEN`, `GITHUB_TOKEN`, `GH_ENTERPRISE_TOKEN` and
//! `GITHUB_ENTERPRISE_TOKEN` are removed from the environment of every gh child (on our machines they are a seat's
//! token); they are never read here. Nothing from gh is stored: the state file holds a first-run time, a count and
//! a done flag.
//!
//! The ask appears in the app window only (an event to the webview). Nothing here writes to a place an agent reads.

use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tauri::{AppHandle, Emitter, Manager};

pub const REPO: &str = "fujibee/agmsg";
pub const REPO_URL: &str = "https://github.com/fujibee/agmsg";
const RECEIVED_THRESHOLD: u64 = 20;
const DAYS_THRESHOLD_SECS: u64 = 7 * 24 * 60 * 60;
const GH_TIMEOUT: Duration = Duration::from_secs(20);
/// Tokens a seat carries in its environment; removed from every gh child.
const TOKEN_ENV: [&str; 4] = ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"];

#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
pub struct State {
    /// Unix seconds of the first run; 0 until it is taken.
    pub first_run: u64,
    pub received: u64,
    pub done: bool,
}

#[derive(Default)]
pub struct StarPrompt(Mutex<State>);

fn state_path(app: &AppHandle) -> Option<PathBuf> {
    app.path().app_config_dir().ok().map(|d| d.join("star-prompt.json"))
}

fn now_secs() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn load(app: &AppHandle) -> State {
    (|| -> Option<State> { serde_json::from_str(&std::fs::read_to_string(state_path(app)?).ok()?).ok() })().unwrap_or_default()
}

fn save(app: &AppHandle, s: &State) {
    let Some(path) = state_path(app) else { return };
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    if let Ok(raw) = serde_json::to_string(s) {
        let _ = std::fs::write(path, raw);
    }
}

/// Whether the app is "clearly in use": 20 received messages, or 7 days since the first run.
pub fn is_due(s: &State, now: u64) -> bool {
    if s.done {
        return false;
    }
    s.received >= RECEIVED_THRESHOLD || (s.first_run > 0 && now.saturating_sub(s.first_run) >= DAYS_THRESHOLD_SECS)
}

/// The one gh invocation: gh's own login only, no token from the environment.
fn gh_command(args: &[&str]) -> Command {
    let mut cmd = Command::new("gh");
    cmd.args(args);
    for k in TOKEN_ENV {
        cmd.env_remove(k);
    }
    cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::piped());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x08000000);
    }
    cmd
}

#[derive(Debug, PartialEq)]
pub struct GhOut {
    pub ok: bool,
    pub stderr: String,
}

fn run_gh(args: &[&str]) -> Option<GhOut> {
    let mut child = gh_command(args).spawn().ok()?;
    let started = std::time::Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                let mut stderr = String::new();
                if let Some(mut e) = child.stderr.take() {
                    use std::io::Read;
                    let _ = e.read_to_string(&mut stderr);
                }
                return Some(GhOut { ok: status.success(), stderr });
            }
            Ok(None) if started.elapsed() < GH_TIMEOUT => std::thread::sleep(Duration::from_millis(50)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    }
}

const AUTH_STATUS: [&str; 4] = ["auth", "status", "--hostname", "github.com"];
const GET_STARRED: [&str; 2] = ["api", "user/starred/fujibee/agmsg"];
const PUT_STAR: [&str; 4] = ["api", "-X", "PUT", "user/starred/fujibee/agmsg"];

/// Run the two read-only checks. `true` only when gh is logged in for github.com and the repository is *not* starred.
pub fn should_show(gh: &mut dyn FnMut(&[&str]) -> Option<GhOut>) -> bool {
    match gh(&AUTH_STATUS) {
        Some(o) if o.ok => {}
        _ => return false,
    }
    match gh(&GET_STARRED) {
        // 204: already starred
        Some(o) if o.ok => false,
        // 404: not starred; anything else (network, scope, rate limit) is a failed check
        Some(o) => o.stderr.contains("HTTP 404"),
        None => false,
    }
}

/// Evaluate the thresholds; when due, record the prompt as done first, then run the checks off the calling thread.
fn evaluate(app: &AppHandle) {
    {
        let st = app.state::<StarPrompt>();
        let mut s = st.0.lock().unwrap();
        if !is_due(&s, now_secs()) {
            return;
        }
        s.done = true;
        save(app, &s);
    }
    let app = app.clone();
    std::thread::spawn(move || {
        if should_show(&mut |a| run_gh(a)) {
            let _ = app.emit("star-prompt-show", ());
        }
    });
}

/// App start: take the first-run time once, then see whether 7 days have passed.
pub fn on_start(app: &AppHandle) {
    let mut s = load(app);
    if s.first_run == 0 && !s.done {
        s.first_run = now_secs();
        save(app, &s);
    }
    *app.state::<StarPrompt>().0.lock().unwrap() = s;
    evaluate(app);
}

/// One received message. Counting stops once the prompt is done.
pub fn note_message(app: &AppHandle) {
    {
        let st = app.state::<StarPrompt>();
        let mut s = st.0.lock().unwrap();
        if s.done {
            return;
        }
        s.received += 1;
        save(app, &s);
    }
    evaluate(app);
}

/// The click on "Star on GitHub": the PUT. `true` when gh accepted it; on `false` the window opens the repository page.
#[tauri::command]
pub async fn star_prompt_star() -> bool {
    tauri::async_runtime::spawn_blocking(|| run_gh(&PUT_STAR).map(|o| o.ok).unwrap_or(false)).await.unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn st(first_run: u64, received: u64, done: bool) -> State {
        State { first_run, received, done }
    }

    #[test]
    fn due_at_twenty_messages_or_seven_days_never_before_never_twice() {
        let day = 24 * 60 * 60;
        assert!(!is_due(&st(1000, 19, false), 1000 + 6 * day));
        assert!(is_due(&st(1000, 20, false), 1000));
        assert!(is_due(&st(1000, 0, false), 1000 + 7 * day));
        assert!(!is_due(&st(1000, 500, true), 1000 + 30 * day));
        // no first run taken yet: the day count does not start by itself
        assert!(!is_due(&st(0, 0, false), 99 * day));
    }

    #[test]
    fn gh_runs_without_any_token_from_the_environment() {
        for args in [&AUTH_STATUS[..], &GET_STARRED[..], &PUT_STAR[..]] {
            let cmd = gh_command(args);
            assert_eq!(cmd.get_program(), "gh");
            let removed: Vec<String> = cmd
                .get_envs()
                .filter(|(_, v)| v.is_none())
                .map(|(k, _)| k.to_string_lossy().into_owned())
                .collect();
            for k in TOKEN_ENV {
                assert!(removed.iter().any(|r| r == k), "{k} must be removed");
            }
            // nothing is set, only removed
            assert!(cmd.get_envs().all(|(_, v)| v.is_none()));
        }
    }

    #[test]
    fn the_three_gh_calls_are_exactly_these() {
        assert_eq!(AUTH_STATUS, ["auth", "status", "--hostname", "github.com"]);
        assert_eq!(GET_STARRED, ["api", "user/starred/fujibee/agmsg"]);
        assert_eq!(PUT_STAR, ["api", "-X", "PUT", "user/starred/fujibee/agmsg"]);
        assert!(GET_STARRED[1].ends_with(REPO));
        assert!(REPO_URL.ends_with(REPO));
    }

    fn out(ok: bool, stderr: &str) -> Option<GhOut> {
        Some(GhOut { ok, stderr: stderr.into() })
    }

    #[test]
    fn shown_only_when_logged_in_and_not_starred() {
        let mut calls = 0;
        // logged in, 404: show; two calls
        assert!(should_show(&mut |a| {
            calls += 1;
            if a[0] == "auth" { out(true, "") } else { out(false, "gh: Not Found (HTTP 404)") }
        }));
        assert_eq!(calls, 2);
        // already starred (exit 0): no toast
        assert!(!should_show(&mut |a| if a[0] == "auth" { out(true, "") } else { out(true, "") }));
        // not logged in: no toast and no second call
        let mut calls = 0;
        assert!(!should_show(&mut |_| {
            calls += 1;
            out(false, "You are not logged into any GitHub hosts")
        }));
        assert_eq!(calls, 1);
        // gh missing (spawn failed)
        assert!(!should_show(&mut |_| None));
        // GET failed for another reason (network, 403, 401): no toast
        for e in ["HTTP 403", "HTTP 401", "dial tcp: lookup api.github.com", ""] {
            assert!(!should_show(&mut |a| if a[0] == "auth" { out(true, "") } else { out(false, e) }), "{e}");
        }
        // the check timed out
        assert!(!should_show(&mut |a| if a[0] == "auth" { out(true, "") } else { None }));
    }
}
