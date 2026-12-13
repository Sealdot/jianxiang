// Run against a production build, in a fresh isolated profile. Every request
// is fulfilled from disk or rejected. It never talks to a user's library.
import { chromium } from "playwright-core";
import assert from "node:assert/strict";
import { resolve } from "node:path";
import { readFile } from "node:fs/promises";

const [dist = "dist", evidence = "."] = process.argv.slice(2);


const chrome = process.env.JX_CHROME || "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const browser = await chromium.launch({headless:true, executablePath:chrome,
  args:["--disable-sync","--disable-background-networking","--no-first-run"]});
const context = await browser.newContext({viewport:{width:1280,height:900},locale:"en-US",
  serviceWorkers:"block"});
const errors = [];
const writes = [];
const page = await context.newPage();
page.setDefaultTimeout(6000);
page.on("pageerror", e => errors.push(e.message));
await context.route("**/*", async route => {
  const u = new URL(route.request().url());
  if (u.origin !== "https://jx.invalid") return route.abort();
  if (u.pathname.startsWith("/api/")) {
    if (route.request().method() !== "GET") writes.push(u.pathname);
    return route.fulfill({status:401,json:{detail:"Local only"}});
  }
  if (u.pathname !== "/" && !u.pathname.startsWith("/assets/")) return route.abort();
  const file = u.pathname === "/" ? "index.html" : u.pathname.slice(1);
  await route.fulfill({body:await readFile(resolve(dist,file)),contentType:
    file.endsWith(".js") ? "text/javascript" : file.endsWith(".css") ? "text/css" : "text/html"});
});
const form = page.locator("form.quick-capture");
const input = form.locator("textarea");
const rows = page.locator(".hit-main");
const headline = text => {
  const letters = Array.from(text.replace(/^(?:Idea|Plan)[:\uff1a]/i,"").trim().split(/[\u3002\uff01\uff1f\uff0c,]/)[0]);
  return letters.length > 40 ? letters.slice(0,39).join("")+"…" : letters.join("");
};
const row = text => rows.filter({hasText:headline(text)}).first();
const button = (name, scope = page) => scope.getByRole("button",{name,exact:true});
const shot = async name => page.screenshot({path:resolve(evidence,"offline-" + name + ".png"),fullPage:true});
const category = async (name, selector = ".decision-panel") => page.locator(selector+" .cat-"+name).first().waitFor();
const capture = async (text,category) => {
  await input.fill(text);
  await input.press("Enter");
  await row(text).locator(".cat-"+category).waitFor();
  assert.equal(await input.inputValue(),"");
};
const back = async () => page.locator("main .back").first().click();
const home = async () => page.locator(".jx-brand").click();
const noOverflow = async () => assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1));
const waiting = "Try the north bank next time. The evening light is better.";
const bookA = "Reading 《Along the River》 reminded me of Dad. Walk the old bridge together.";
const bookB = "《Along the River》, page 42. Water beneath the bridge.";
const reference = "https://example.invalid/trails";
const idea = "Idea: Collect a walking map for each season";
const plan = "Plan: Head to the river on Saturday";
const mentioned = "Borrow a copy of Along the River";
try {
  await page.goto("https://jx.invalid/");
  await input.waitFor();
  assert.equal(await page.locator(".sidebar,.crumb").count(),0);
  assert(await input.evaluate(el => el === document.activeElement));
  await input.fill(waiting);
  await input.dispatchEvent("compositionstart");
  await input.dispatchEvent("keydown",{key:"Enter",isComposing:true});
  await input.dispatchEvent("compositionend");
  assert.equal(await rows.count(),0);
  assert.equal(await input.inputValue(),waiting);
  await input.press("Shift+Enter");
  assert.equal(await input.inputValue(),waiting+"\n");
  await input.press("Escape");
  await page.reload();
  await input.waitFor();
  assert.equal(await input.inputValue(),waiting+"\n");
  console.log("PASS initial focus, IME, Shift+Enter, Esc and draft recovery");
  await capture(reference,"reference");
  await capture(idea,"idea");
  await capture(plan,"plan");
  await capture(bookB,"reading");
  await capture(waiting,"pending");
  await capture(bookA,"reading");
  assert.equal(await row(plan).locator("strong").innerText(),headline(plan));
  assert.equal(await row(idea).locator("strong").innerText(),headline(idea));
  assert.equal(await row(waiting).locator("strong").innerText(),headline(waiting));
  await row(bookA).getByText("Linked",{exact:true}).waitFor();
  await noOverflow();
  await shot("timeline");
  await page.setViewportSize({width:390,height:844});
  await noOverflow();
  await shot("mobile");
  await row(bookA).click();
  await category("reading");
  await page.locator(".decision-link").filter({hasText:bookB.split(/[,，]/)[0]}).first().waitFor();
  await noOverflow();
  await shot("detail");
  await button("Unlink").click();
  await button("Undo").waitFor();
  assert.equal(await page.locator(".decision-link").filter({hasText:bookB.split(/[,，]/)[0]}).count(),0);
  await button("Undo").click();
  await page.locator(".decision-link").filter({hasText:bookB.split(/[,，]/)[0]}).waitFor();
  await back();
  await row(bookA).waitFor();
  console.log("PASS timeline, local categories, desktop/mobile layout, same-book match and undo");
  await page.setViewportSize({width:1280,height:900});
  await capture(mentioned,"pending");
  await row(mentioned).click();
  await button("Confirm link").first().click();
  await page.locator(".decision-link").filter({hasText:"You confirmed"}).waitFor();
  const suggested = page.locator(".decision-link").filter({has:button(bookB.split(/[,，]/)[0])});
  await button("Dismiss",suggested).click();
  await suggested.waitFor({state:"detached"});
  await page.reload();
  await page.locator(".decision-link").filter({hasText:"You confirmed"}).waitFor();
  assert.equal(await suggested.count(),0);
  await back();
  await capture("《Rivers》 and 《Mountains》","pending");
  await page.locator(".feed-pending").click();
  await page.getByRole("heading",{name:"To sort",exact:true}).waitFor();
  await row(waiting).waitFor();
  assert.equal(await rows.count(),3);
  await row(waiting).click();
  await category("pending");
  await button("Plan",page.locator(".decision-options")).click();
  await category("plan");
  await button("Undo").click();
  await category("pending");
  await button("Keep as is",page.locator(".decision-options")).click();
  await category("keep");
  await page.reload();
  await category("keep");
  assert.equal(await page.locator(".item-part .verbatim").textContent(),waiting);
  await back();
  await rows.first().waitFor();
  assert.equal(await row(waiting).count(),0);
  assert.equal(await rows.count(),2);
  console.log("PASS pending filter, manual override, original integrity, weak link confirmation and dismissal");
  await home();
  await row(waiting).locator(".cat-keep").waitFor();
  await page.locator(".hit-row").filter({hasText:headline(waiting)}).locator(".star-btn").click();
  await page.locator(".star-btn.starred").waitFor();
  await page.locator(".feed-controls button").first().click();
  await page.getByRole("heading",{name:"Starred",exact:true}).waitFor();
  await row(waiting).waitFor();
  assert.equal(await rows.count(),1);
  await home();
  await form.locator('input[type="file"]').setInputFiles({name:"maps.pdf",mimeType:"application/pdf",buffer:Buffer.from("%PDF-1.5\n%%EOF")});
  await button("Save",form).click();
  await row("maps.pdf").locator(".cat-reference").waitFor();
  await page.locator(".searchbox input").fill("maps");
  await page.waitForURL(/#search$/);
  await page.getByRole("heading",{name:"Search results",exact:true}).waitFor();
  await row("maps.pdf").waitFor();
  assert.equal(await rows.count(),1);
  await page.locator(".searchbox input").press("Escape");
  await row(waiting).waitFor();
  await page.locator(".jx-menu summary").click();
  await page.locator(".jx-popover").waitFor();
  await button("Books and cards").click();
  await page.waitForURL(/#shelf$/);
  await home();
  await row(waiting).waitFor();
  assert.deepEqual(errors,[]);
  assert.deepEqual(writes,[]);
  console.log("PASS star, attachment, search, secondary views and no service writes");
} catch (error) {
  await shot("failure");
  console.log("BROWSER ERRORS",errors,await page.locator("body").innerText());
  throw error;
} finally {
  await browser.close();
}
