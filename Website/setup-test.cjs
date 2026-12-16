// Run after installing playwright-core, with CHROME_PATH set for nonstandard installations.
const assert = require('node:assert/strict');
const path = require('node:path');
const fs = require('node:fs');
const {pathToFileURL} = require('node:url');
const {chromium}=require(require.resolve('playwright-core', {paths:[__dirname,path.resolve(__dirname,'../.build/site-test')]}));
const output=path.resolve(process.env.CLOUDY_TEST_OUTPUT || path.join(__dirname,'../.build/WebReview/setup'));
const start=pathToFileURL(path.join(__dirname,'index.html')).href;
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
    if(js)await page.addInitScript(()=>{
      Object.defineProperty(navigator,'clipboard',{value:{writeText:async text=>{
        if(window.denyCopy)throw new Error('test denial');
        window.copied=text
      }}});
    });
    await page.goto(start);
    await page.locator('.primary').click();
    await page.waitForURL(start+'#get-cloudy');
    await page.evaluate(()=>document.fonts.ready);
    await page.locator('.hello img').evaluate(img=>img.decode());
    assert.equal(await page.locator('.zip').getAttribute('href'),'https://github.com/sonukumar-87/Cloudy/archive/refs/heads/main.zip');
    assert.equal(await page.locator('.setup .snippet button').count(),js?3:0);
    const check=async state=>{
     for(const [width,height] of sizes){
      await page.setViewportSize({width,height});
      const issues=await page.evaluate(()=>{
        const out=[];
        if(document.documentElement.scrollWidth>innerWidth+1)out.push('page');
        const root=document.querySelector('.setup').getBoundingClientRect();
        for(const e of document.querySelectorAll('.setup,.setup p,.setup summary,.setup .zip,.setup .snippet,.setup pre,.setup h2,.setup h3,.setup button')){
           const r=e.getBoundingClientRect();
           if(!r.width || e.closest('details:not([open]) .step-body'))continue;
           if(r.left<-1||r.right>innerWidth+1||r.top<root.top-5||r.bottom>root.bottom+5||e.scrollWidth>e.clientWidth+2)out.push(e.tagName+'.'+e.className);
        }
        return out;
      });
      assert.deepEqual(issues,[],state+' '+width);
      if(js && [320,390,901,1440].includes(width))await page.locator('.setup').screenshot({path:path.join(output,state+'-'+width+'.jpg'),quality:88,animations:'disabled'});
     }
    };
    await check('start');
    for(const summary of (await page.locator('.setup summary').all()).slice(1))await summary.click();
    await check('open');
    const snippets=await page.locator('.setup .snippet').all();
    assert.equal(snippets.length,3);
    // Check the command that will actually be copied. Local paths, extra
    // lines or a changed destination must never reach the clipboard.
    const commands=[
      'git clone https://github.com/sonukumar-87/Cloudy.git\ncd Cloudy',
      'python3 -IB tools/fetch_speaker_model.py --fetch\npython3 -IB tools/verify_project.py',
      'tools/build-app --release\nopen Build/Cloudy.app',
    ];
    for(const [i,s] of snippets.entries()){
      const command=await s.locator('code').textContent();
      assert.equal(command,commands[i]);
      if(js){
        await page.evaluate(()=>window.denyCopy=false);
        await s.locator('button').click();
        assert.equal(await page.evaluate(()=>window.copied),command);
        assert.equal(await s.locator('button span').textContent(),'Copied');
        await page.evaluate(()=>window.denyCopy=true);
        await s.locator('button').click();
        assert.equal(await page.evaluate(()=>window.getSelection().toString()),command);
        assert.match(await s.locator('[role=status]').textContent(),/Text selected/);
      }
    }
    assert.deepEqual(errors,[]);
    console.log(js?'JS':'HTML only',sizes.length*2,'layouts, download, instructions, '+(js?'copy and clipboard fallback':'manual selection')+' OK');
    await page.close();
  }
 } finally {await b.close()}
})().catch(error=>{console.error(error);process.exitCode=1});
