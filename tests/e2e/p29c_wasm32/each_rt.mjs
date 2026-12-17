// Runs one ESM check against each Pion Wasm runtime in a single Node process.
// Usage: node each_rt.mjs <runtime.mjs>... -- <module source> <arg>... [-- <arg>...]...
// For each argument set, in order, and each runtime, in order, process.argv
// becomes [node, ...args] with every "@RT@" arg replaced by that runtime's path
// (as `node --input-type=module -e <source> <arg>...` would see it), and the
// source is evaluated as a fresh module; a failing check exits the process.
const exe = process.argv[0];
const argv = process.argv.slice(2);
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
