// Operator's isolated rehearsal only. No live profile, network, display or sound.
import { spawn } from "node:child_process";
import { once } from "node:events";
import { DatabaseSync } from "node:sqlite";
import * as fs from "node:fs";
import { join, dirname } from "node:path";
import assert from "node:assert/strict";

const [configuration] = process.argv.slice(2);
const cfg = JSON.parse(fs.readFileSync(configuration));
const home = process.env.HOME;
const profile = join(home, ".kodi");
const user = join(profile, "userdata");
const file = join(user, "Database", `MyVideos${cfg.videoDatabaseVersion}.db`);
assert.equal(join(home, cfg.library.split("/").at(-1)), cfg.indexedLibrary);
assert.notEqual(fs.readlinkSync("/proc/self/ns/net"), process.env.HOST_NET_NAMESPACE);
assert.ok(process.env.HOST_NET_NAMESPACE);
const sources = media => Object.entries(cfg.kinds).filter(([, p]) => p.media === media)
  .map(([name]) => `<source><name>${name}</name><path pathversion="1">${cfg.indexedLibrary}/${name}/</path></source>`).join("");
const xml =
  `<sources><video>${sources("video")}${sources("files")}</video><music>${sources("audio")}</music></sources>`;
const sourcesPath = join(user, "sources.xml");
if (fs.existsSync(sourcesPath)) assert.equal(fs.readFileSync(sourcesPath,"utf8"), xml);
else fs.writeFileSync(sourcesPath, xml, { flag: "wx" });
const log = join(profile, "temp");
fs.mkdirSync(log, { recursive: true });
function state() {
  const db = new DatabaseSync(file, { readOnly: true });
  try {
    const rows = db.prepare(`SELECT idMovie, idFile, playCount, lastPlayed, strPath
      FROM movie JOIN files USING(idFile) JOIN path USING(idPath)`).all();
    assert.equal(rows.length, 1);
    assert.equal(rows[0].strPath, join(cfg.indexedLibrary, "Movies") + "/");
    const marks = db.prepare("SELECT timeInSeconds,totalTimeInSeconds,type FROM bookmark WHERE idFile=?").all(rows[0].idFile);
    assert.equal(db.prepare("PRAGMA integrity_check").get().integrity_check, "ok");
    return JSON.stringify([rows, marks]);
  } finally { db.close(); }
}
const before = state();
async function trial(pass) {
  const child = spawn("dbus-run-session", ["--", "cage", "--", "kodi", "--standalone"], {
    env: { ...process.env, WLR_BACKENDS:"headless", WLR_RENDERER:"pixman", WLR_LIBINPUT_NO_DEVICES:"1",
      LIBGL_ALWAYS_SOFTWARE:"1", KODI_AE_SINK:"NULL" }, stdio:"ignore",
  });
  const exit = once(child, "exit");
  let id = 0, socket;
  const pending = new Map();
  const connecting = new Promise((resolve, reject) => {
    function connect() {
      if (socket && socket.readyState < WebSocket.CLOSING) return;
      socket = new WebSocket("ws://127.0.0.1:9090/jsonrpc");
      socket.onerror = () => {};
      socket.onopen = () => resolve(socket);
    }
    const listener = fs.watch(log, (_, name) => { if (name === "kodi.log") connect(); });
    exit.then(() => { listener.close(); reject(new Error("headless session ended before readiness")); });
    connect();
  });
  const ws = await connecting;
  ws.onmessage = event => {
    const msg = JSON.parse(event.data);
    const key = msg.method ?? msg.id;
    const done = pending.get(key);
    if (done) {
      pending.delete(key);
      if (msg.error) done.reject(new Error("RPC error " + msg.error.code));
      else done.resolve(msg.result);
    }
  };
  const wait = key => new Promise((resolve,reject) => pending.set(key, { resolve, reject }));
  function rpc(method, params = {}) {
    const answer = wait(++id);
    ws.send(JSON.stringify({ jsonrpc:"2.0", id, method, params }));
    return answer;
  }
  console.log("isolated Kodi ready", pass);
  for (const media of ["VideoLibrary", "AudioLibrary"]) {
    const finished = wait(media + ".OnScanFinished");
    await rpc(media + ".Scan", media === "AudioLibrary"
      ? { directory:join(cfg.indexedLibrary, "Music") + "/", showdialogs:false }
      : { showdialogs:false });
    await finished;
    console.log(media, "scan finished");
  }
  const movies = (await rpc("VideoLibrary.GetMovies", { properties:["file","playcount","lastplayed","resume"] })).movies ?? [];
  const songs = (await rpc("AudioLibrary.GetSongs", { properties:["file","title"] })).songs ?? [];
  console.log("movies", movies.length, "songs", songs.length, "unique paths", new Set(songs.map(song => song.file)).size);
  assert.equal(movies.length, 1);
  assert.equal(movies[0].movieid, JSON.parse(before)[0][0].idMovie);
  assert.equal(songs.length, 47);
  assert.equal(new Set(songs.map(song => song.file)).size, songs.length);
  assert.ok(songs.every(song => song.title && song.file.startsWith(join(cfg.indexedLibrary,"Music") + "/")));
  assert.deepEqual(await rpc("Player.GetActivePlayers"), []);
  await rpc("Application.Quit");
  await exit;
  assert.equal(state(), before);
  console.log("watch state, identity, integrity and silence verified", pass);
}
for (const pass of ["first", "restart"]) await trial(pass);
