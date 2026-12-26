// Runs one ESM check against each Pion Wasm runtime in a single Node process.
// Usage: node each_rt.mjs <runtime.mjs>... -- <module source> <arg>... [-- <arg>...]...
// For each argument set, in order, and each runtime, in order, process.argv
// becomes [node, ...args] with every "@RT@" arg replaced by that runtime's path
// (as `node --input-type=module -e <source> <arg>...` would see it), and the
// source is evaluated as a fresh module; a failing check exits the process.
const exe = process.argv[0];
const argv = process.argv.slice(2);
if (argv[0] === "--batch") {
  const fsMod = await import("node:fs");
  const pathMod = await import("node:path");
  const dir = argv[1];
  const files = fsMod.readdirSync(dir).filter((f) => f.endsWith(".rec")).sort();
  let run = 0;
  for (const f of files) {
    const raw = fsMod.readFileSync(pathMod.join(dir, f), "utf8");
    const parts = raw.endsWith("\0") ? raw.slice(0, -1).split("\0") : raw.split("\0");
    const [rt1, rt2, source, ...rest] = parts;
    const runtimes = [rt1, rt2];
    const sets = [[]];
    for (const a of rest) {
      if (a === "--") sets.push([]);
      else sets[sets.length - 1].push(a);
    }
    for (const args of sets) {
      for (const rt of runtimes) {
        process.argv = [exe, ...args.map((a) => (a === "@RT@" ? rt : a))];
        await import("data:text/javascript," + encodeURIComponent(source + "\n// run " + run++ + "\n"));
      }
    }
  }
  process.exit(process.exitCode || 0);
}
const sep = argv.indexOf("--");
if (sep < 1 || sep + 1 >= argv.length) {
  console.error("usage: each_rt.mjs <runtime.mjs>... -- <module source> <arg>... [-- <arg>...]...");
  process.exit(2);
}
const runtimes = argv.slice(0, sep);
const source = argv[sep + 1];
const sets = [[]];
for (const a of argv.slice(sep + 2)) {
  if (a === "--") sets.push([]);
  else sets[sets.length - 1].push(a);
}
let run = 0;
for (const args of sets) {
  for (const rt of runtimes) {
    process.argv = [exe, ...args.map((a) => (a === "@RT@" ? rt : a))];
    await import("data:text/javascript," + encodeURIComponent(source + "\n// run " + run++ + "\n"));
  }
}
