const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {pathToFileURL} = require('node:url');
const {chromium} = require(require.resolve('playwright-core', {paths:[__dirname,require('node:path').resolve(__dirname,'../.build/site-test')]}));

const sizes = [
  [1440,900], [390,844], [320,568], [768,1024], [1280,720], [1920,820],
  [820,610], [1024,820], [568,320], [667,375], [844,390], [1080,595]
];
const repo = 'https://github.com/sonukumar-87/Cloudy';
const output = path.resolve(process.env.CLOUDY_TEST_OUTPUT || path.join(__dirname, '../.build/WebReview'));
const start = pathToFileURL(path.join(__dirname, 'index.html')).href;

async function checkLayout(page, width, height) {
  await page.setViewportSize({width, height});
  const cover = await page.evaluate(() => {
    const controls = document.querySelectorAll('.primary,.cover-links a,.social,#play,.details-link,.motion-key');
    return {
      width: document.documentElement.scrollWidth,
      tagline: document.querySelector('.tagline').getBoundingClientRect().left,
      missed: [...controls].filter(el => {
        const rect = el.getBoundingClientRect();
        const hit = document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2);
        return !el.contains(hit) || rect.bottom > innerHeight;
      }).map(el => el.textContent.trim())
    };
  });
  assert.equal(cover.width, width);
  assert(cover.tagline >= 0);
  assert.deepEqual(cover.missed, [], 'Cover actions must fit at ' + width + ' × ' + height);
  await page.screenshot({path:'cover-' + width + '.png'});

  await page.locator('nav .film-link').click();
  await page.waitForURL(start + '#four-moves');
  assert(await page.locator('.watch-film').evaluate(el => {
    const r = el.getBoundingClientRect();
    return r.top >= 0 && r.bottom <= innerHeight && el.contains(document.elementFromPoint(r.x+r.width/2,r.y+r.height/2));
  }), 'Film poster must be in view at ' + width + ' × ' + height);
  assert(await page.locator('#four-moves video').evaluate(v => v.paused && !v.autoplay && !v.muted));
  await page.getByRole('link', {name:'Back to comic'}).click();
  await page.waitForURL(start + '#cover');
  await page.locator('.details-link').click();
  await page.waitForURL(start + '#how-it-works');
  assert.equal(await page.evaluate(() => document.activeElement.id), 'how-it-works');
  const screenshot = page.locator('.settings img');
  await screenshot.evaluate(img => img.decode());
  const details = await page.evaluate(() => {
    const area = selector => document.querySelector(selector).getBoundingClientRect();
    const image = area('.settings img');
    const list = area('.requests');
    const heading = area('#mac-title');
    return {
      loaded: [...document.images].every(img => img.complete && img.naturalWidth > 0),
      titleVisible: heading.top >= 0 && heading.bottom < innerHeight,
      imageFits: image.width > 0 && image.left >= 0 && image.right <= innerWidth,
      separate: image.left >= list.right || image.bottom <= list.top,
      footerFits: area('.footnote').top >= Math.max(list.bottom, area('.settings').bottom),
      width: document.documentElement.scrollWidth
    };
  });
  assert.deepEqual(details, {loaded:true, titleVisible:true, imageFits:true, separate:true, footerFits:true, width});
  await page.screenshot({path:'mac-' + width + '.png'});
  await page.locator('.settings-frame').click({trial:true});
  await page.locator('.footnote a[target]').click({trial:true});
  if (width <= 960) await page.screenshot({path:'setup-' + width + '.png'});
  await page.getByRole('link', {name:'Back to comic'}).click();
  await page.waitForURL(start + '#cover');
  assert.deepEqual(await page.evaluate(() => [document.activeElement.id, scrollY]), ['cover', 0]);
  console.log(width, height, 'cover, Mac panel and return link passed');
}

async function checkBadge(page, width, height) {
  await page.setViewportSize({width, height});
  const conflict = await page.evaluate(() => {
    const badge = document.createElement('div');
    badge.id = 'nl-badge-frame';
    badge.style.cssText = 'position:fixed;bottom:0;right:0;width:202px;height:64px;z-index:9999';
    document.body.appendChild(badge);
    const overlap = el => {
      const a=el.getBoundingClientRect(), b=badge.getBoundingClientRect();
      return !a.width || a.right>b.left && a.bottom>b.top;
    };
    const key=document.querySelector('.motion-key');
    document.querySelector('.cover').scrollIntoView({block:'end',behavior:'instant'});
    const pause=overlap(key);
    window.scrollTo({top:document.documentElement.scrollHeight,behavior:'instant'});
    const links=[...document.querySelectorAll('.footnote a')].some(overlap);
    badge.remove();
    window.scrollTo({top:0,behavior:'instant'});
    return {pause,links};
  });
  assert.deepEqual(conflict, {pause:false,links:false}, 'Host badge at '+width+' × '+height);
}

