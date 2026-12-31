import { spawn } from "node:child_process";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";

const [origin, login, output, movie] = process.argv.slice(2);
const profile = await mkdtemp(join(tmpdir(), "chorus-browser-"));
const chrome = spawn("chromium", [
  "--headless", "--no-sandbox", "--disable-dev-shm-usage",
  "--disable-background-networking", "--disable-gpu",
  "--no-first-run", "--remote-debugging-port=9222",
  `--user-data-dir=${profile}`, "about:blank",
], { stdio: ["ignore", "ignore", "inherit"] });
const pause = duration => new Promise(resolve => setTimeout(resolve, duration));
async function waitFor(probe, description) {
  const deadline = Date.now() + 15_000;
  let result;
  do {
    try { if ((result = await probe())) return result; } catch (error) { result = error; }
    await pause(100);
  } while (Date.now() < deadline);
  throw new Error(`Did not see ${description}: ${result}`);
}

let socket;
try {
  const page = await waitFor(async () => {
    const response = await fetch("http://127.0.0.1:9222/json/list");
    return (await response.json()).find(target => target.type === "page");
  }, "Chromium CDP page");
  socket = new WebSocket(page.webSocketDebuggerUrl);
  await new Promise((resolve, reject) => {
    socket.addEventListener("open", resolve, { once: true });
    socket.addEventListener("error", reject, { once: true });
  });
  const pending = new Map();
  let sequence = 0;
  socket.addEventListener("message", ({ data }) => {
    const { id, result, error } = JSON.parse(data);
    const request = pending.get(id);
    if (!request) return;
    pending.delete(id);
    if (error) request.reject(new Error(error.message)); else request.resolve(result);
  });
  function call(method, params = {}) {
    const id = ++sequence;
    return new Promise((resolve, reject) => {
      pending.set(id, { resolve, reject });
      socket.send(JSON.stringify({ id, method, params }));
    });
  }
  async function evaluate(expression) {
    const value = await call("Runtime.evaluate", { expression, returnByValue: true });
    if (value.exceptionDetails) throw new Error(value.exceptionDetails.text);
    return value.result.value;
  }
  const visible = selector => `!!document.querySelector(${JSON.stringify(selector)})?.getClientRects().length`;
  await call("Page.enable");
  await call("Network.enable", { maxPostDataSize: 65536 });
  await call("Network.setExtraHTTPHeaders", {
    headers: { Authorization: "Basic " + Buffer.from(login).toString("base64") },
  });
  await call("Network.setBlockedURLs", { urls: ["https://*"] });

  const witness = {};
  const files = "#browser/video/" + encodeURIComponent(dirname(movie) + "/");
  const pages = [
    ["home", "", "#header"],
    ["files", files, ".browser-page .files .file"],
    ["movies", "#movies", ".region-content"],
    ["settings", "#settings/web", ".settings-form"],
  ];
  for (const [viewport, width, height] of [["desktop", 1365, 820], ["phone", 390, 844]]) {
    await call("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 1, mobile: viewport === "phone" });
    for (const theme of ["dark", "light"]) {
      await call("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: theme }] });
      for (const [name, hash, selector] of pages) {
        const url = new URL(origin + "/" + hash);
        url.searchParams.set("witness", `${viewport}-${theme}-${name}`);
        await call("Page.navigate", { url: String(url) });
        await waitFor(() => evaluate(`location.href === ${JSON.stringify(String(url))}
          && ${visible("#header")} && ${visible(selector)}
          && document.querySelector("#player-wrapper")?.textContent.includes(${JSON.stringify(basename(movie))})`),
          `${viewport} ${theme} ${name} with the fixture playing`);
        await pause(500);
        const id = `${viewport}-${theme}-${name}`;
        const visual = await evaluate(`({
          scheme: getComputedStyle(document.documentElement).colorScheme,
          dark: matchMedia("(prefers-color-scheme: dark)").matches,
          body: getComputedStyle(document.body).backgroundColor,
          viewport: innerWidth, content: document.documentElement.scrollWidth,
          player: document.querySelector("#player-wrapper")?.textContent.includes(${JSON.stringify(basename(movie))}),
          scroll: document.documentElement.scrollWidth > innerWidth
        })`);
        if (visual.dark !== (theme === "dark") || (visual.scheme === "dark") !== visual.dark || !visual.player || visual.scroll)
          throw new Error(`Unexpected ${id} state: ${JSON.stringify(visual)}`);
        const shot = await call("Page.captureScreenshot", { format: "png", captureBeyondViewport: false });
        await writeFile(join(output, id + ".png"), Buffer.from(shot.data, "base64"));
        witness[id] = visual;
        if (name === "files") {
          const filesStyle = await evaluate(`({
            separator: getComputedStyle(document.querySelector(".folder-layout .file")).borderBottomColor,
            pane: getComputedStyle(document.querySelector(".folder-layout .folders-pane")).backgroundColor,
            placeholder: getComputedStyle(document.querySelector('.folder-layout .file .thumb[style*="thumbnail_default.png"]')).backgroundBlendMode
          })`);
          const expected = theme === "dark"
            ? { separator: "rgb(67, 84, 104)", pane: visual.body, placeholder: "multiply" }
            : { separator: "rgb(238, 238, 238)", pane: "rgb(249, 249, 249)", placeholder: "normal" };
          if (JSON.stringify(filesStyle) !== JSON.stringify(expected))
            throw new Error(`Unexpected ${id} file styling: ${JSON.stringify(filesStyle)}`);
          witness[id].files = filesStyle;
          await evaluate('document.querySelector(".sort-toggle").click()');
          await waitFor(() => evaluate(visible(".sort-wrapper .dropdown-menu")), "open files sort menu");
          const menu = await call("Page.captureScreenshot", { format: "png", captureBeyondViewport: false });
          await writeFile(join(output, `${viewport}-${theme}-menu.png`), Buffer.from(menu.data, "base64"));
        }
      }
    }
  }
  await writeFile(join(output, "browser.json"), JSON.stringify(witness, null, 2) + "\n");

  async function checkPolling(saved, interval) {
    // The remote browser cannot reach Kodi's WebSocket. Reproduce that with a
    // closed port inside this guest, and seed only this disposable profile.
    const settings = { socketsPort: 19090, pollInterval: saved };
    const { identifier } = await call("Page.addScriptToEvaluateOnNewDocument", {
      source: `localStorage.setItem("config:app", "config:local");
        localStorage.setItem("config:app-config:local", JSON.stringify({
          id: "config:local", data: ${JSON.stringify(settings)}
        }));`,
    });
    await call("Page.navigate", { url: origin + "/?polling=" + interval });
    await waitFor(() => evaluate(`location.search === "?polling=${interval}"
      && window.Kodi?.kodiPolling?.timeout != null`), "HTTP fallback");
    await call("Page.removeScriptToEvaluateOnNewDocument", { identifier });
    const state = await evaluate("({ saved: config.getLocal('pollInterval'), interval: String(Kodi.kodiPolling.currentInterval) })");
    if (state.saved !== saved || state.interval !== String(interval))
      throw new Error(`Expected saved value '${saved}' and interval ${interval}: ${JSON.stringify(state)}`);
    await pause(500); // The first state refresh belongs to startup.

    const counts = {};
    const pings = [];
    const onRequest = ({ data }) => {
      const { method, params } = JSON.parse(data);
      if (method !== "Network.requestWillBeSent") return;
      const { request, timestamp } = params;
      const url = new URL(request.url);
      if (url.origin !== origin || url.pathname !== "/jsonrpc") return;
      const payload = JSON.parse(request.postData ?? url.searchParams.get("request") ?? "null");
      for (const { method } of (Array.isArray(payload) ? payload : payload ? [payload] : [])) {
        counts[method] = (counts[method] ?? 0) + 1;
        if (method === "JSONRPC.Ping") pings.push(timestamp);
      }
    };
    socket.addEventListener("message", onRequest);
    try {
      // Each refused connection emits another sockets:unavailable event.
      await evaluate(`for (let attempt = 0; attempt < 4; attempt++) Kodi.execute("state:ws:init")`);
      await pause(interval * 2.25);
    } finally {
      socket.removeEventListener("message", onRequest);
    }
    const spacing = (pings[1] - pings[0]) * 1000;
    if (pings.length !== 2 || Math.abs(spacing - interval) > 750 || counts["Application.GetProperties"] !== 2)
      throw new Error(`Expected one ${interval}ms polling chain: ${JSON.stringify({ counts, pings })}`);
    return { saved, interval, counts, spacing };
  }

  const polling = [await checkPolling("", 10_000), await checkPolling("5000", 5_000)];
  await writeFile(join(output, "polling.json"), JSON.stringify(polling, null, 2) + "\n");
} finally {
  socket?.close();
  const exited = new Promise(resolve => chrome.once("exit", resolve));
  chrome.kill();
  await Promise.race([exited, pause(1500)]);
  await rm(profile, { force: true, recursive: true });
}
