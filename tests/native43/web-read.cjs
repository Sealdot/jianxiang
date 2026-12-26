const { chromium } = require('../../web/node_modules/playwright-core');
const assert = require('node:assert/strict');
const { JX_ACCEPT_URL: url, TEST_KEY, TEST_ID, TEST_TEXT, CHROME_PATH } = process.env;

async function main() {
  assert.match(url, /^http:\/\/127\.0\.0\.1:\d+$/);
  const browser = await chromium.launch({
    executablePath: CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    headless: true
  });
  try {
    const page = await browser.newPage({ locale: 'en-US' });
    const result = await page.request.post(url + '/api/pair', {data: {key: TEST_KEY, name: 'Web reader'}});
    assert(result.ok());
    const loaded = page.waitForResponse(r => r.url().startsWith(url + '/api/search') && r.ok());
    await page.goto(url);
    const {items} = await (await loaded).json();
    assert.deepEqual(items.map(item => item.id), [TEST_ID]);
    await page.locator('.hit-main').filter({hasText: TEST_TEXT}).first().waitFor({timeout: 9000});
    console.log('PASS Authenticated browser shows original text and record ID matches');
  } finally {
    await browser.close();
  }
}
main().catch(error => { console.error(error); process.exitCode = 1; });
