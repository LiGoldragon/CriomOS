import { spawn, spawnSync } from "node:child_process";
import * as fs from "node:fs";
import { createInterface } from "node:readline";
import { basename, dirname, extname, join } from "node:path";
import { plan, seed, migrateVideo } from "./video.mjs";

const [config, action, ...args] = process.argv.slice(2);
const cfg = JSON.parse(fs.readFileSync(config, "utf8"));
const { O_RDONLY, O_DIRECTORY, O_NOFOLLOW, O_NONBLOCK, COPYFILE_EXCL, COPYFILE_FICLONE, COPYFILE_FICLONE_FORCE } = fs.constants;
const fileMode = Number.parseInt(cfg.mediaMode, 8);
const dirMode = Number.parseInt(cfg.libraryMode, 8);
const diskPath = (root, kind) => join(root, kind);
const note = message => process.stderr.write(`media-center-library: ${message}\n`);

function segments(relative) {
  const names = relative.split("/");
  if (names.some(name => !name || name === "." || name === ".." || name.includes("\0") || name.startsWith(".")))
    throw new Error("invalid library-relative name");
  return names;
}

function kindOf(kind) {
  if (!Object.hasOwn(cfg.kinds, kind)) throw new Error("unknown library kind");
  return cfg.kinds[kind];
}

function validate(kind, relative) {
  const names = segments(relative);
  if (!kindOf(kind).extensions.includes(extname(names.at(-1)).toLowerCase()))
    throw new Error("file type is not playable in that kind");
  if (kindOf(kind).content === "tvshows" && names.length === 1) {
    const episode = /^(.+?)[ ._-]+S(\d+)E\d+/i.exec(relative);
    if (!episode) throw new Error("an episode needs a show and SxxExx");
    return segments(`${episode[1]}/Season ${episode[2]}/${relative}`);
  }
  return names;
}

function publish(kind, input, relative = basename(input), metadata, forceReflink = false) {
  validate(kind, relative);
  const inbox = diskPath(cfg.inbox, kind);
  const draft = fs.mkdtempSync(join(inbox, ".writing-"));
  try {
    const copy = COPYFILE_EXCL | (forceReflink ? COPYFILE_FICLONE_FORCE : COPYFILE_FICLONE);
    fs.copyFileSync(input, join(draft, "media"), copy);
    if (metadata) fs.copyFileSync(metadata, join(draft, "metadata"), COPYFILE_EXCL | COPYFILE_FICLONE);
    fs.writeFileSync(join(draft, "submission.json"), JSON.stringify({ relative, forceReflink }), { mode: 0o600 });
    // Close and sync the files before the directory becomes visible to the reader.
    for (const name of fs.readdirSync(draft)) {
      const fd = fs.openSync(join(draft, name), O_RDONLY);
      try { fs.fsyncSync(fd); } finally { fs.closeSync(fd); }
    }
    fs.renameSync(draft, join(inbox, basename(draft).replace(".writing-", "ready-")));
  } finally {
    fs.rmSync(draft, { recursive: true, force: true });
  }
}

