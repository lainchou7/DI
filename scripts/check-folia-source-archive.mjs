#!/usr/bin/env node

import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

const archive = process.argv[2];
if (!archive || process.argv.length !== 3) {
  console.error("Usage: node scripts/check-folia-source-archive.mjs ARCHIVE.tar.gz");
  process.exit(2);
}
if (!fs.existsSync(archive)) {
  console.error(`Archive does not exist: ${archive}`);
  process.exit(1);
}

const result = spawnSync("tar", ["-tzf", path.resolve(archive)], { encoding: "utf8" });
if (result.error) throw result.error;
if (result.status !== 0) {
  console.error(result.stderr.trim());
  process.exit(result.status || 1);
}

const entries = result.stdout.split("\n").filter(Boolean);
const verbose = spawnSync("tar", ["-tvzf", path.resolve(archive)], { encoding: "utf8" });
if (verbose.error) throw verbose.error;
if (verbose.status !== 0) {
  console.error(verbose.stderr.trim());
  process.exit(verbose.status || 1);
}
const verboseEntries = verbose.stdout.split("\n").filter(Boolean);
const required = [
  "Folia/build-di.sh",
  "Folia/di-stage/index.html",
  "Folia/LICENSE",
  "Folia/package.json",
  "Folia/package-lock.json",
  "Folia/VENDORED.md",
  "Folia/VENDORED.manifest.json",
  "Folia/vite.di.config.ts",
  "Folia/vitest.di.config.ts",
];
const missing = required.filter(item => !entries.includes(item));
const nonRegular = required.filter(item => {
  const line = verboseEntries.find(entry => entry.endsWith(` ${item}`) || entry.includes(` ${item} ->`));
  return !line || line[0] !== "-";
});
const forbiddenPattern = /(^|\/)(node_modules|dist-di|dist|dist-ssr|dist-mods|dist-mod-packs|dev-dist|release|test-results|dist-runtime|models|ffmpeg-audio|ffmpeg-8\.1\.2|\.gemini|\.codex|\.claude|\.agents|\.workbuddy|\.coven)(\/|$)|(^|\/)(AGENTS|CLAUDE|CODEX|GEMINI)\.md$|(^|\/)(\.DS_Store|icon\.svg\.bak)$|(^|\/).*\.(bak|orig|rej|swp|tmp|log|tsbuildinfo)$|(^|\/)(?!\.env\.example(?:\/|$))\.env[^/]*(?:\/|$)|(^|\/)(\.dev-credentials|wrangler\.local\.toml)$|(^|\/)(deploy\/docker\/\.env)$/;
const forbidden = entries.filter(item => forbiddenPattern.test(item));

if (missing.length > 0 || nonRegular.length > 0 || forbidden.length > 0) {
  if (missing.length > 0) {
    console.error(`Missing required source entries:\n${missing.join("\n")}`);
  }
  if (nonRegular.length > 0) {
    console.error(`Required source entries are not regular files:\n${nonRegular.join("\n")}`);
  }
  if (forbidden.length > 0) {
    console.error(`Forbidden generated, local, or backup entries:\n${forbidden.join("\n")}`);
  }
  process.exit(1);
}

console.log(`Folia source archive passed content audit: ${entries.length} entries`);
