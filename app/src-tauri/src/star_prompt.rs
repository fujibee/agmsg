//! A one-time "star agmsg on GitHub" toast, shown only once the app is clearly in use.
//!
//! When: 20 received messages, or 7 days after the first run, whichever comes first. At that moment only (never on
//! every launch, never on a timer) two read-only checks run, once in the app's life:
//!   1. `gh auth status --hostname github.com` (gh present and logged in);
//!   2. `gh api --hostname github.com user/starred/fujibee/agmsg` (exit 0 = already starred, "HTTP 404" = not starred).
//! gh missing, not logged in, a failed check, or already starred: no toast. Either way the prompt is recorded as
//! done *before* the checks run, so a crash or a failure never makes a check run again.
//!
//! Every call names github.com explicitly (a `GH_HOST` left in the environment must not redirect it).
//! The only other gh call is the PUT that follows a click on "Star on GitHub".
//!
//! Credentials: gh's own login only. `GH_TOKEN`, `GITHUB_TOKEN`, `GH_ENTERPRISE_TOKEN` and
//! `GITHUB_ENTERPRISE_TOKEN` are removed from the environment of every gh child (on our machines they are a seat's
//! token); they are never read here. Nothing from gh is stored: the state file holds a first-run time, a count and
//! a done flag.
//!
//! The ask appears in the app window only (an event to the webview). Nothing here writes to a place an agent reads.

use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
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

/// The in-memory half: the persisted state, and a toast that is ready but has not been taken by the window yet.
#[derive(Default)]
pub struct StarPrompt {
    state: Mutex<State>,
    pending: AtomicBool,
}

fn state_path(app: &AppHandle) -> Option<PathBuf> {
    app.path().app_config_dir().ok().map(|d| d.join("star-prompt.json"))
}

fn now_secs() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// A missing file is a fresh install. A file that exists but cannot be read or parsed is treated as "done": the
/// record of an earlier prompt may be what was damaged, and asking twice is worse than never asking.
fn load_from(path: Option<&Path>) -> State {
    let Some(path) = path else { return State { done: true, ..State::default() } };
    match std::fs::read_to_string(path) {
        Ok(raw) => serde_json::from_str(&raw).unwrap_or(State { done: true, ..State::default() }),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => State::default(),
        Err(_) => State { done: true, ..State::default() },
    }
}