// Drag both edges of a single live page. Include narrow zoomed windows,
// breakpoint neighbours and cases where only the height changes.
async function checkResizes(page) {
  const sweep = [];
  for (let w = 240; w <= 1600; w += 13) sweep.push([w, 760]);
  for (let h = 1000; h >= 320; h -= 11) sweep.push([1280, h]);
  for (let h = 320; h <= 1180; h += 9) sweep.push([390, h]);
  for (const w of [320, 559, 560, 720, 780, 781, 960, 1080, 1081, 1440, 1920, 2560, 3440, 5120]) {
    sweep.push([w, Math.max(320, Math.round(w / 2.02))], [w, w > 2000 ? 1440 : 900]);
  }
  await page.locator('.motion-key').click();
  for (const [width, height] of sweep) {
    await page.setViewportSize({width, height});
    const issues = await page.evaluate(() => {
      const errors = [];
      const box = s => document.querySelector(s).getBoundingClientRect();
      const overlap = (a,b) => a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom;
      const panel = box('#comic'), cover = box('.cover'), image = box('.frame');
      if (document.documentElement.scrollWidth > innerWidth) errors.push('horizontal overflow');
      if (Math.abs(image.width - image.height * 1345/1169) > 1) errors.push('distorted comic');
      for (const selector of ['.motion', '.frame', '.scene']) {
        const r = box(selector);
        if (['x','y','width','height'].some(k => Math.abs(r[k] - panel[k]) > 1)) errors.push(selector);
      }
      let previous = box('.brand');
      for (const link of document.querySelectorAll('nav a')) {
        const b = link.getBoundingClientRect();
        if (b.left < previous.right + 3 || b.right > box('nav').right + 1 ||
            !link.contains(document.elementFromPoint(b.x + b.width/2, b.y + b.height/2)))
          errors.push('crowded header: ' + link.className);
        previous = b;
      }
      if (box('.film-screen').height > innerHeight) errors.push('oversize player');
      for (const s of ['.brand','nav','h1','.tagline','.downloads','.cover-links','#play','.details-link','.motion-key']) {
        const b = box(s);
        if (b.left < cover.left - 1 || b.right > cover.right + 1 || b.bottom > cover.bottom + 1)
          errors.push('clipped ' + s);
      }
      for (const link of document.querySelectorAll('.downloads a,.cover-links a')) {
        const b=link.getBoundingClientRect();
        if (b.top<0 || b.bottom>innerHeight+1 || b.left<0 || b.right>innerWidth ||
            !link.contains(document.elementFromPoint(b.x+b.width/2,b.y+b.height/2)) ||
            link.scrollWidth>link.clientWidth+1) errors.push('download group: '+link.innerText);
      }
      if (box('.story-links').bottom > innerHeight + 1) errors.push('actions below fold');
      for (const [index, scene] of [...document.querySelectorAll('.scene')].entries()) {
        scene.click();
        const speech = box('.speech');
        if (speech.right > panel.right + 1 || speech.bottom > panel.bottom ||
            overlap(speech, box('nav')) || overlap(speech, box('.motion-key'))) errors.push('balloon ' + index);
        const y = panel.y + panel.height * [.16,.5,.83][index];
        if (y < innerHeight - 1 && document.elementFromPoint(panel.x + panel.width/2, y) !== scene)
          errors.push('tap ' + index);
      }
      for (const s of ['.settings img','.requests','.in-three img','.film-screen','.footnote a']) {
        for (const el of document.querySelectorAll(s)) {
          const b = el.getBoundingClientRect();
          if (b.left < -1 || b.right > innerWidth + 1) errors.push('clipped ' + s);
        }
      }
      return errors;
    });
    assert.deepEqual(issues, [], 'Continuous resize at ' + width + ' × ' + height);
  }
  await page.keyboard.press('Escape');
  await page.setViewportSize({width:1440,height:900});
  await page.locator('.motion-key').click();
  console.log('PASS', sweep.length, 'live resizes, controls, artwork, balloons and panel hit targets');
}

async function checkFilmKeyboard(page) {
  await page.locator('#cover').focus();
  await page.keyboard.press('Tab');
  const active = selector => page.locator(selector).evaluate(el => el === document.activeElement);
  assert(await active('nav .film-link'));
  await page.keyboard.press('Enter');
  await page.waitForURL(start + '#four-moves');
  assert(await active('#four-moves'));
  await page.keyboard.press('Tab');
  assert(await active('.watch-film'));
  const video = page.locator('#four-moves video');
  assert(await video.evaluate(v => v.paused && v.currentTime === 0 && !v.autoplay));
  // Chrome's audio output stays muted. Check the player's own state after a user action.
  await page.keyboard.press('Enter');
  await page.waitForFunction(() => document.querySelector('#four-moves video').currentTime > 0);
  assert(await video.evaluate(v => !v.paused && !v.muted && v.volume > 0));
  await page.getByRole('link', {name:'Back to comic'}).click();
  assert(await video.evaluate(v => v.paused));
  console.log('PASS keyboard film navigation, explicit playback with sound enabled, pause on return');
}

