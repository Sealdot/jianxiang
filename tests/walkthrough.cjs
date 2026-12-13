const { chromium } = require('../web/node_modules/playwright-core');
const assert = require('node:assert/strict');
const { TEST_URL, TEST_KEY, SCREENSHOTS } = process.env;
const chrome = process.env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';

async function run() {
  const browser = await chromium.launch({ executablePath: chrome, headless: true });
  const page = await browser.newPage({ viewport: {width: 1100, height: 850}, locale: 'en-US', colorScheme: 'light' });
  const errors = [];
  page.setDefaultTimeout(7000);
  page.on('pageerror', error => errors.push(error.message));
  const snap = async name => {
    await page.evaluate(() => document.fonts.ready);
    if (SCREENSHOTS) await page.screenshot({path: SCREENSHOTS + '/' + name + '.png'});
    assert(await page.evaluate(() => document.body.scrollWidth <= innerWidth + 1), 'Horizontal overflow at ' + name);
  };
  try {
    const auth = await page.request.post(TEST_URL + '/api/pair', { data: {key: TEST_KEY, name:'Browser test'} });
    assert(auth.ok());
    await page.goto(TEST_URL);
    const input = page.locator('.quick-capture textarea');
    const hits = page.locator('.hit-main');
    await hits.nth(4).waitFor();
    assert.equal(await hits.count(), 5);
    await input.fill('Draft');
    await input.press('Shift+Enter');
    assert.equal(await input.inputValue(), 'Draft\n');
    await input.press('Escape');
    assert.equal(await input.inputValue(), 'Draft\n');
    await input.fill('\u300aThe Living River\u300b Return at low tide');
    const committed = page.waitForResponse(r => r.url().endsWith('/commits') && r.status() === 200);
    await input.press('Enter');
    await committed;
    await hits.filter({hasText:'low tide'}).first().waitFor();
    await page.reload();
    const first = hits.filter({hasText:'low tide'}).first();
    await first.locator('.cat-reading').waitFor();
    assert.equal(await hits.count(), 6);
    await snap('home');
    await page.setViewportSize({width:390, height:844});
    await snap('mobile');
    await page.setViewportSize({width:1100, height:850});
    await first.click();
    const related = page.locator('.decision-link').filter({hasText:'ferry'});
    await related.waitFor();
    await snap('related');
    await related.locator('.decision-buttons button').last().click();
    await related.waitFor({state:'detached'});
    await page.locator('.decision-bar button').last().click();
    await related.waitFor();
    await page.goto(TEST_URL + '/#all');
    await page.locator('.feed-pending').click();
    await page.locator('.feed-pending').waitFor({state:'detached'});
    await hits.filter({hasText:'blue field'}).waitFor();
    assert.equal(await hits.count(), 1);
    await hits.first().click();
    const options = page.locator('.decision-options button');
    await options.first().waitFor();
    await snap('sort');
    await options.nth(1).click();
    await page.locator('.decision-bar .cat-idea').waitFor();
    await page.locator('.decision-bar button').last().click();
    await page.locator('.decision-bar .cat-pending').waitFor();
    assert.deepEqual(errors, []);
  } catch (error) {
    console.error((await page.locator('body').innerText()).slice(0, 900), errors);
    if (SCREENSHOTS) await page.screenshot({path: SCREENSHOTS+'/error.png'});
    throw error;
  } finally { await browser.close(); }
}
run().catch(error => { console.error(error); process.exitCode = 1; });
