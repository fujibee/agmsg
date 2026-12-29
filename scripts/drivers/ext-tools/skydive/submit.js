// submit.js -- the one UI step of the skydive ext-tool, run as
//   osascript -l JavaScript submit.js probe
//   osascript -l JavaScript submit.js submit [--type]      (request text on stdin)
//
// It talks to the Skydive app (bundle com.openai.sky.dive) through System
// Events (Accessibility) and posts one Return key to Skydive's own process.
// Nothing here is compiled or installed. It prints exactly one JSON line.
//
// probe   reads only and types nothing: process count and pid, whether UI
//         queries work (and the error if not), the Session menu items with
//         their enabled flags, whether a "Working" element exists, the
//         composer (role, description, empty or not, focused), window titles.
// submit  the full check chain, then sets the composer's value, reads it back
//         byte for byte, checks idle again, and posts Return once.
//         { "ok": true, "state": "submitted" } or
//         { "ok": false, "reason": "<code>", "detail": "...", "text_left": bool }.
//         text_left is true only when the request text may still be in the
//         input box (Return was not pressed). A draft that was already there
//         is never touched.
// --type  the fallback way of entering the text: System Events keystroke
//         instead of setting the value. IT TAKES FOCUS: Skydive is brought to
//         the front, and keystroke goes to whatever app is in front, so it is
//         refused unless Skydive really is frontmost right before typing.
//         Not used by the probe; untested until a real run shows it is needed.
//
// Phases: before the text is set a refusal means nothing was typed; after it
// is set and before Return a refusal means the text may be left in the box
// (text_left true); once Return has started nothing is ever reported as a
// refusal: an error then is {ok: null, state: "uncertain"}, which the adapter
// treats as "may have been submitted".
//
// "submitted" is claimed only after Return is seen to have taken: within about
// 3 s the box is empty (or gone), or Stop Skydive is enabled, or Working
// appears. Otherwise: reason return_not_taken, text_left true.
//
// Refusal codes: closed, twice, accessibility_denied, automation_denied,
// ui_error, busy, state_unknown, draft, no_composer, no_request, not_frontmost,
// value_mismatch, became_busy, return_not_taken. Other result: uncertain.

ObjC.import('Foundation');
ObjC.import('CoreGraphics');

var BUNDLE = 'com.openai.sky.dive';

function emit(obj) { return JSON.stringify(obj); }

function readStdin() {
  var data = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
  var s = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding);
  return s.isNil() ? '' : ObjC.unwrap(s);
}

function attr(el, name) {
  try { return el.attributes.byName(name).value(); } catch (e) { return null; }
}

function safe(fn, dflt) {
  try { var v = fn(); return v === undefined ? dflt : v; } catch (e) { return dflt; }
}

var walked = 0;   // elements visited, for the probe's timings

// Walk the accessibility tree below `el`, depth-limited.
function walk(el, depth, visit) {
  walked++;
  visit(el);
  if (depth >= 9) return;
  var kids = safe(function () { return el.uiElements(); }, []);
  for (var i = 0; i < kids.length; i++) walk(kids[i], depth + 1, visit);
}

function classifyError(e) {
  var m = String(e && e.message ? e.message : e);
  if (m.indexOf('-1743') >= 0) return { reason: 'automation_denied', detail: m };
  if (m.indexOf('-25211') >= 0 || m.indexOf('-1719') >= 0 || m.toLowerCase().indexOf('assistive') >= 0)
    return { reason: 'accessibility_denied', detail: m };
  return { reason: 'ui_error', detail: m };
}

function sessionItems(proc) {
  var out = [];
  var bars = proc.menuBars();
  if (!bars.length) return out;
  var items = bars[0].menuBarItems();
  for (var i = 0; i < items.length; i++) {
    if (safe(function () { return items[i].name(); }, '') !== 'Session') continue;
    var menus = items[i].menus();
    for (var j = 0; j < menus.length; j++) {
      var mi = menus[j].menuItems();
      for (var k = 0; k < mi.length; k++) {
        out.push({ ref: mi[k], name: safe(function () { return mi[k].name(); }, null),
                   enabled: safe(function () { return mi[k].enabled(); }, null) });
      }
    }
  }
  return out;
}

function findItem(items, name) {
  for (var i = 0; i < items.length; i++) if (items[i].name === name) return items[i];
  return null;
}

function hasWorking(proc) {
  var found = false;
  var wins = proc.windows();
  for (var i = 0; i < wins.length && !found; i++) {
    walk(wins[i], 0, function (el) {
      if (found) return;
      if (safe(function () { return el.role(); }, '') !== 'AXUnknown') return;
      var labels = [safe(function () { return el.title(); }, ''), safe(function () { return el.name(); }, ''),
                    safe(function () { return el.description(); }, ''), safe(function () { return el.help(); }, ''),
                    safe(function () { return String(el.value()); }, '')];
      if (labels.indexOf('Working') >= 0) found = true;
    });
  }
  return found;
}

function findComposer(proc) {
  var hit = null;
  var wins = proc.windows();
  for (var i = 0; i < wins.length && !hit; i++) {
    walk(wins[i], 0, function (el) {
      if (hit) return;
      if (safe(function () { return el.role(); }, '') === 'AXTextArea' &&
          safe(function () { return el.description(); }, '') === 'Instructions') hit = el;
    });
  }
  return hit;
}

// 'working' | 'active' | 'idle' | 'unknown'
function sessionState(proc) {
  if (hasWorking(proc)) return 'working';
  var stop = findItem(sessionItems(proc), 'Stop Skydive');
  if (!stop || typeof stop.enabled !== 'boolean') return 'unknown';
  return stop.enabled ? 'active' : 'idle';
}

