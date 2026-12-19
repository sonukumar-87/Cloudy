// Run after installing playwright-core, with CHROME_PATH set for nonstandard installations.
const assert = require('node:assert/strict');
const path = require('node:path');
const fs = require('node:fs');
const {pathToFileURL} = require('node:url');
const {chromium}=require(require.resolve('playwright-core', {paths:[__dirname,path.resolve(__dirname,'../.build/site-test')]}));
const output=path.resolve(process.env.CLOUDY_TEST_OUTPUT || path.join(__dirname,'../.build/WebReview/setup'));
const start=pathToFileURL(path.join(__dirname,'index.html')).href;
const repo='https://github.com/sonukumar-87/Cloudy';
const version='0.1.0-preview.5';
const dmg=repo+'/releases/download/v'+version+'/Cloudy-'+version+'-arm64.dmg';
fs.mkdirSync(path.join(output,'tmp'),{recursive:true});
process.env.TMPDIR=path.join(output,'tmp');
const sizes=[[320,568],[360,780],[390,844],[430,900],[568,320],[667,375],[744,1133],[768,1024],[899,720],[900,800],[901,660],[1024,768],[1160,700],[1280,800],[1440,900],[1728,900],[1920,1080],[2560,1440]];
(async () => {
 const b=await chromium.launch({executablePath:process.env.CHROME_PATH||'/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',headless:true,args:['--disable-background-networking','--disable-sync','--mute-audio','--host-resolver-rules=MAP * ~NOTFOUND']});
 try {
  for(const js of [true,false]){
    const page=await b.newPage({javaScriptEnabled:js,offline:true,viewport:{width:1440,height:900},reducedMotion:'reduce'});
    const errors=[];
    page.on('pageerror',e=>errors.push(e.message));
    page.on('requestfailed',r=>errors.push(r.url()));
    page.setDefaultTimeout(4600);
    await page.route(/^https?:/,route=>route.abort());
    await page.goto(start);
    // Follow only local fragments, including the native player without JavaScript.
    const href=selector=>page.locator(selector).getAttribute('href');
    assert.match(await page.title(),/Preview 5.*Mac.*Windows.*Linux/);
    assert.match(await page.locator('meta[name="description"]').getAttribute('content'),/Mac.*Apple silicon.*macOS 26.*Windows 10\/11 x64.*Linux x64/);
    assert.equal(await page.locator('.downloads a').count(),3);
    for (const [os,fmt,suffix] of [['Mac','DMG','arm64.dmg'],['Windows','EXE','windows-x64.exe'],['Linux','tar.gz','linux-x64.tar.gz']]) {
      const asset=repo+'/releases/download/v'+version+'/Cloudy-'+version+'-'+suffix;
      assert.equal(await href('.platform.'+os.toLowerCase()+' .checksum'),asset+'.sha256');
      for(const area of ['.downloads','.platforms']){
        const link=page.locator(area).getByRole('link',{name:'Download Cloudy for '+os+' ('+fmt+')',exact:true});
        assert.equal(await link.getAttribute('href'),asset);
        assert((await link.innerText()).includes(fmt));
        assert((await link.getAttribute('aria-describedby')).includes(os.toLowerCase()+'-requirements'));
      }
    }
    const cover=page.locator('.downloads');
    assert.deepEqual(await cover.locator('small span').allInnerTexts(),['· arm64','· x64','· x64']);
    assert.equal(await href('.tag-source'),repo+'/tree/v'+version);
    assert.equal(await href('.release-links a:last-child'),repo+'/archive/refs/tags/v'+version+'.zip');
    for (const url of await page.locator('a[href*="github.com/"]').evaluateAll(links=>links.map(a=>a.href))) {
      if (url!==repo) assert(url.startsWith(repo+'/') && url.includes('/v'+version),url);
    }
    assert.equal(await href('nav .film-link'),'#four-moves');
    await page.locator('.film-link').click();
    await page.waitForURL(start+'#four-moves');
    assert(await page.locator('#four-moves video').evaluate(v=>v.paused && !v.autoplay && !v.muted));
    await page.keyboard.press('Tab');
    assert(await page.locator(js?'.watch-film':'#four-moves video').evaluate(el=>el===document.activeElement));
    await page.locator('.footnote a[href="#cover"]').click();
    await page.waitForURL(start+'#cover');
    assert.equal(await href('.install-link'),'#get-cloudy');
    assert.match(await page.locator('.cover-links .tag-source').innerText(),/Source code/);
    await page.locator('.install-link').click();
    await page.waitForURL(start+'#get-cloudy');
    await page.evaluate(()=>document.fonts.ready);
    await page.locator('.hello img').evaluate(img=>img.decode());
    assert.equal(await href('.setup .release-notes'),repo+'/releases/tag/v'+version);
    assert.equal(await href('.setup .mac .checksum'),dmg+'.sha256');
    assert.equal(await href('.setup-note a'),'https://support.apple.com/en-us/102445');
    assert.equal(await page.locator('.intro a[href$=".zip"],.platforms a[href$=".zip"],.setup pre').count(),0);
    assert.match(await page.locator('#mac-requirements').innerText(),/Apple silicon.*macOS 26 or later/);
    assert.match(await page.locator('#preview-signing').innerText(),/Apple hasn’t verified.*macOS may block it/i);
    const steps=await page.locator('.mac .install-steps li').allInnerTexts();
    assert.equal(steps.length,3);
    assert.match(steps[0],/Open the disk image.*drag Cloudy into Applications/);
    assert.match(steps[1],/Eject the disk image.*open Cloudy from Applications/);
    assert.match(steps[2],/Keep Cloudy open.*shortcuts/);
    assert.match(await page.locator('.platform.windows').innerText(),/Windows 10\/11 · x64[\s\S]*standalone EXE[\s\S]*Guide only[\s\S]*classic Notepad/);
    assert.match(await page.locator('.platform.linux').innerText(),/Ubuntu 24.04 · x64 · X11[\s\S]*Extract[\s\S]*\.\/Cloudy\/Cloudy[\s\S]*Wayland is limited/);
    assert.equal(await page.locator('.setup details[open]').count(),0);
    const check=async state=>{
     for(const [width,height] of sizes){
      await page.setViewportSize({width,height});
      const issues=await page.evaluate(()=>{
        const out=[];
        if(document.documentElement.scrollWidth>innerWidth+1)out.push('page');
        const root=document.querySelector('.setup').getBoundingClientRect();
        for(const e of document.querySelectorAll('.setup,.platform,.setup p,.setup summary,.setup .step-body,.setup a,.setup li,.setup h2,.setup h3')){
           // Chrome can return layout boxes for descendants of closed details.
           const expectedVisible=!e.closest('details:not([open]) .step-body');
           const visible=e.checkVisibility({visibilityProperty:true,opacityProperty:true});
           const label=e.className||e.textContent.trim().slice(0,40);
           if(visible!==expectedVisible)out.push((visible?'unexpectedly visible: ':'hidden: ')+label);
           if(!visible)continue;
           const r=e.getBoundingClientRect();
           if(!r.width||!r.height||r.left<-1||r.right>innerWidth+1||r.top<root.top-5||r.bottom>root.bottom+5||
              (e.clientWidth && e.scrollWidth>e.clientWidth+2))out.push('bounds: '+label);
        }
        return out;
      });
      assert.deepEqual(issues,[],state+' '+width+' × '+height);
      if(js && [320,390,901,1440].includes(width))await page.locator('.setup').screenshot({path:path.join(output,state+'-'+width+'.jpg'),quality:88,animations:'disabled'});
     }
    };
    await check('start');
    for(const summary of await page.locator('.setup summary').all())await summary.click();
    assert.equal(await page.locator('.setup details[open]').count(),6);
    assert.equal(await page.locator('.setup .release-fixes p').count(),4);
    const faq=await page.locator('.setup').innerText();
    for(const label of ['Practice → Try an example','Fully local','Smart routing','Download Qwen only · 967 MB','Download Qwen and Stockfish · 1.05 GB',
                        'Screen recording','Accessibility','Control the pointer and keyboard','Input monitoring',
                        'Microphone','Apple Speech','Parakeet v3','Developer notes','Smart routing is Mac only','Savings vary',
                        'Ollama','OpenRouter','include Tk','F8','Alt+M','Alt+R','GPT Live','separately billed']){
      assert(faq.includes(label),'Missing setup detail: '+label);
    }
    assert.equal(await href('.setup .developer a:first-child'),repo+'/tree/v'+version+'#build-on-your-mac');
    assert.equal(await href('.footnote a[target]'),repo+'/blob/v'+version+'/CLOUDY.md');
    assert.deepEqual(await page.locator('.answers .learn a').evaluateAll(links=>links.map(a=>a.href)),[
      repo+'/blob/v'+version+'/BENCHMARKS.md',
      repo+'/tree/v'+version+'/tools/WindowMCP'
    ], 'FAQ links must describe this DMG even before the pull request is merged');
    await check('open');
    assert.deepEqual(errors,[]);
    console.log(js?'JS':'HTML only',sizes.length*2,'layouts, DMG, EXE, tar.gz, tagged source, checksum, install steps and FAQ OK');
    await page.close();
  }
 } finally {await b.close()}
})().catch(error=>{console.error(error);process.exitCode=1});
