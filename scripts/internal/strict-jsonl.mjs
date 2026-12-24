#!/usr/bin/env node

function rejectDuplicateJsonKeys(source) {
  let offset = 0;
  const whitespace = () => { while (/\s/u.test(source[offset] ?? "")) offset += 1; };
  const string = () => {
    const start = offset;
    if (source[offset] !== '"') throw new Error("JSON framing is invalid");
    offset += 1;
    while (offset < source.length) {
      if (source[offset] === "\\") { offset += 2; continue; }
      if (source[offset] === '"') {
        offset += 1;
        return JSON.parse(source.slice(start, offset));
      }
      offset += 1;
    }
    throw new Error("JSON framing is invalid");
  };
  const value = () => {
    whitespace();
    if (source[offset] === "{") {
      offset += 1; whitespace();
      const keys = new Set();
      if (source[offset] === "}") { offset += 1; return; }
      for (;;) {
        const key = string();
        if (keys.has(key)) throw new Error("JSON contains a duplicate key");
        keys.add(key); whitespace();
        if (source[offset] !== ":") throw new Error("JSON framing is invalid");
        offset += 1; value(); whitespace();
        if (source[offset] === "}") { offset += 1; return; }
        if (source[offset] !== ",") throw new Error("JSON framing is invalid");
        offset += 1; whitespace();
      }
    }
    if (source[offset] === "[") {
      offset += 1; whitespace();
      if (source[offset] === "]") { offset += 1; return; }
      for (;;) {
        value(); whitespace();
        if (source[offset] === "]") { offset += 1; return; }
        if (source[offset] !== ",") throw new Error("JSON framing is invalid");
        offset += 1;
      }
    }
    if (source[offset] === '"') { string(); return; }
    const start = offset;
    while (offset < source.length && !/[\s,}\]]/u.test(source[offset])) offset += 1;
    if (start === offset) throw new Error("JSON framing is invalid");
    JSON.parse(source.slice(start, offset));
  };
  value(); whitespace();
  if (offset !== source.length) throw new Error("JSON framing is invalid");
}

export function parseStrictJson(value) {
  rejectDuplicateJsonKeys(value);
  return JSON.parse(value);
}

export function parseStrictJsonl(value) {
  const lines = value.split(/\r?\n/u).filter((line) => line.trim().length > 0);
  return lines.map((line) => {
    return parseStrictJson(line);
  });
}
