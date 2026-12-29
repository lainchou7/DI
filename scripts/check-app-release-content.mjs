#!/usr/bin/env node

import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

const app = process.argv[2];
if (!app || process.argv.length !== 3) {
  console.error("Usage: node scripts/check-app-release-content.mjs APP.app");
  process.exit(2);
}

const executable = path.join(app, "Contents", "MacOS", "DI");
if (!fs.existsSync(executable)) {
  console.error(`App executable does not exist: ${executable}`);
  process.exit(1);
}

const denylist = [
  /SpecialEdition/i,
  /special-edition/i,
  /Xiaozhou/i,
  /call-xiaozhou/i,
  /CallService/i,
];

function run(command, args) {
  const result = spawnSync(command, args, { encoding: "utf8" });
  if (result.error) throw result.error;
  if (result.status !== 0 && result.status !== 1) {
    throw new Error(`${command} failed with status ${result.status}`);
  }
  return result.stdout;
}

const strings = run("strings", ["-a", executable]);
const matches = denylist.filter((pattern) => pattern.test(strings)).map(String);
const symbolOutput = run("nm", ["-gU", executable]);
const symbolMatches = denylist.filter((pattern) => pattern.test(symbolOutput)).map(String);

const forbiddenResource = [];
function walk(directory) {
  for (const entry of fs.readdirSync(directory, { withFileTypes: true })) {
    const full = path.join(directory, entry.name);
    if (entry.isDirectory()) walk(full);
    else if (/\.bak$/i.test(entry.name) || denylist.some((pattern) => pattern.test(entry.name))) {
      forbiddenResource.push(path.relative(app, full));
    }
  }
}
walk(path.join(app, "Contents", "Resources"));

if (matches.length || symbolMatches.length || forbiddenResource.length) {
  if (matches.length) console.error("Forbidden strings found in executable.");
  if (symbolMatches.length) console.error("Forbidden symbols found in executable.");
  if (forbiddenResource.length) {
    console.error(`Forbidden resource paths:\n${forbiddenResource.join("\n")}`);
  }
  process.exit(1);
}

console.log(`Release content audit passed: ${app}`);
