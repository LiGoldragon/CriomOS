import { DatabaseSync, backup } from "node:sqlite";
import * as fs from "node:fs";
import { join, dirname, basename } from "node:path";

export function plan(cfg) {
  return Object.entries(cfg.kinds).filter(([, kind]) => kind.content).map(([name, kind]) =>
    [join(cfg.indexedLibrary ?? cfg.library, name) + "/", kind.content, cfg.localScraper, kind.recursion]);
}

function check(db, version) {
  if (db.prepare("SELECT idVersion FROM version").get()?.idVersion !== version ||
      db.prepare("PRAGMA integrity_check").get().integrity_check !== "ok")
    throw new Error("unexpected or damaged video database");
}

// Invoked only offline, as the profile owner. Keep each original beside its
// replacement. No WAL or journal can accompany a single-file exchange.
async function edit(cfg, change) {
  const path = join(cfg.databaseDirectory, `MyVideos${cfg.videoDatabaseVersion}.db`);
  if (!fs.existsSync(path)) return false;
  for (const suffix of ["-wal", "-shm", "-journal"])
    if (fs.existsSync(path + suffix)) throw new Error("video database needs offline recovery");
  const folder = fs.mkdtempSync(path + ".before-");
  const draft = join(folder, "candidate");
  const original = new DatabaseSync(path, { readOnly: true });
  try {
    check(original, cfg.videoDatabaseVersion);
    await backup(original, draft);
  } finally { original.close(); }
  const db = new DatabaseSync(draft);
  let changed;
  try {
    db.exec("BEGIN IMMEDIATE");
    changed = change(db);
    db.exec("COMMIT");
    check(db, cfg.videoDatabaseVersion);
  } finally { db.close(); }
  if (changed) {
    fs.chmodSync(draft, fs.statSync(path).mode);
    fs.linkSync(path, join(folder, basename(path)));
    fs.renameSync(draft, path);
  } else {
    fs.unlinkSync(draft);
    fs.rmdirSync(folder);
  }
  return changed;
}

export function seed(cfg, paths) {
  return edit(cfg, db => {
    const insert = db.prepare(`INSERT INTO path
      (strPath,strContent,strScraper,scanRecursive,useFolderNames,strSettings,noUpdate,exclude,allAudio)
      SELECT ?,?,?,?,0,'',0,0,0 WHERE NOT EXISTS (SELECT 1 FROM path WHERE strPath=?)`);
    let count = 0;
    for (const row of paths) count += insert.run(...row, row[0]).changes;
    return count;
  });
}

export async function migrateVideo(cfg, oldFile, newFile) {
  if (!fs.statSync(newFile).isFile()) throw new Error("movie has not been received");
  const destination = join(cfg.indexedLibrary ?? cfg.library, newFile.slice(cfg.library.length));
  const changed = await edit(cfg, db => {
    const row = db.prepare(`SELECT files.idFile, movie.idMovie FROM files
      JOIN path USING(idPath) JOIN movie USING(idFile) WHERE strPath=? AND strFilename=?`)
      .get(dirname(oldFile) + "/", basename(oldFile));
    if (!row) throw new Error("no indexed original movie");
    const target = db.prepare("SELECT idPath FROM path WHERE strPath=?").get(dirname(destination) + "/");
    if (!target) throw new Error("seed the destination first");
    // Adoption alone retires the former movie source. Startup never updates it.
    db.prepare("UPDATE path SET exclude=1, noUpdate=1 WHERE strPath=? AND strContent=?")
      .run(dirname(oldFile) + "/", cfg.kinds.Movies.content);
    db.prepare("UPDATE files SET idPath=?, strFilename=? WHERE idFile=?")
      .run(target.idPath, basename(newFile), row.idFile);
    db.prepare("UPDATE movie SET c22=?, c23=? WHERE idMovie=?")
      .run(destination, target.idPath, row.idMovie);
    return true;
  });
  if (!changed) throw new Error("no video database to migrate");
}