/// Write beside, then rename over: a crash mid-write leaves the old file or a stray `.tmp`, never a half-written
/// state file.
fn save_to(path: &Path, s: &State) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let tmp = path.with_extension("json.tmp");
    let raw = serde_json::to_string(s).map_err(std::io::Error::other)?;
    {
        use std::io::Write;
        let mut f = std::fs::File::create(&tmp)?;
        f.write_all(raw.as_bytes())?;
        f.sync_all()?;
    }
    std::fs::rename(&tmp, path)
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
    // A Finder-launched app has a minimal PATH: use the login shell's, as every other spawn site does.
    if let Some(path) = crate::imported_path() {
        cmd.env("PATH", path);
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
const GET_STARRED: [&str; 4] = ["api", "--hostname", "github.com", "user/starred/fujibee/agmsg"];
const PUT_STAR: [&str; 6] = ["api", "--hostname", "github.com", "-X", "PUT", "user/starred/fujibee/agmsg"];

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

/// When the thresholds are met: record "done" durably, and only then say the checks may run. A state that cannot be
/// written means no check (so an unwritable config dir can never make a check recur on every launch).
fn start_if_due(path: Option<&Path>, state: &Mutex<State>, now: u64) -> bool {
    let mut s = state.lock().unwrap();
    if !is_due(&s, now) {
        return false;
    }
    let mut next = s.clone();
    next.done = true;
    // Whatever happens next, this launch does not try again.
    *s = next.clone();
    match path {
        Some(p) => save_to(p, &next).is_ok(),
        None => false,
    }
}

fn evaluate(app: &AppHandle) {
    let sp = app.state::<StarPrompt>();
    if !start_if_due(state_path(app).as_deref(), &sp.state, now_secs()) {
        return;
    }
    let app = app.clone();
    std::thread::spawn(move || {
        if should_show(&mut |a| run_gh(a)) {
            let sp = app.state::<StarPrompt>();
            // Kept until the window takes it: the window's listener may not exist yet at app start.
            sp.pending.store(true, Ordering::SeqCst);
            let _ = app.emit_to("main", "star-prompt-show", ());
        }
    });
}

/// App start: take the first-run time once, then see whether 7 days have passed.
pub fn on_start(app: &AppHandle) {
    let path = state_path(app);
    let mut s = load_from(path.as_deref());
    if s.first_run == 0 && !s.done {
        s.first_run = now_secs();
        if let Some(p) = &path {
            let _ = save_to(p, &s);
        }
    }
    *app.state::<StarPrompt>().state.lock().unwrap() = s;
    evaluate(app);
}

/// One received message. Counting stops once the prompt is done.
pub fn note_message(app: &AppHandle) {
    {
        let sp = app.state::<StarPrompt>();
        let mut s = sp.state.lock().unwrap();
        if s.done {
            return;
        }
        s.received += 1;
        if let Some(p) = state_path(app) {
            let _ = save_to(&p, &s);
        }
    }
    evaluate(app);
}

/// The window asks once its listener is registered: is a toast ready? Reading does not clear it; the window
/// acknowledges once the toast is actually on screen, so a window that goes away between the two loses nothing.
#[tauri::command]
pub fn star_prompt_peek_pending(sp: tauri::State<'_, StarPrompt>) -> bool {
    sp.pending.load(Ordering::SeqCst)
}

/// The toast is on screen: the ready flag is no longer needed.
#[tauri::command]
pub fn star_prompt_ack(sp: tauri::State<'_, StarPrompt>) {
    sp.pending.store(false, Ordering::SeqCst);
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
            // nothing is set but PATH (the login shell's, when it was imported); everything else is only removed
            assert!(cmd.get_envs().all(|(k, v)| v.is_none() || k == "PATH"));
        }
    }

    #[test]
    fn the_three_gh_calls_are_exactly_these() {
        assert_eq!(AUTH_STATUS, ["auth", "status", "--hostname", "github.com"]);
        assert_eq!(GET_STARRED, ["api", "--hostname", "github.com", "user/starred/fujibee/agmsg"]);
        assert_eq!(PUT_STAR, ["api", "--hostname", "github.com", "-X", "PUT", "user/starred/fujibee/agmsg"]);
        assert!(GET_STARRED[3].ends_with(REPO));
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

    /// A directory this test creates and owns: a fresh candidate name each time, never an existing path.
    fn tmpdir(tag: &str) -> PathBuf {
        for n in 0..1000 {
            let d = std::env::temp_dir().join(format!("agmsg-star-{tag}-{}-{n}", std::process::id()));
            if std::fs::create_dir(&d).is_ok() {
                return d;
            }
        }
        panic!("no free temp dir name for {tag}");
    }

    #[test]
    fn done_is_on_disk_before_the_checks_may_run() {
        let d = tmpdir("durable");
        let p = d.join("star-prompt.json");
        let state = Mutex::new(st(1000, 20, false));
        assert!(start_if_due(Some(&p), &state, 1000));
        assert_eq!(load_from(Some(&p)).done, true);
        // a second look (next message, next launch) never starts the checks again
        assert!(!start_if_due(Some(&p), &state, 1000));
        let relaunch = Mutex::new(load_from(Some(&p)));
        assert!(!start_if_due(Some(&p), &relaunch, 1000 + 99 * 86400));
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_state_that_cannot_be_written_never_starts_a_check() {
        let d = tmpdir("unwritable");
        // the "config dir" is a file, so neither create_dir_all nor the write can succeed
        let blocker = d.join("blocker");
        std::fs::write(&blocker, "x").unwrap();
        let p = blocker.join("star-prompt.json");
        let state = Mutex::new(st(1000, 20, false));
        assert!(!start_if_due(Some(&p), &state, 1000));
        assert!(state.lock().unwrap().done, "this launch does not retry");
        // no config dir known at all
        let state = Mutex::new(st(1000, 20, false));
        assert!(!start_if_due(None, &state, 1000));
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_damaged_or_unreadable_file_is_done_a_missing_one_is_fresh() {
        let d = tmpdir("damaged");
        let p = d.join("star-prompt.json");
        assert_eq!(load_from(Some(&p)), State::default());
        std::fs::write(&p, "{\"first_run\": 12, \"recei").unwrap();
        assert!(load_from(Some(&p)).done);
        std::fs::write(&p, "").unwrap();
        assert!(load_from(Some(&p)).done);
        // a directory where the file should be: a read error that is not "not found"
        let q = d.join("dir.json");
        std::fs::create_dir_all(&q).unwrap();
        assert!(load_from(Some(&q)).done);
        assert!(load_from(None).done);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_crash_mid_write_leaves_the_last_good_state() {
        let d = tmpdir("crash");
        let p = d.join("star-prompt.json");
        save_to(&p, &st(1000, 5, true)).unwrap();
        // what a crash between creating the temp file and the rename leaves behind
        std::fs::write(p.with_extension("json.tmp"), "{\"first_run\": 10").unwrap();
        assert_eq!(load_from(Some(&p)), st(1000, 5, true));
        // the next save replaces the stray temp file and lands whole
        save_to(&p, &st(1000, 6, true)).unwrap();
        assert_eq!(load_from(Some(&p)), st(1000, 6, true));
        assert!(!p.with_extension("json.tmp").exists());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_ready_toast_stays_until_the_window_acknowledges_it() {
        let sp = StarPrompt::default();
        // the checks finish during setup, before React has mounted: the event has nobody to hear it
        sp.pending.store(true, Ordering::SeqCst);
        // peeks do not consume: a window that vanished before showing it leaves the toast for the next one
        assert!(sp.pending.load(Ordering::SeqCst));
        assert!(sp.pending.load(Ordering::SeqCst));
        sp.pending.store(false, Ordering::SeqCst);
        assert!(!sp.pending.load(Ordering::SeqCst));
    }
}
