// Run only against the operator's private copies. Keep Kodi's eventual paths
// in the copied database, never the temporary rehearsal paths.
import * as fs from "node:fs";
import { join, basename } from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const [root, original, music] = process.argv.slice(2);
const read = path => JSON.parse(fs.readFileSync(new URL(path, import.meta.url)));
const policy = read("../../../../data/config/media-center/library.json");
const settings = read("../../../../data/config/media-center/settings.json");
const cfg = {
  ...policy, databaseDirectory: root, indexedLibrary: join(settings.home, policy.library),
  inbox: join(root, policy.inbox), library: join(root, policy.library), work: join(root, policy.work),
};
const config = join(root, "rehearsal.json");
fs.writeFileSync(config, JSON.stringify(cfg), { flag: "wx", mode: 0o600 });
for (const folder of [cfg.inbox, cfg.library, cfg.work]) fs.mkdirSync(folder);
for (const kind of Object.keys(cfg.kinds))
  for (const folder of [cfg.inbox, cfg.library]) fs.mkdirSync(join(folder, kind));
function run(...args) {
  const result = spawnSync(process.execPath, [fileURLToPath(new URL("library.mjs", import.meta.url)), config, "migrate", ...args], { stdio: "inherit" });
  if (result.status !== 0) throw new Error("offline rehearsal stopped");
}
const file = join(root, settings.mediaDirectory, basename(original));
run("copy-music", music);
run("copy-movie", file, file.slice(0, -file.split(".").at(-1).length) + "nfo");
run("receive");
run("seed");
run("adopt-movie", original, basename(original));
