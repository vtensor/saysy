#!/usr/bin/env node
// Saysy launcher. `saysy` opens the app and installs it first if needed.
// `saysy install` installs or updates it. `saysy uninstall` removes the app.
"use strict";
const { spawn, spawnSync } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");

const BASE = "https://vtensor.github.io/saysy";
const home = os.homedir();

function installed() {
  if (process.platform === "darwin") return fs.existsSync(path.join(home, "Applications", "Saysy.app"));
  if (process.platform === "win32") {
    const base = process.env.LOCALAPPDATA || path.join(home, "AppData", "Local");
    return fs.existsSync(path.join(base, "Saysy", "Saysy.exe"));
  }
  return ["/usr/bin/saysy", path.join(home, ".local", "bin", "Saysy.AppImage")].some((p) => fs.existsSync(p));
}

function run(cmd, args) {
  const r = spawnSync(cmd, args, { stdio: "inherit" });
  if (r.error) { console.error(r.error.message); process.exit(1); }
  return r.status || 0;
}

function script(name) {
  if (process.platform === "win32") {
    return run("powershell", ["-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", `irm ${BASE}/${name}.ps1 | iex`]);
  }
  return run("bash", ["-c", `curl -fsSL ${BASE}/${name} | bash`]);
}
const install = () => script("install");

function open() {
  if (process.platform === "darwin") return run("open", [path.join(home, "Applications", "Saysy.app")]);
  if (process.platform === "win32") {
    const base = process.env.LOCALAPPDATA || path.join(home, "AppData", "Local");
    return run("cmd", ["/c", "start", "", path.join(base, "Saysy", "Saysy.exe")]);
  }
  const bin = fs.existsSync("/usr/bin/saysy") ? "/usr/bin/saysy" : path.join(home, ".local", "bin", "Saysy.AppImage");
  spawn(bin, [], { stdio: "ignore", detached: true }).unref();
  return 0;
}

const cmd = process.argv[2];
if (cmd === "install" || cmd === "update") process.exit(install());
if (cmd === "uninstall") {
  const code = script("uninstall");
  if (!code) console.log("To remove this command too: npm uninstall -g @vtensor/saysy");
  process.exit(code);
}
if (cmd === "-h" || cmd === "--help" || cmd === "help") {
  console.log("saysy             open Saysy (installs it first if needed)\nsaysy install     install or update Saysy\nsaysy uninstall   remove Saysy");
  process.exit(0);
}
// The installers open Saysy when they finish.
if (!installed()) process.exit(install());
process.exit(open());