function describeComposer(el) {
  if (!el) return null;
  var v = safe(function () { return el.value(); }, null);
  return { role: safe(function () { return el.role(); }, null),
           description: safe(function () { return el.description(); }, null),
           empty: v === null ? null : String(v) === '',
           focused: attr(el, 'AXFocused') };
}

function skydiveProcesses(se) {
  return se.processes.whose({ bundleIdentifier: BUNDLE })();
}

function probe() {
  var se = Application('System Events');
  var out = { mode: 'probe' };
  var procs;
  try { procs = skydiveProcesses(se); } catch (e) { out.ui = classifyError(e); return emit(out); }
  out.processes = procs.length;
  if (procs.length !== 1) return emit(out);
  var proc = procs[0];
  out.pid = safe(function () { return proc.unixId(); }, null);
  try {
    var wins = proc.windows();
    out.windows = wins.map(function (w) { return safe(function () { return w.name(); }, null); });
    out.ui = { ok: true };
    var t0 = Date.now();
    out.session_menu = sessionItems(proc).map(function (i) { return { name: i.name, enabled: i.enabled }; });
    var t1 = Date.now();
    walked = 0;
    out.working_element = hasWorking(proc);
    var w1 = walked, t2 = Date.now();
    walked = 0;
    out.composer = describeComposer(findComposer(proc));
    var w2 = walked, t3 = Date.now();
    out.timings = { session_items_ms: t1 - t0, has_working_ms: t2 - t1, find_composer_ms: t3 - t2,
                    elements_walked_has_working: w1, elements_walked_find_composer: w2 };
  } catch (e) {
    out.ui = classifyError(e);
  }
  return emit(out);
}

function refuse(reason, detail, textLeft) {
  return emit({ ok: false, reason: reason, detail: detail || '', text_left: !!textLeft });
}

function postReturn(pid) {
  var downUp = [true, false];
  for (var i = 0; i < downUp.length; i++) {
    var ev = $.CGEventCreateKeyboardEvent(null, 36, downUp[i]);
    $.CGEventSetFlags(ev, 0);
    $.CGEventPostToPid(pid, ev);
  }
}

// Has Return taken? Looked for up to about 3 s.
function returnTaken(proc) {
  for (var i = 0; i < 12; i++) {
    delay(0.25);
    var c = findComposer(proc);
    if (!c) return true;
    var v = safe(function () { return c.value(); }, null);
    if (v !== null && String(v) === '') return true;
    var st = sessionState(proc);
    if (st === 'working' || st === 'active') return true;
  }
  return false;
}

function submit(useType) {
  var request = readStdin();
  if (!request) return refuse('no_request', 'no request text on stdin');
  var se = Application('System Events');
  var procs;
  try { procs = skydiveProcesses(se); } catch (e) { var c = classifyError(e); return refuse(c.reason, c.detail); }
  if (procs.length === 0) return refuse('closed', 'Skydive is not running');
  if (procs.length > 1) return refuse('twice', 'Skydive is running more than once');
  var proc = procs[0];
  var pid = safe(function () { return proc.unixId(); }, null);
  var phase = 'pre';   // pre -> set -> return
  try {
    var st = sessionState(proc);
    if (st === 'working' || st === 'active') return refuse('busy', 'Skydive is working');
    if (st !== 'idle') return refuse('state_unknown', 'cannot tell whether Skydive is idle');

    var composer = findComposer(proc);
    var triedShow = false;
    for (var attempt = 0; !composer && attempt < 20; attempt++) {
      if (!triedShow) {
        var show = findItem(sessionItems(proc), 'Show Composer');
        if (show && show.enabled === true) { triedShow = true; show.ref.click(); }
      }
      delay(0.2);
      composer = findComposer(proc);
    }
    if (!composer) return refuse('no_composer', 'the Instructions input was not found');

    var cur = safe(function () { return composer.value(); }, null);
    if (cur === null) return refuse('ui_error', 'cannot read the input box');
    if (String(cur) !== '') return refuse('draft', 'the input box already holds text; left alone');

    if (attr(composer, 'AXFocused') !== true) {
      safe(function () { composer.focused = true; return true; }, false);
      delay(0.2);
    }

    if (useType) {
      proc.frontmost = true;
      delay(0.3);
      if (safe(function () { return proc.frontmost(); }, false) !== true)
        return refuse('not_frontmost', 'Skydive is not in front; nothing typed');
      phase = 'set';
      se.keystroke(request);
      delay(0.3);
    } else {
      phase = 'set';
      composer.value = request;
      delay(0.2);
    }
    var back = safe(function () { return composer.value(); }, null);
    if (back === null || String(back) !== request)
      return refuse('value_mismatch', 'the input box does not hold exactly the request; Return not pressed', true);
    if (sessionState(proc) !== 'idle')
      return refuse('became_busy', 'Skydive stopped being idle before Return; Return not pressed', true);

    phase = 'return';
    postReturn(pid);
    if (!returnTaken(proc))
      return refuse('return_not_taken', 'Return was posted but the input box still holds the text', true);
    return emit({ ok: true, state: 'submitted' });
  } catch (e) {
    var k = classifyError(e);
    if (phase === 'return') return emit({ ok: null, state: 'uncertain', detail: k.reason + ': ' + k.detail });
    return refuse(k.reason, k.detail, phase === 'set');
  }
}

function run(argv) {
  var mode = argv[0] || '';
  if (mode === 'probe') return probe();
  if (mode === 'submit') return submit(argv.indexOf('--type') >= 0);
  return emit({ ok: false, reason: 'usage', detail: 'probe | submit [--type] (request on stdin)' });
}
