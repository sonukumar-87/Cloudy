// Render only the static local artwork. The site does not load this development tool.
const assert = require('node:assert/strict');
const path = require('node:path');
const fs = require('node:fs');
const { pathToFileURL } = require('node:url');
const { chromium } = require(require.resolve('playwright-core', {
  paths: [__dirname, path.resolve(__dirname, '../.build/site-test')]
}));

(async () => {
  const browser = await chromium.launch({
    executablePath: process.env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    headless: true,
    args: ['--disable-background-networking', '--disable-sync', '--host-resolver-rules=MAP * ~NOTFOUND']
  });
  try {
    const page = await browser.newPage({ viewport: { width: 1200, height: 630 }, offline: true });
    await page.goto(pathToFileURL(path.join(__dirname, 'share-card.html')).href);
    const ready = await page.evaluate(async () => {
      await document.fonts.ready;
      await Promise.all([...document.images].map(img => img.decode()));
      return document.fonts.check('650 43px Fredoka') && document.fonts.check('30px Knewave');
    });
    assert(ready, 'Load the local web fonts first.');
    const data = await page.screenshot({ type: 'jpeg', quality: 94 });
    assert(data.length < 500000);
    fs.writeFileSync(path.join(__dirname, 'assets/cloudy-share.jpg'), data);
    console.log('Share card · 1200 × 630 · ' + data.length + ' bytes');
  } finally {
    await browser.close();
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
