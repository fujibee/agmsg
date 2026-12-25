// The UNIX control socket, narrowed to beta's own
// requests: `stop`, `status` and `seats` (what each channel last observed
// about its seats, which is kept in memory only). Beta has no seat registration, no notice
// stream, no hook `turn` -- every connection is one-shot: connect, `hello`,
// exactly one request, exactly one response, close.
//
// Framing: one line, one JSON object. 1 MiB ceiling counted in
// BYTES from the first byte of the connection, checked before a newline
// ever arrives -- not after decoding to a string, since a byte count and a
// JS string's UTF-16 code-unit count are not the same number for non-ASCII
// input. Duplicate keys (including nested) are rejected via the existing
// parseStrictJson (scripts/internal/strict-jsonl.mjs) rather than a second
// implementation of the same rule.

import { createServer } from "node:net";
import { chmodSync, unlinkSync } from "node:fs";
import { parseStrictJson } from "../internal/strict-jsonl.mjs";

const MAX_FRAME_BYTES = 1024 * 1024;
export const PROTOCOL_VERSION = 1;

// A `handlers.requests[type]` handler returns this instead of a response
// object to say "I will answer later, through `ctx.respond(obj)`, not by
// returning" -- the `check`/`wait` shape where a response can depend on a
// message arriving after the request itself. `Symbol.for` (not a bare
// `Symbol()`) so a handler imported from a different copy of this module
// (a test double, a future second entrypoint) still compares equal.
export const PENDING = Symbol.for("agmsgd.pending");

function writeLine(socket, obj) {
  const line = `${JSON.stringify(obj)}\n`;
  if (Buffer.byteLength(line, "utf8") > MAX_FRAME_BYTES) {
    // Cannot happen for beta's tiny fixed responses; guarded anyway so a
    // future response shape cannot silently violate the ceiling
    // on what THIS daemon sends, not just what it accepts.
    socket.destroy();
    return;
  }
  socket.write(line);
}

// One connection's framing state machine: accumulate bytes, cut at each
// newline, enforce the ceiling on the UNTERMINATED prefix so an attacker
// (or a bug) cannot hold the connection open forever with a
// never-terminated multi-megabyte line.
//
// `onLine` is async (it awaits the caller's stop/status handler). Lines
// extracted from a single 'data' chunk are queued and processed ONE AT A
// TIME, each fully awaited before the next starts -- a socket is a byte
// stream, not a message queue, and more than one complete line can arrive
// in a single chunk (e.g. a client that pipelines two requests without
// waiting for the first response). Calling onLine for each without
// awaiting would let a later line's synchronous prefix (like the "one
// request per connection" rejection and its socket.end()) run and close
// the connection WHILE an earlier line's response is still pending --
// observed directly: a pipelined second request's rejection reached the
// client before the first request's real answer did, and `socket.end()`
// then discarded that still-pending answer entirely.
function makeLineReader(onLine, onOverflow) {
  let buf = Buffer.alloc(0);
  let processing = Promise.resolve();
  let destroyed = false;
  function overflowOnce() {
    if (destroyed) return;
    destroyed = true;
    onOverflow();
  }
  return function onData(chunk) {
    buf = Buffer.concat([buf, chunk]);
    for (;;) {
      const nl = buf.indexOf(0x0a);
      if (nl === -1) {
        if (buf.length > MAX_FRAME_BYTES) overflowOnce();
        return;
      }
      const lineBuf = buf.subarray(0, nl);
      buf = buf.subarray(nl + 1);
      if (lineBuf.length > MAX_FRAME_BYTES) {
        overflowOnce();
        return;
      }
      let text;
      try {
        text = new TextDecoder("utf-8", { fatal: true }).decode(lineBuf);
      } catch {
        overflowOnce();
        return;
      }
      processing = processing.then(() => (destroyed ? undefined : onLine(text)));
    }
  };
}

