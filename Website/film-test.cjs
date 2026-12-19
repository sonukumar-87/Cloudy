// Exercise the local page using Chrome without sending content off the Mac.
const assert = require('node:assert/strict');
const {chromium}=require(require.resolve('playwright-core', {paths:[__dirname,require('node:path').resolve(__dirname,'../.build/site-test')]}));
const fs=require('node:fs'),path=require('node:path'), {pathToFileURL}=require('node:url');
const out=path.resolve(process.env.CLOUDY_TEST_OUTPUT || path.join(__dirname,'../.build/WebReview'));
fs.mkdirSync(path.join(out,'tmp'),{recursive:true});
process.env.TMPDIR=path.join(out,'tmp');
(async()=>{
 const b=await chromium.launch({channel:'chrome',headless:true,args:['--disable-background-networking','--disable-sync','--mute-audio','--host-resolver-rules=MAP * ~NOTFOUND']});
 try{
  for(const width of [1440,390,320,667]){
   const p=await b.newPage({offline:true,viewport:{width,height:width===667?375:900},reducedMotion:'reduce'});
   const errors=[];
   p.on('pageerror',e=>errors.push(e.message));
   p.on('console',m=>{if(m.type()==='error')errors.push(m.text().slice(0,110))});
   await p.route(/^https?:/,r=>r.abort());
   await p.goto(pathToFileURL(path.resolve(__dirname,'index.html')).href+'#four-moves');
   await p.evaluate(()=>document.fonts.ready);
   const film=p.locator('video');
   const rect=await p.locator('.watch-film').boundingBox();
   assert(rect.x>=0 && rect.x+rect.width<=width && Math.abs(rect.width/rect.height-16/9)<.04);
   assert(await film.evaluate(el=>el.paused && !el.autoplay && el.controls));
   await p.locator('.film').screenshot({path:path.join(out,'film-'+width+'.png')});
   await film.evaluate(async el=>{
    el.muted=true;
    el.textTracks[0].mode='showing';
   });
   await p.locator('.watch-film').click();
   await p.waitForFunction(()=>document.querySelector('video').currentTime>.05,null,{timeout:7000});
   await film.evaluate(el=>{el.pause();el.currentTime=32.32});
   await p.waitForFunction(()=>document.querySelector('video').textTracks[0]?.activeCues?.[0]?.text==='Okay, draft the invite,',null,{timeout:3000}).catch(e=>{throw Error(e.message+' '+errors.join(', '))});
   const result=await film.evaluate(el=>[el.duration,el.videoWidth,el.videoHeight,el.textTracks[0].cues.length]);
   const published=fs.readFileSync(path.join(__dirname,'assets/four-moves.en.vtt'),'utf8');
   const cues=published.match(/ --> /g).length;
   assert.equal(cues,22);
   assert.deepEqual(result,[50,1920,1080,cues]);
   await film.evaluate(async el=>{el.currentTime=49.8;await el.play()});
   await p.locator('.watch-film').waitFor({state:'visible',timeout:4500});
   await p.locator('.watch-film').press('Enter');
   await p.waitForFunction(()=>{const el=document.querySelector('video');return !el.paused && el.currentTime<2},null,{timeout:5000});

   await p.locator('.footnote a[href="#cover"]').click();
   assert(await film.evaluate(el=>el.paused));
   assert.deepEqual(errors,[]);
   console.log(width,'PASS poster, play, seek, captions, keyboard replay and pause on return');
   await p.close();
  }
 } finally{await b.close()}
})()