async function checkStory(page) {
  await page.setViewportSize({width:1440, height:900});
  const scene = () => page.locator('#comic').getAttribute('data-scene');
  const play = page.locator('#play');
  const motion = page.locator('.motion-key');
  await play.click();
  assert.equal(await scene(), '0');
  await motion.click();
  assert.equal(await motion.getAttribute('aria-label'), 'Resume animations');
  assert.equal(await page.evaluate(() => scrollY), 0, 'Pause must keep the comic in view');
  await page.waitForTimeout(3200);
  assert.equal(await scene(), '0');
  await motion.click();
  assert.equal(await motion.getAttribute('aria-label'), 'Pause animations');
  assert.equal(await page.evaluate(() => scrollY), 0, 'Resume must keep the comic in view');
  await page.waitForSelector('[data-scene="1"]', {timeout:4000});
  await page.waitForTimeout(620);
  await page.screenshot({path:'working.png'});
  await page.waitForSelector('[data-scene="2"]', {timeout:4000});
  await page.waitForTimeout(720);
  await page.screenshot({path:'done.png'});
  assert.equal(await page.locator('.celebrate i').count(), 23);
  await page.getByText('Replay comic').waitFor({timeout:4000});
  await play.click();
  assert.equal(await scene(), '0');
  await page.keyboard.press('Escape');
  assert.equal(await scene(), null);

  // A cleared timer must not prevent Play after Stop or Escape.
  await play.click();
  await play.click();
  await play.click();
  await page.waitForSelector('[data-scene="1"]', {timeout:4000});
  await page.keyboard.press('Escape');

  console.log('PASS pause, resume, full replay and restarting after Stop and Escape');

  // The Mac link must also work by keyboard and end spoken panel announcements.
  await play.click();
  await page.keyboard.press('Tab');
  assert(await page.locator('.details-link').evaluate(el => el === document.activeElement));
  await page.keyboard.press('Enter');
  await page.waitForURL(start + '#how-it-works');
  assert.equal(await scene(), null);
  assert.equal(await page.locator('.intro .reader[role="status"]').textContent(), '');
  await page.keyboard.press('Tab');
  assert(await page.locator('.settings-frame').evaluate(el => el === document.activeElement));
  for (const selector of ['#sheet','.release-notes','.release-links a:last-child','.verify a',
                          '.platform.mac .package','#preview-signing a','.mac .checksum','.mac .file-links a:last-child',
                          '.platform.windows .package','.windows .checksum','.windows .file-links a:last-child',
                          '.platform.linux .package','.linux .checksum','.linux .file-links a:last-child',
                          '.setup details:nth-of-type(1) summary','.setup details:nth-of-type(2) summary',
                          '.setup details:nth-of-type(3) summary','.setup details:nth-of-type(4) summary',
                          '.setup .release-fixes summary','.setup .developer summary','.watch-film']) {
    await page.keyboard.press('Tab');
    assert(await page.locator(selector).evaluate(el => el === document.activeElement), 'Expected focus on ' + selector);
  }
  for (const el of await page.locator('.answers summary,.answers .learn a').all()) {
    await page.keyboard.press('Tab');
    assert(await el.evaluate(item => item === document.activeElement));
  }
  await page.keyboard.press('Tab');
  assert(await page.locator('.footnote a[target]').evaluate(el => el === document.activeElement));
  await page.keyboard.press('Tab');
  await page.keyboard.press('Enter');
  await page.waitForURL(start + '#cover');

  await page.emulateMedia({reducedMotion:'reduce'});
  await page.setViewportSize({width:390,height:844});
  await page.waitForTimeout(200);
  assert.equal(await motion.isVisible(), false);
  for (const [i, fraction] of [.17,.50,.83].entries()) {
    const box = await page.locator('#comic').boundingBox();
    await page.mouse.click(box.x + box.width * .54, box.y + box.height * fraction);
    assert.equal(await scene(), String(i));
  }
  assert.equal(await page.evaluate(() => document.getAnimations().length), 0);
  assert.equal(await page.locator('.celebrate i').count(), 0);
  await page.locator('.details-link').click();
  assert.equal(await scene(), null);
  assert.equal(await page.evaluate(() => document.getAnimations().length), 0);
}

