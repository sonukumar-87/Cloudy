// Run with tools/build-window-mcp. No dependency resolution in the signed app.
import { build } from "esbuild";
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync, readdirSync, existsSync } from "node:fs";
import { basename, dirname, join } from "node:path";

const root=process.env.CLOUDY_ROOT;
if (!root) throw Error("Run tools/build-window-mcp");
const dest=join(root,"tools","WindowMCP");
const sha=bytes=>createHash("sha256").update(bytes).digest("hex");
const read=file=>readFileSync(file,"utf8");
// SDK 1.32.2 drops cancellation for a valid JSON-RPC request ID of 0.
// Change only the bundled null check, never the installed dependency. Make
// the build fail on SDK drift so the workaround is reviewed on upgrades.
let fixedCancellation=false;
const supportZeroID={name:"cloudy-cancellation",setup(builder) {
  builder.onLoad({filter:/\/@modelcontextprotocol\/sdk\/dist\/esm\/shared\/protocol\.js$/},({path})=>{
    const source=read(path), check="if (!notification.params.requestId) {";
    if (fixedCancellation || source.split(check).length!==2)
      throw Error("Review SDK cancellation support before packaging");
    fixedCancellation=true;
    return {contents:source.replace(check,"if (notification.params.requestId == null) {"),loader:"js"};
  });
}};
const result=await build({
  entryPoints:["server.mjs"], platform:"node", format:"esm", target:"node20",
  plugins:[supportZeroID],
  outfile:"cloudy-windows.mjs", bundle:true, minify:true, metafile:true, write:false,
  // Some CJS dependencies load Node builtins at runtime.
  banner:{js:'import {createRequire as makeRequire} from "node:module";const require=makeRequire(import.meta.url);'},
  legalComments:"eof", charset:"utf8"
});
if (!fixedCancellation) throw Error("Expected SDK cancellation handler was not bundled");
const bundled=result.outputFiles[0].contents;
const dependencies=new Set();
for (const [path,meta] of Object.entries(Object.values(result.metafile.outputs)[0].inputs)) {
  if (!path.startsWith("node_modules/") || !meta.bytesInOutput) continue;
  let dir=dirname(path);
  while (dir!=="." && dir!=="node_modules") {
    const manifest=join(dir,"package.json");
    if (existsSync(manifest) && JSON.parse(read(manifest)).name) break;
    dir=dirname(dir);
  }
  if (dir==="." || dir==="node_modules") throw Error("Unresolved package "+path);
  dependencies.add(dir);
}
const notices=[
  "Cloudy window tools\n\nParts of the MCP server, scheduler and on-device screen text ordering are adapted from "+
  "Mars-CRM-Agent/OpenSkydive 9c7f01324526db1e90101a2d7f0b9504829da1be.\n"+
  "https://github.com/Mars-CRM-Agent/OpenSkydive\n\n"+read(join(dest,"OpenSkydive-LICENSE")).trim()
];
for (const dep of [...dependencies].sort()) {
  const pkg=JSON.parse(read(join(dep,"package.json")));
  const files=readdirSync(dep).filter(f=>/^(licen[cs]e|copying|notices?)(\.|$)/i.test(f)).sort();
  if (!files.length) throw Error("Missing license for "+dep);
  notices.push(pkg.name+" "+pkg.version+" ("+pkg.license+")\n\n"+files.map(f=>read(join(dep,f)).trim()).join("\n\n"));
}
const outputs=new Map([["cloudy-windows.mjs",bundled],["CloudyWindowNotices.txt",notices.join("\n\n-------------------------\n\n")+"\n"]]);
const sources=["server.mjs","lanes.js","package.json","package-lock.json","OpenSkydive-LICENSE","bundle.mjs"];
const manifest=Object.fromEntries([...sources.map(f=>[f,sha(readFileSync(join(dest,f)))]),...[...outputs].map(([f,data])=>[f,sha(data)])]);
outputs.set("bundle-checksums.json",JSON.stringify(manifest,null,2)+"\n");
for (const [name,value] of outputs) writeFileSync(join(dest,basename(name)),value);
console.log("Bundled official MCP SDK and "+dependencies.size+" dependency notices. "+bundled.length+" bytes.");
