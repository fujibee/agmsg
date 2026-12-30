// Count only this throwaway install's team processes; never signal a process.
import { execFileSync } from "node:child_process";
import { realpathSync } from "node:fs";
const normalize = text => process.platform === "win32" ? text.replaceAll("\\", "/").toLowerCase() : text;
const roots = [...new Set([process.argv[2], realpathSync(process.argv[2])])].map(normalize);
const team = process.argv[3];
const lines = (process.platform === "win32"
  ? execFileSync("powershell.exe", ["-NoProfile", "-NonInteractive", "-Command",
    "Get-CimInstance Win32_Process | ForEach-Object { $_.CommandLine }"], { encoding: "utf8", timeout: 30_000 })
  : execFileSync("ps", ["-axo", "command="], { encoding: "utf8" })).split("\n").map(normalize);
const count = (script, args) => lines.filter(line => roots.some(root =>
  line.includes(`${root}/scripts/${script} ${args}`) ||
  line.includes(`${root}/scripts/${script}" ${args}`))).length;
const result = {
  engines: count("internal/remote-sync.mjs", `run --team ${team}`),
  escrow: count("remote.sh", `escrow-sync ${team}`),
};
process.stdout.write(`${JSON.stringify(result)}\n`);