(async () => {
  fs.mkdirSync(path.join(output, 'tmp'), {recursive:true});
  process.chdir(output);
  process.env.TMPDIR = path.join(output, 'tmp');
  const browser = await chromium.launch({
    executablePath: process.env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    headless:true, args:['--disable-background-networking','--disable-sync','--mute-audio','--host-resolver-rules=MAP * ~NOTFOUND']
  });
  try {
    const page = await browser.newPage({offline:true,viewport:{width:1440,height:900}});
    page.setDefaultTimeout(6000);
    const errors = [];
    page.on('pageerror', err => errors.push(err.message));
    page.on('requestfailed', req => errors.push(req.url()));
    await page.route(/^https?:/, route => route.abort());
    await page.goto(start);
    await page.evaluate(() => document.fonts.ready);
    await page.evaluate(() => {
      const comic = document.querySelector('#comic');
      window.loopStarts = [];
      const observer = new MutationObserver(() => {
        if (comic.dataset.scene === '0') window.loopStarts.push(performance.now());
        if (window.loopStarts.length === 2) observer.disconnect();
      });
      observer.observe(comic, {attributes:true, attributeFilter:['data-scene']});
    });
    const href = selector => page.locator(selector).getAttribute('href');
    assert.equal(await href('link[rel="canonical"]'), 'https://cloudy-for-mac.netlify.app/');
    assert.equal(await page.locator('meta[name="twitter:card"]').getAttribute('content'), 'summary_large_image');
    for (const selector of ['meta[name="twitter:image"]', 'meta[property="og:image"]']) {
      assert.equal(await page.locator(selector).getAttribute('content'), 'https://cloudy-for-mac.netlify.app/assets/cloudy-share.jpg');
    }
    assert.deepEqual(await page.evaluate(async () => {
      const image = new Image();
      image.src = 'assets/cloudy-share.jpg';
      await image.decode();
      return [image.naturalWidth, image.naturalHeight];
    }), [1200, 630]);
    assert.equal(await href('nav .film-link'), '#four-moves');
    assert.equal(await page.getByRole('link', {name:'Watch film, Four Moves, 50 seconds'}).count(), 1);
    assert.equal(await href('nav a[aria-label*="LinkedIn"]'), 'https://www.linkedin.com/in/sonu-k-99a860354/');
    const asset = repo + '/releases/download/v0.1.0-preview.5/Cloudy-0.1.0-preview.5-';
    for (const [system,suffix] of [['mac','arm64.dmg'],['windows','windows-x64.exe'],['linux','linux-x64.tar.gz']]) {
      assert.equal(await href('.primary.'+system),asset+suffix);
      assert.equal(await href('.platform.'+system+' .package'),asset+suffix);
    }
    assert.equal(await href('.install-link'), '#get-cloudy');
    assert.equal(await href('.tag-source'),repo+'/tree/v0.1.0-preview.5');
    assert.equal(await href('.source'), repo);
    assert.equal(await href('.setup .developer a:first-child'), repo + '/tree/v0.1.0-preview.5#build-on-your-mac');
    assert.equal(await href('.footnote a[target]'), repo + '/blob/v0.1.0-preview.5/CLOUDY.md');
    assert.equal(await href('.settings-frame'), 'assets/cloudy-settings.webp');
    assert.equal(await page.locator('.settings img').getAttribute('src'), 'assets/cloudy-settings.webp');
    assert(await page.locator('.settings img').getAttribute('alt'));
    assert.equal(await page.locator('.byline').innerText(),'by Sonu Kumar');
    assert.equal(await page.locator('.in-three li').count(),3);
    await page.waitForSelector('[data-scene="0"]',{timeout:4000});
    await page.waitForSelector('[data-scene="2"]',{timeout:7200});
    await page.waitForSelector('[data-scene="0"]',{timeout:5100});
    const cycle = await page.evaluate(() => Math.round(window.loopStarts[1] - window.loopStarts[0]));
    assert(cycle >= 9900 && cycle < 11000, 'Expected a ten-second loop, measured ' + cycle + ' ms');
    console.log('PASS autoplay cycle', cycle, 'ms');
    await page.locator('#play').click();
    await page.waitForTimeout(1400);
    assert.equal(await page.locator('#comic').getAttribute('data-scene'),null);
    for (const [width,height] of sizes) await checkLayout(page, width, height);
    for (const [width,height] of sizes) await checkBadge(page, width, height);
    console.log('PASS host badge clearance at all sizes');
    await checkResizes(page);
    await checkStory(page);
    await checkFilmKeyboard(page);
    assert.deepEqual(errors, []);
    console.log('PASS desktop, phone, Mac settings, keyboard, story, pause, replay, Escape, taps and reduced motion');
  } finally {
    await browser.close();
  }
})().catch(err => { console.error(err); process.exitCode = 1; });
