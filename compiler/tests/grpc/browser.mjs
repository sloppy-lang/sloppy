// The page in tests/grpc/browser, in a headless Chrome on a profile of its own, asking browser.slop's service from its own origin and from another
// site's, and printing what it read. test.sh runs it under `env -i` with only loopback to reach, and compares what it prints.
//
//   node browser.mjs SERVICE_PORT PAGE_PORT PROFILE_DIR      with CHROME the browser and PLAYWRIGHT_CORE where playwright-core is
import { createRequire } from "node:module";

const [service, other, profile] = process.argv.slice(2);
const { chromium } = createRequire(import.meta.url)(process.env.PLAYWRIGHT_CORE);
const browser = await chromium.launchPersistentContext(profile, {
  executablePath: process.env.CHROME,
  headless: true,
  // Nothing but these two names, so nothing it does by itself leaves the machine.
  args: ["--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1, EXCLUDE localhost", "--disable-background-networking", "--disable-component-update", "--no-first-run"],
});
const api = `http://127.0.0.1:${service}`;
for (const [name, at] of [["same origin", api], ["another site", `http://localhost:${other}`]]) {
  const page = await browser.newPage();
  const said = [];
  page.on("console", message => message.type() === "error" && said.push(message.text()));
  page.on("pageerror", error => said.push(error.message));
  await page.goto(`${at}/?api=${encodeURIComponent(api)}`);
  const lines = await page.evaluate(() => window.report);
  for (const line of lines) console.log(`${name}, ${line}`);
  for (const line of said) console.log(`${name}, the page said: ${line}`);
  await page.close();
}
await browser.close();
