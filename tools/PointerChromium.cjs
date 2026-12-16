// Development-only, in-project Chromium destination. Uses an existing Electron
// runtime as a library. No access to a browser profile or an existing window.
"use strict";
const { app, BrowserWindow, screen, session } = require("electron");
const path = require("node:path");
const fs = require("node:fs");
const id = process.argv.find(s=>/^[A-F0-9-]{36}$/.test(s));
if (!id) process.exit(2);
const fixture = path.resolve(__dirname, "../.build/Fixtures");
const profile = path.join(fixture, "Chromium");
fs.mkdirSync(profile, {recursive:true});
app.setPath("userData", profile);
app.setPath("sessionData", profile);
app.setPath("crashDumps", profile);
app.setAppLogsPath(profile);
const output = path.join(fixture,"Pointer-"+id+".txt");
let view;
app.whenReady().then(async () => {
    const events = [];
    const space = screen.getPrimaryDisplay().workArea;
    const isolated = session.fromPartition("pointer-check");
    isolated.webRequest.onBeforeRequest({urls:["http://*/*","https://*/*"]},(_,done)=>done({cancel:true}));
    isolated.setPermissionRequestHandler((wc,permission,done)=>done(false));
    view = new BrowserWindow({
        x:Math.round(space.x+110),y:Math.round(space.y+space.height/2-152),
        width:290,height:152,frame:false,title:"Cloudy Chromium input check",
        show:false,webPreferences:{sandbox:true,nodeIntegration:false,contextIsolation:true,
                                    session:isolated,backgroundThrottling:false}
    });
    view.webContents.setWindowOpenHandler(()=>({action:"deny"}));
    view.webContents.on("console-message",(event,...args)=>{
        const message = event.message || args[1] || "";
        if(!/^fixture:[a-zA-Z]{2,20}$/.test(message))return;
        events.push(message.slice(8));
        fs.writeFileSync(output,events.join(" "),{mode:0o600});
    });
    await view.loadFile(path.join(__dirname, "PointerPage.html"));
    view.show();
    view.focus();
});
app.on("window-all-closed",()=>app.quit());
setTimeout(()=>app.quit(),9000);