// `handlers.onStop()` / `handlers.onStatus()` are async and each return the
// plain object to send back (e.g. {ok: true} / the status payload) -- this
// file owns none of the actual stop/status behavior, only the socket.
export function createControlServer(socketPath, handlers) {
  const server = createServer((socket) => {
    let helloSeen = false;
    let isAgent = false;
    // Set the moment this connection sends its one response and calls
    // socket.end() (or is destroyed) -- every queued line after that point
    // must be a silent no-op. Writing (even an error) after end() throws
    // ERR_STREAM_WRITE_AFTER_END; discovered by a pipelined-second-request
    // test where that throw discarded the FIRST (real, already-sent-for)
    // response along with the write it broke on. For an agent connection
    // this instead becomes true once, when the socket itself actually
    // closes -- there is no single "one response" moment to key it on.
    let closing = false;
    function finish(responseObj) {
      if (closing) return;
      closing = true;
      writeLine(socket, responseObj);
      socket.end();
    }
    // Registered by any PENDING agent request's ctx.onClose(fn); run once,
    // in registration order, the moment this connection goes away -- a
    // `wait` handler uses this to stop watching for new messages rather
    // than resolve into a socket nobody is reading from any more.
    const onConnectionClose = [];
    function runConnectionCloseCallbacks() {
      for (const fn of onConnectionClose.splice(0, onConnectionClose.length)) {
        try { fn(); } catch { /* a close callback's own failure is not this socket's problem */ }
      }
    }

    const reader = makeLineReader(
      async (line) => {
        if (closing) return;
        let msg;
        try {
          msg = parseStrictJson(line);
        } catch {
          finish({ type: "error", reason: "invalid JSON framing" });
          return;
        }
        if (!helloSeen) {
          if (msg?.type !== "hello" || msg.protocol !== PROTOCOL_VERSION) {
            finish({ type: "error", reason: "protocol mismatch" });
            return;
          }
          // A role this build does not serve -- including "agent" against a
          // build with no handlers.requests configured -- gets the SAME
          // literal text an old agmsgd (which has never heard of "agent")
          // already sends for any non-"control" role. A caller that treats
          // "role must be control" as "this agmsgd predates agent support,
          // fall back" reads both cases the same way, which is the point:
          // from outside this socket, "too old to know the role" and "this
          // build knows the role but was not given its handlers" look and
          // should be handled identically.
          if (msg.role === "control") {
            isAgent = false;
          } else if (msg.role === "agent" && handlers.requests) {
            isAgent = true;
          } else {
            finish({ type: "error", reason: "role must be control" });
            return;
          }
          helloSeen = true;
          // An agent connection may be told what this agmsgd can do (handlers.agentFeatures), so a
          // client built for an older agmsgd's limits and a newer one can both tell where they stand.
          writeLine(socket, isAgent && handlers.agentFeatures ? { type: "hello_ok", ...handlers.agentFeatures } : { type: "hello_ok" });
          return;
        }
        if (!isAgent) {
          // A control connection is one-shot -- exactly one request follows
          // `hello`. `finish()` above guards against a SECOND queued line
          // reaching this far at all (the `closing` check at the top of this
          // function returns before this point once the first request has
          // set `closing`), so there is no separate "already handled" branch
          // to write here.
          try {
            if (msg?.type === "stop") {
              finish({ type: "stop_ok", ...(await handlers.onStop()) });
            } else if (msg?.type === "status") {
              finish({ type: "status", ...(await handlers.onStatus()) });
            } else if (msg?.type === "seats" && handlers.onSeats) {
              finish({ type: "seats", ...(await handlers.onSeats()) });
            } else if (msg?.type === "codex_notice_ack" && handlers.onCodexNoticeAck) {
              finish({ type: "codex_notice_ack", acknowledged: handlers.onCodexNoticeAck(msg) });
            } else if (msg?.type === "notice_ack" && handlers.onNoticeAck) {
              finish({ type: "notice_ack", acknowledged: handlers.onNoticeAck(msg) });
            } else {
              finish({ type: "error", reason: `unknown request type: ${msg?.type}` });
            }
          } catch (error) {
            finish({ type: "error", reason: error.message });
          }
          return;
        }
        // An agent connection is NOT one-shot: it stays open across several
        // requests (a session's `check`, later its `shown`, later another
        // `check`), and closes only when the client ends it or the socket
        // errors. Each request gets its own response, in the order the
        // requests arrived (the line reader already serializes `onLine`
        // calls -- see makeLineReader's comment -- so this handler's own
        // `await` is what keeps a later request from being dispatched
        // before an earlier one has either answered or gone PENDING).
        const handler = handlers.requests[msg?.type];
        if (!handler) {
          writeLine(socket, { type: "error", reason: `unknown request type: ${msg?.type}` });
          return;
        }
        let responded = false;
        const ctx = {
          get closed() { return closing; },
          // Returns a deregister function so a handler whose own wait ends
          // (answered, or superseded) can drop its callback immediately,
          // rather than leaving it in this array for the rest of the
          // connection's life -- a long-lived agent connection that runs
          // many waits in turn would otherwise grow this unboundedly.
          onClose: (fn) => {
            onConnectionClose.push(fn);
            return () => {
              const at = onConnectionClose.indexOf(fn);
              if (at !== -1) onConnectionClose.splice(at, 1);
            };
          },
          respond: (obj) => {
            if (responded || closing) return;
            responded = true;
            writeLine(socket, obj);
          },
        };
        try {
          const result = await handler(msg, ctx);
          // PENDING: the handler calls ctx.respond(...) itself, later, from
          // outside this line's own call stack (e.g. when a message arrives
          // for a `wait`) -- nothing more to do on this line.
          if (result !== PENDING) ctx.respond(result);
        } catch (error) {
          ctx.respond({ type: "error", reason: error.message });
        }
      },
      () => {
        closing = true;
        socket.destroy(); // frame too large -- cut the connection
      },
    );
    socket.on("data", reader);
    socket.on("error", () => {
      // A client that drops mid-frame is not this server's problem to
      // report anywhere -- there is no notice/seat state to reconcile in
      // beta's one-shot model. An agent connection's own PENDING handlers
      // still get the close signal below, through "close" (Node fires it
      // after "error" on the same socket).
    });
    socket.on("close", () => {
      closing = true;
      runConnectionCloseCallbacks();
    });
  });

  return new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(socketPath, () => {
      server.removeListener("error", reject);
      try {
        // A Windows named pipe has no file mode to set.
        if (!socketPath.startsWith("\\\\.\\pipe\\")) chmodSync(socketPath, 0o600);
      } catch (error) {
        server.close();
        reject(error);
        return;
      }
      server.on("error", () => {
        // Errors on already-accepted connections are handled per-socket
        // above; this catches only listener-level errors after startup,
        // which -- once listening -- have nowhere useful to propagate to
        // in a bare fire-and-forget server object. Logged by the caller's
        // own log.mjs if it chooses to listen for this event separately.
      });
      resolve({
        server,
        close: () =>
          new Promise((resolveClose) => {
            server.close(() => {
              try {
                unlinkSync(socketPath);
              } catch {
                // best-effort
              }
              resolveClose();
            });
          }),
      });
    });
  });
}
