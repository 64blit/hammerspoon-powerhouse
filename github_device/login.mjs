// Enter a GitHub device code on github.com/login/device and authorize it.
// Usage: node login.mjs ABCD1234 [--no-authorize]
// Uses its own browser profile, so it never touches your main browser or other instances.
// Exit codes: 0 authorized (or stopped before Authorize), 1 error, 2 code rejected, 3 sign-in timeout.
import { chromium } from "playwright-core";
import { homedir } from "node:os";
import { existsSync } from "node:fs";

const code = (process.argv[2] || "").toUpperCase().replace("-", "");
if (!/^[A-Z0-9]{8}$/.test(code)) { console.error("usage: login.mjs XXXX-XXXX"); process.exit(1); }
const authorize = !process.argv.includes("--no-authorize");

const browserPath = process.env.GITHUB_DEVICE_BROWSER ||
  ["/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
   "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"].find(existsSync);
const profile = `${homedir()}/Library/Application Support/hammerspoon-github-device`;

const ctx = await chromium.launchPersistentContext(profile, {
  executablePath: browserPath, headless: false, viewport: null,
});
const page = ctx.pages()[0] || await ctx.newPage();
const done = async (msg, rc) => { console.log(msg); await ctx.close(); process.exit(rc); };

try {
  await page.goto("https://github.com/login/device?skip_account_picker=true");
  // Signed out: GitHub shows its login page first. The user signs in once; the profile keeps it.
  if (!(await page.locator("#user-code-0").count())) {
    console.log("SIGNIN");
    await page.locator("#user-code-0").waitFor({ timeout: 300_000 })
      .catch(() => done("Sign-in timed out", 3));
  }
  const slots = [0, 1, 2, 3, 5, 6, 7, 8]; // slot 4 holds the fixed dash
  for (let i = 0; i < 8; i++) await page.fill(`#user-code-${slots[i]}`, code[i]);
  await page.click("input[name=commit]");

  const btn = page.getByRole("button", { name: /^Authorize/ });
  await btn.waitFor({ timeout: 20_000 })
    .catch(() => done(`GitHub rejected the code ${code} (${page.url()})`, 2));
  if (!authorize) await done("READY (stopped before Authorize)", 0);

  await btn.click(); // Playwright waits until GitHub enables the button
  await btn.waitFor({ state: "detached", timeout: 30_000 });
  await done("AUTHORIZED", 0);
} catch (e) {
  await done(`ERROR ${e.message.split("\n")[0]}`, 1);
}
