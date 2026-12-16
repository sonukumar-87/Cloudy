// Cloudy's multi-window MCP endpoint. Adapted from the MIT-licensed
// Runtime.server() in OpenSkydive src/tools.js. See OpenSkydive-LICENSE.
// The official SDK handles both sides of the protocol. One isolated Cloudy
// stdio adapter per window retains the exact same validation as single mode.
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { ListToolsRequestSchema, CallToolRequestSchema } from "@modelcontextprotocol/sdk/types.js";
import { basename, dirname, isAbsolute, join } from "node:path";
import { fileURLToPath } from "node:url";
import { Lanes } from "./lanes.js";

const failure = text => ({content:[{type:"text",text}],isError:true});
const toolNames = new Set(["observe","act"]);
const applicationID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const folder = dirname(fileURLToPath(import.meta.url));
const tool = join(basename(folder)==="WindowMCP" ? dirname(folder) : folder, "cloudy-mcp");

function parseConfig(argv) {
  const [option, socket, ...args] = argv;
  if (option !== "--socket" || !socket || !isAbsolute(socket) ||
      args.length < 6 || args.length > 12 || args.length % 3) throw Error();
  const sessions = new Map(), ids = new Set();
  for (let i=0; i<args.length; i+=3) {
    const label=args[i+1], id=args[i+2];
    if (args[i] !== "--app" || !/^[1-4] [\p{L}\p{M}\p{N} ._-]{1,48}$/u.test(label) ||
        label !== label.trim() || sessions.has(label) || !applicationID.test(id) ||
        ids.has(id.toLowerCase())) throw Error();
    ids.add(id.toLowerCase());
    sessions.set(label,id);
  }
  return {socket,sessions};
}

async function run() {
  const {socket,sessions}=parseConfig(process.argv.slice(2));
  const clients=new Map(), lanes=new Lanes();
  let stopping=false;
  const server=new Server({name:"cloudy-windows",version:"1.0.0"},{capabilities:{tools:{}}});
  const close=async () => {
    if (stopping) return;
    stopping=true;
    await Promise.allSettled([...clients.values()].map(client => client.close()));
    await server.close().catch(()=>{});
  };
  process.stdin.once("end",close);
  process.stdin.once("error",close);
  process.stdout.once("error",close);
  process.once("SIGTERM",close);
  process.once("SIGINT",close);

  try {
    // Listing the schemas touches neither window. A shared configuration is
    // immutable for its entire lifetime, including after any task is stopped.
    await Promise.all([...sessions].map(async ([app,id])=>{
      const client=new Client({name:"cloudy-windows",version:"1.0.0"},{capabilities:{}});
      clients.set(app,client);
      const adapter=new StdioClientTransport({
        command:"/usr/bin/python3", args:["-I",tool,"--workspace",id,"--socket",socket],
        stderr:"ignore"
      });
      await client.connect(adapter, {timeout:5000});
    }));
    if (stopping) return;
    const source=await clients.values().next().value.listTools({}, {timeout:5000});
    const tools=source.tools.filter(t=>toolNames.has(t.name)).map(t=>({
      ...t,description:"Choose the app in this configuration. "+t.description,
      inputSchema:{...t.inputSchema,
        properties:{app:{type:"string",enum:[...sessions.keys()]},...t.inputSchema.properties},
        required:["app",...t.inputSchema.required]
      }
    }));
    if (tools.length!==2) throw Error();
    server.setRequestHandler(ListToolsRequestSchema,async()=>({tools}));
    server.setRequestHandler(CallToolRequestSchema,async (req,{signal})=>{
      const {name,arguments:args}=req.params;
      if (!toolNames.has(name) || !args || !clients.has(args.app))
        return failure("Choose a listed app and a supported tool.");
      const {app,...rest}=args;
      if (stopping || lanes.count(app)>=16) return failure("Busy. Wait for this window.");
      try {
        return await lanes.run(app, async ()=>{
          if (stopping || signal.aborted) return failure("Request cancelled before dispatch.");
          // Never retry an action on a timeout. A new observation in this lane
          // invalidates the previous snapshot, even for simultaneous clients.
          return clients.get(app).callTool({name,arguments:rest},undefined,{timeout:18000});
        }, {signal});
      } catch {
        return failure("The window did not reply. Observe it before another action.");
      }
    });
    await server.connect(new StdioServerTransport());
  } catch (e) {
    await close();
    throw e;
  }
}

run().catch(()=>{
  process.stderr.write("Cloudy could not start the window adapters. Copy a fresh configuration from Cloudy.\n");
  process.exitCode=1;
});