const childPath = (fd, name) => `/proc/self/fd/${fd}/${name}`;
function withFile(fd, name, fn) {
  const file = fs.openSync(childPath(fd, name), O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
  try {
    if (!fs.fstatSync(file).isFile()) throw new Error("submission is not a regular file");
    return fn(`/proc/self/fd/${file}`, file);
  } finally { fs.closeSync(file); }
}

const xml = value => value.replace(/[<>&'"]/g, c => ({"<":"&lt;",">":"&gt;","&":"&amp;","'":"&apos;",'"':"&quot;"}[c]));
const cue = value => value.replace(/["\r\n]/g, "'");

function mkdir(target) {
  fs.mkdirSync(target, { recursive: true, mode: dirMode });
}

function unused(directory, stem, extension, sidecar) {
  for (let number = 1; ; number++) {
    const title = number === 1 ? stem : `${stem} (${number})`;
    if (!fs.existsSync(join(directory, title + extension)) &&
        (!sidecar || !fs.existsSync(join(directory, title + sidecar)))) return title;
  }
}

function finishFile(tmp, to, owner) {
  fs.chownSync(tmp, owner.uid, owner.gid);
  fs.chmodSync(tmp, fileMode);
  fs.linkSync(tmp, to);
}

function install(kind, relative, data, metadata, work, forceReflink) {
  const names = validate(kind, relative);
  const policy = kindOf(kind);
  const owner = fs.statSync(diskPath(cfg.library, kind));
  const input = names.pop();
  const extension = extname(input);
  const stem = input.slice(0, -extension.length);
  const root = diskPath(cfg.library, kind);
  let directory = join(root, ...names);
  mkdir(directory);

  const copy = join(work, "publish-media");
  fs.copyFileSync(data, copy, COPYFILE_EXCL | (forceReflink ? COPYFILE_FICLONE_FORCE : COPYFILE_FICLONE));

  if (policy.media === "audio" && extension.toLowerCase() === ".webm") {
    // Kodi's music scanner needs a tagged audio name and a cue for untagged WebM audio.
    const label = cue(stem.replace(/ \[[A-Za-z0-9_-]{11}\]$/, ""));
    let number = 1, title, song;
    for (;;) {
      title = number === 1 ? label : `${label} (${number})`;
      song = join(directory, title);
      try { fs.mkdirSync(song, { mode: dirMode }); break; }
      catch (error) { if (error.code !== "EEXIST") throw error; number++; }
    }
    fs.chownSync(song, owner.uid, owner.gid);
    const track = title + ".mka";
    const album = names.at(-1) ?? kind;
    const marker = join(work, "publish-metadata");
    fs.writeFileSync(marker,
      `PERFORMER "Various artists"\nTITLE "${cue(album)}"\nFILE "${cue(track)}" WAVE\n  TRACK 01 AUDIO\n    TITLE "${cue(title)}"\n    INDEX 01 00:00:00\n`);
    finishFile(copy, join(song, track), owner);
    finishFile(marker, join(song, title + ".cue"), owner);
    return;
  }

  const title = unused(directory, stem, extension, policy.content && ".nfo");
  if (policy.content) {
    const marker = join(work, "publish-metadata");
    if (metadata) fs.copyFileSync(metadata, marker, COPYFILE_EXCL);
    else if (policy.content === "movies")
      fs.writeFileSync(marker, `<movie><title>${xml(title)}</title></movie>\n`);
    else {
      const match = /S(\d+)E(\d+)/i.exec(stem);
      if (!match) throw new Error("episode name has no season and episode number");
      const series = join(root, names[0], "tvshow.nfo");
      if (!fs.existsSync(series)) {
        const seriesWork = join(work, "publish-show");
        fs.writeFileSync(seriesWork, `<tvshow><title>${xml(names[0])}</title></tvshow>\n`);
        finishFile(seriesWork, series, owner);
      }
      fs.writeFileSync(marker, `<episodedetails><title>${xml(title)}</title><season>${Number(match[1])}</season><episode>${Number(match[2])}</episode></episodedetails>\n`);
    }
    finishFile(marker, join(directory, title + ".nfo"), owner);
  }
  finishFile(copy, join(directory, title + extension), owner);
}

function ingest(kind, name) {
  const incoming = diskPath(cfg.inbox, kind);
  const job = fs.mkdtempSync(join(cfg.work, "receipt-"));
  const held = join(job, "input");
  try { fs.renameSync(join(incoming, name), held); }
  catch (error) {
    fs.rmdirSync(job);
    if (error.code !== "ENOENT") throw error;
    return false;
  }
  try {
    const fd = fs.openSync(job, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    try {
      if (name.startsWith("ready-") && fs.lstatSync(held).isDirectory()) {
        const envelope = fs.openSync(childPath(fd, "input"), O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
        try {
          const manifest = withFile(envelope, "submission.json", (_, file) =>
            JSON.parse(fs.readFileSync(file, "utf8")));
          withFile(envelope, "media", data => {
            if (fs.existsSync(childPath(envelope, "metadata")))
              withFile(envelope, "metadata", metadata => install(kind, manifest.relative, data, metadata, job, manifest.forceReflink === true));
            else install(kind, manifest.relative, data, undefined, job, manifest.forceReflink === true);
          });
        } finally { fs.closeSync(envelope); }
      } else {
        withFile(fd, "input", data => install(kind, name, data, undefined, job, false));
      }
    } finally { fs.closeSync(fd); }
    fs.rmSync(job, { recursive: true });
    return true;
  } catch (error) {
    // Leave the original available to the administrator; it was not accepted.
    note(`submission retained in receipt ${basename(job)}: ${error.code ?? error.message}`);
    return false;
  }
}

function holdsPlayable(directory, policy) {
  for (const item of fs.readdirSync(directory, { withFileTypes: true })) {
    if (item.name.startsWith(".")) continue;
    if (item.isFile() && policy.extensions.includes(extname(item.name).toLowerCase())) return true;
    if (item.isDirectory() && holdsPlayable(join(directory, item.name), policy)) return true;
  }
  return false;
}

function watch(paths, events, recursive, receive, ready = () => {}) {
  const child = spawn("inotifywait", [
    "--monitor", "--event", events, ...(recursive ? ["--recursive"] : []),
    "--no-newline", "--format", "%e%0%w%0%f%0", ...paths,
  ], { env: { ...process.env, LC_ALL: "C" } });
  child.once("exit", () => process.exit(1));
  const diagnostics = createInterface({ input: child.stderr });
  diagnostics.on("line", line => { if (line === "Watches established.") ready(); });
  let pieces = [], rest = "";
  child.stdout.setEncoding("utf8");
  child.stdout.on("data", chunk => {
    rest += chunk;
    let end;
    while ((end = rest.indexOf("\0")) >= 0) {
      pieces.push(rest.slice(0, end));
      rest = rest.slice(end + 1);
      if (pieces.length === 3) {
        receive(...pieces);
        pieces = [];
      }
    }
  });
  return child;
}

function serve() {
  // One operation in progress per Kodi scanner. A burst coalesces into one
  // more complete pass, including files received during the current pass.
  const pending = new Set();
  const active = new Map();
  function pump() {
    if (socket?.readyState !== WebSocket.OPEN) return;
    for (const method of pending) {
      const [library, operation] = method.split(".");
      if (active.has(library)) continue;
      pending.delete(method);
      active.set(library, operation);
      rpc(method, method === "AudioLibrary.Scan"
        ? { directory: diskPath(cfg.library, "Music") + "/", showdialogs: false }
        : { showdialogs: false });
    }
  }
  function enqueue(method) {
    pending.add(method);
    pump();
  }
  const kinds = Object.keys(cfg.kinds);
  let socket, last = new Map(), rpcId = 0;
  function rpc(method, params = {}) {
    if (socket?.readyState === WebSocket.OPEN)
      socket.send(JSON.stringify({ jsonrpc: "2.0", id: ++rpcId, method, params }));
  }
  function menu() {
    if (socket?.readyState !== WebSocket.OPEN) return;
    const actions = [];
    for (const [kind, policy] of Object.entries(cfg.kinds)) {
      const present = holdsPlayable(diskPath(cfg.library, kind), policy);
      if (last.get(kind) === present) continue;
      last.set(kind, present);
      actions.push(`Skin.${present ? "Reset" : "SetBool"}(${policy.menu})`);
    }
    for (const action of actions) {
      const sent = spawnSync(cfg.kodiSend, ["--host", "127.0.0.1", "--port", String(cfg.eventPort), "--action", action], { stdio: "ignore" });
      if (sent.status !== 0) last.clear();
    }
  }
  function scan(kind) {
    if (kindOf(kind).media === "files") return;
    enqueue(kindOf(kind).media === "audio" ? "AudioLibrary.Scan" : "VideoLibrary.Scan");
  }
  function connect() {
    if (socket && socket.readyState < WebSocket.CLOSING) return;
    socket = new WebSocket(`ws://127.0.0.1:${cfg.localPort}/jsonrpc`);
    socket.addEventListener("error", () => {});
    socket.addEventListener("message", event => {
      const reply = JSON.parse(event.data);
      if (reply.error) note("Kodi rejected a library request: " + reply.error.code);
      if (!reply.method) return;
      const [library, notification] = reply.method.split(".");
      if (notification === "OnScanFinished" || notification === "OnCleanFinished") {
        active.delete(library);
        menu();
        pump();
      }
      if (reply.method === "GUI.OnScreensaverDeactivated") menu();
    });
    socket.addEventListener("open", () => {
      active.clear();
      last = new Map();
      menu();
      enqueue("AudioLibrary.Scan");
      enqueue("VideoLibrary.Scan");
    });
  }
  function receive(kind, name) {
    if (!Object.hasOwn(cfg.kinds, kind) || !name || name.startsWith(".")) return;
    if (!name.startsWith("ready-") && !kindOf(kind).extensions.includes(extname(name).toLowerCase())) return;
    if (ingest(kind, name)) { menu(); scan(kind); }
  }

  watch(kinds.map(kind => diskPath(cfg.inbox, kind)), "moved_to,close_write", false,
    (event, directory, name) => { if (event.includes("MOVED_TO") || !event.includes("ISDIR")) receive(basename(directory), name); },
    () => {
      for (const kind of kinds)
        for (const name of fs.readdirSync(diskPath(cfg.inbox, kind)))
          if (name.startsWith("ready-")) receive(kind, name);
    });
  watch(kinds.map(kind => diskPath(cfg.library, kind)), "delete,moved_from", true,
    (_, directory) => {
      menu();
      const kind = directory.slice(cfg.library.length + 1).split("/")[0];
      if (!Object.hasOwn(cfg.kinds, kind) || kindOf(kind).media === "files") return;
      enqueue(kindOf(kind).media === "audio" ? "AudioLibrary.Clean" : "VideoLibrary.Clean");
    });
  // Kodi creates and updates its log as its local servers come up. A failed
  // first connection waits for another filesystem event, not a timer.
  watch([cfg.kodiLogDirectory], "create,modify,moved_to", false,
    (_, __, name) => { if (name === "kodi.log") connect(); }, connect);
}

async function migrate(mode, ...values) {
  if (mode === "receive") {
    for (const kind of Object.keys(cfg.kinds))
      for (const name of fs.readdirSync(diskPath(cfg.inbox, kind)))
        if (name.startsWith("ready-") && !ingest(kind, name)) throw new Error("receipt failed");
  } else if (mode === "seed") {
    await seed(cfg, plan(cfg));
  } else if (mode === "copy-music") {
    const [source] = values;
    for (const directory of fs.readdirSync(source, { recursive: true, withFileTypes: true })) {
      if (!directory.isFile() || !kindOf("Music").extensions.includes(extname(directory.name).toLowerCase())) continue;
      const parts = directory.parentPath.slice(source.length).split("/").filter(Boolean);
      publish("Music", join(directory.parentPath, directory.name), [...parts, directory.name].join("/"), undefined, true);
    }
  } else if (mode === "copy-movie") {
    const [file, metadata] = values;
    publish("Movies", file, basename(file), metadata, true);
  } else if (mode === "adopt-movie") {
    const [oldFile, relative] = values;
    const newFile = join(diskPath(cfg.library, "Movies"), ...validate("Movies", relative));
    await migrateVideo(cfg, oldFile, newFile);
  } else throw new Error("choose copy-music SOURCE, copy-movie FILE [NFO], or adopt-movie OLD-FILE NEW-RELATIVE");
}

try {
  if (action === "submit") {
    const [kind, input, relative] = args;
    publish(kind, input, relative);
  }
  else if (action === "serve") serve();
  else if (action === "seed") await seed(cfg, plan(cfg));
  else if (action === "migrate") await migrate(...args);
  else throw new Error("unknown library operation");
} catch (error) {
  note(error.code ?? error.message);
  process.exitCode = 1;
}
