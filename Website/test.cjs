const path=require('path'),assert=require('node:assert/strict'),{chromium}=require('../.build/site-test/node_modules/playwright-core');
(async()=>{
const output=path.resolve(__dirname,'../.build/WebReview');
require('node:fs').mkdirSync(output,{recursive:true});
process.chdir(output);
const browser=await chromium.launch({executablePath:process.env.CHROME_PATH || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',headless:true,args:['--disable-background-networking','--disable-sync']});
try{
 const page=await browser.newPage({viewport:{width:1440,height:900}});
 const errors=[];page.on('pageerror',e=>errors.push(e.message));page.on('requestfailed',r=>errors.push(r.url()));
 await page.goto(require('node:url').pathToFileURL(path.join(__dirname,'index.html')).href);
 await page.evaluate(async()=>await document.fonts.ready);await page.waitForTimeout(1400);
 for (const [width,height] of [[1440,900],[390,844],[320,568],[768,1024],[1280,720],[1920,820],[820,610],[1024,820]]){
 await page.setViewportSize({width,height});
 await page.screenshot({path:'cover-'+width+'.png',fullPage:true});
 const checks=await page.evaluate(()=>({
   ok:[...document.images].every(i=>i.naturalWidth>0),width:document.documentElement.scrollWidth,height:document.body.scrollHeight,
   linkedin:document.querySelector('nav a').href,
   github:document.querySelector('.primary').href,heading:document.querySelector('h1').getBoundingClientRect().top,
   buttons:[...document.querySelectorAll('.primary,.social,#play')].every(el=>{let r=el.getBoundingClientRect();return el.contains(document.elementFromPoint(r.x+r.width/2,r.y+r.height/2))}),
   text:document.querySelector('.tagline').getBoundingClientRect().left
 }));console.log(width,checks.height,checks.text,checks.buttons);assert.equal(checks.width,width);assert(checks.ok && checks.text>=0 && checks.buttons);
 assert.equal(checks.linkedin,'https://www.linkedin.com/in/sonu-k-99a860354/');assert.equal(checks.github,'https://github.com/sonukumar-87/Cloudy');
 }
 await page.setViewportSize({width:1440,height:900});
 const scene=()=>page.locator('#comic').getAttribute('data-scene');
 await page.locator('#play').click();assert.equal(await scene(),'0');
 await page.locator('.motion-key').click();await page.waitForTimeout(3200);assert.equal(await scene(),'0');await page.locator('.motion-key').click();
 await page.waitForSelector('[data-scene="1"]',{timeout:4000});await page.waitForTimeout(620);await page.screenshot({path:'working.png'});
 await page.waitForSelector('[data-scene="2"]',{timeout:4000});await page.waitForTimeout(720);await page.screenshot({path:'done.png'});assert.equal(await page.locator('.celebrate i').count(),23);
 await page.getByText('Replay comic').waitFor({timeout:4000});
 await page.locator('#play').click();assert.equal(await scene(),'0');await page.keyboard.press('Escape');assert.equal(await scene(),null);
 await page.emulateMedia({reducedMotion:'reduce'}); await page.setViewportSize({width:390,height:844});
 await page.waitForTimeout(200);
 assert.equal(await page.locator('.motion-key').isVisible(),false);
 for(let i=0;i<3;i++){
 const box=await page.locator('#comic').boundingBox();await page.mouse.click(box.x+box.width*.54,box.y+box.height*[.17,.50,.83][i]);assert.equal(await scene(),String(i));}
 assert.equal(await page.evaluate(()=>document.getAnimations().length),0);assert.equal(await page.locator('.celebrate i').count(),0);
 assert.deepEqual(errors,[]); console.log('PASS desktop, phone, links, story, pauses, replay, Escape, panel taps and reduced motion');
}finally{await browser.close()}
})().catch(e=>{console.error(e);process.exitCode=1})
