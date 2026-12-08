// Two devices running the same whole-app build, syncing through the platform.
// Needs a build with a /todos page served at :4310 (priv/serve.mjs), the sync
// platform on :4000 with the app registered for that origin, and USERS, a
// JSON file {run, password} of a platform user one-<run>@example.com.
//   PW_CORE=<playwright-core dir> CHROME=<chromium> USERS=users.json node sync_check.mjs
import { createRequire } from "node:module";
import { readFileSync } from "node:fs";
const require = createRequire(import.meta.url);
const { chromium } = require(process.env.PW_CORE);
const { run, password } = JSON.parse(readFileSync(process.env.USERS, "utf8"));
const APP = "http://localhost:4310", PLATFORM = "http://localhost:4000";
const errors = [];
const check = (label, ok) => { console.log(`${ok ? "ok  " : "FAIL"} ${label}`); if (!ok) process.exitCode = 1; };
const browser = await chromium.launch({ executablePath: process.env.CHROME, headless: true });
const setHosting = async (level) => (await fetch(`${PLATFORM}/api/apps/my-first-app`, { method: "PATCH", headers: { "content-type": "application/json", authorization: "Bearer dev-platform-key" }, body: JSON.stringify({ hosting: level }) })).status;

const device = async (name) => {
  const ctx = await browser.newContext();
  const page = await ctx.newPage();
  page.on("pageerror", (e) => errors.push(`${name}: ${e.message}`));
  page.on("console", (m) => { if (m.type() === "error") errors.push(`${name}: ${m.text().slice(0, 200)}`); });
  // Sign in on the platform, then let it hand this device to the app.
  await page.goto(`${PLATFORM}/users/log-in`);
  await page.waitForSelector("[data-phx-main].phx-connected");
  await page.fill("#login_form_password input[type=email]", `one-${run}@example.com`);
  await page.fill("#login_form_password input[type=password]", password);
  await Promise.all([page.waitForURL((u) => !u.pathname.includes("log-in")), page.click("#login_form_password button[name]")]);
  await page.goto(`${PLATFORM}/connect/my-first-app`);
  await page.waitForURL((u) => u.origin === APP, { timeout: 30000 });
  await page.waitForFunction(() => document.querySelector("#app")?.contentDocument?.body?.innerText.length > 0, null, { timeout: 240000 });
  const d = { name, ctx, page };
  d.frame = () => page.frames().find((f) => f !== page.mainFrame());
  d.go = async (path) => {
    await page.evaluate((p) => { document.querySelector("#app").contentWindow.location.assign(p); }, path);
    await page.waitForFunction((p) => { const w = document.querySelector("#app").contentWindow; return w.location.pathname === p && w.document.readyState === "complete"; }, path, { timeout: 60000 });
  };
  d.pill = () => page.evaluate(() => ({ ...document.querySelector("#phoenix-browser-sync")?.dataset }));
  d.has = (title, ms = 60000) => page.waitForFunction((t) => document.querySelector("#app")?.contentDocument?.body?.innerText.includes(t), title, { timeout: ms }).then(() => true, () => false);
  d.add = async (title) => {
    await d.go("/todos/new");
    const f = d.frame();
    await f.waitForSelector("input[name='todo[title]']", { timeout: 60000 });
    await f.fill("input[name='todo[title]']", title);
    await f.click("button:has-text('Save')");
    await f.waitForFunction((t) => document.body.innerText.includes(t) && !document.querySelector("input[name='todo[title]']"), title, { timeout: 60000 });
  };
  return d;
};

try {
  check("platform sets hosting to relay", (await setHosting("relay")) === 200);
  const a = await device("A"), b = await device("B");
  check("the address no longer carries the token", !(await a.page.evaluate(() => location.hash.includes("sync="))));
  await a.go("/todos"); await b.go("/todos");
  await a.page.waitForFunction(() => document.querySelector("#phoenix-browser-sync")?.dataset.peers === "1", null, { timeout: 60000 });
  check("two devices signed in through the platform find each other", (await a.pill()).state === "syncing");
  const tag = Date.now().toString(36).slice(-4);
  await a.add(`From A ${tag}`);
  check("a todo written on A appears on B", await b.has(`From A ${tag}`));
  await b.add(`From B ${tag}`);
  check("and one written on B appears on A", await a.has(`From B ${tag}`));

  check("platform sets hosting to log", (await setHosting("log")) === 200);
  await a.page.waitForTimeout(40000);
  await a.ctx.close(); await b.ctx.close();
  const c = await device("C");
  // What the log holds arrives while the first page loads, and the page is
  // reloaded to show it: look once the database has both devices' changes.
  await c.page.waitForFunction(async () => {
    const f = document.querySelector("#app").contentWindow;
    const s = await (await f.fetch("/_sync/status")).json().catch(() => null);
    return s && Object.keys(s[0].sync.vector).length >= 2;
  }, null, { timeout: 90000, polling: 1000 });
  await c.go("/todos");
  const got = (await c.has(`From A ${tag}`, 90000)) && (await c.has(`From B ${tag}`, 30000));
  check("with both closed, a third device gets everything from the platform's log", got && (await c.pill()).peers === "0");
} catch (e) { console.log("FAILED:", e.message.slice(0, 500)); process.exitCode = 1; }
console.log("errors:", errors.slice(0, 8));
await browser.close();
