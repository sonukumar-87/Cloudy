// Offline interactive illustration. No microphone or model access.
const assert = require('node:assert/strict');
const path = require('node:path');
const fs = require('node:fs');
const {pathToFileURL} = require('node:url');
const {chromium} = require(require.resolve('playwright-core', {paths:[__dirname,path.resolve(__dirname,'../.build/site-test')]}));
const directory = path.resolve(process.env.CLOUDY_TEST_OUTPUT || path.join(__dirname,'../.build/WebReview/snack'));
const uri = pathToFileURL(path.join(__dirname,'index.html')).href;
fs.mkdirSync(path.join(directory,'tmp'),{recursive:true});
process.env.TMPDIR=path.join(directory,'tmp');
const sizes = [[320,568],[375,812],[390,844],[412,782],[568,320],[667,375],[744,1100],[899,940],[900,790],[901,690],[1024,768],[1280,720],[1440,900],[1920,1080],[2560,1440]];
async function verify(p,mode) {
  const radio=p.locator('#'+mode);
  assert(await radio.isChecked());
  assert.equal(await radio.getAttribute('aria-describedby'),mode+'-result');
  const state = await p.evaluate(() => {
    const $ = q => document.querySelector(q);
    const narrow=[];
    const gallery=$('#try-cloudy').getBoundingClientRect();
    for (const el of document.querySelectorAll('.snack h2,.snack label,.snack p,.snack svg,.snack figcaption,.answers h2,.answers summary,.answers p,.answers a')) {
      if(!el.getClientRects().length) continue;
      const r=el.getBoundingClientRect();
      if(r.width && (r.left<0 || r.right>innerWidth+.7 || r.bottom<=r.top || (el.matches('summary,label') && r.height<43.9))) narrow.push(el.outerHTML.slice(0,66));
      if(el.closest('.snack') && (r.bottom>gallery.bottom || r.top<gallery.top))narrow.push('out of sample');
    }
    const visible=[...document.querySelectorAll('#snack-result figcaption span')].filter(el=>getComputedStyle(el).display!=='none').map(el=>el.id);
    const shown = q => Number(getComputedStyle($(q)).opacity)===1;
    return {visible,narrow,overflow:document.documentElement.scrollWidth>innerWidth,math:shown('.working-out'),rows:shown('.sum-rows')};
  });
  assert.deepEqual(state,{visible:[mode+'-result'],narrow:[],overflow:false,math:mode==='show',rows:mode!=='sheet'},p.viewportSize().width+' '+mode);
}
(async()=>{
  const browser=await chromium.launch({executablePath:process.env.CHROME_PATH||'/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',headless:true,args:['--disable-background-networking','--mute-audio','--disable-sync','--host-resolver-rules=MAP * ~NOTFOUND']});
  try {
    for(const js of [true,false]){
      const p=await browser.newPage({javaScriptEnabled:js,reducedMotion:'reduce',offline:true});
      const errors=[];
      p.on('pageerror',e=>errors.push(e.message));
      p.on('requestfailed',r=>errors.push(r.url()));
      p.setDefaultTimeout(4600);
      await p.goto(uri+'#try-cloudy',{waitUntil:'load'});
      await p.evaluate(()=>document.fonts.ready);
      for(const summary of await p.locator('.answers summary').all())await summary.click();
      for(const [width,height] of sizes) {
        await p.setViewportSize({width,height});
        await p.locator('#sheet').click();
        for (const [i,id] of ['sheet','split','show'].entries()) {
          if(i) await p.keyboard.press('ArrowDown');
          await verify(p,id);
          if(js && ([390,1440].includes(width) || (width===901 && id==='show')))await p.locator('.snack').screenshot({path:path.join(directory,id+'-'+width+'.jpg'),quality:91});
        }
        if(js && [390,1440].includes(width))await p.locator('.answers').screenshot({path:path.join(directory,'faq-'+width+'.jpg'),quality:88});
      }
      await p.keyboard.press('ArrowUp');
      await verify(p,'split');
      if(js){
        await p.emulateMedia({reducedMotion:'no-preference'});
        await p.setViewportSize({width:1280,height:820});
        for(const id of ['show','sheet','split','sheet','show']) await p.locator('#'+id).click();
        await p.evaluate(()=>Promise.allSettled(document.querySelector('.snack').getAnimations({subtree:true}).map(a=>a.finished)));
        await verify(p,'show');
        await p.locator('.motion-key').click();
        await p.locator('#sheet').click();
        await p.locator('#show').click();
        await verify(p,'show');
        assert.equal(await p.locator('.snack').evaluate(e=>e.getAnimations({subtree:true}).length),0);
      }
      assert.deepEqual(errors,[]);
      await p.close();
    }
    console.log('PASS 90 sample states across 15 sizes with and without JS, keyboard, FAQ, motion, rapid switching and pause.');
  } finally {await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
