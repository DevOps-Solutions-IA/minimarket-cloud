import {createApi} from "./app.js";
const port=Number(process.env.API_PORT??"3302");
const bind=process.env.API_BIND_HOST??"127.0.0.1";
if(!Number.isInteger(port)||port<1024||port>65535)throw new Error("Invalid API_PORT");
if(bind!=="127.0.0.1"&&!(bind==="0.0.0.0"&&process.env.API_CONTAINER_MODE==="1"))throw new Error("Invalid API_BIND_HOST");
const app=await createApi();
app.enableShutdownHooks();
await app.listen(port,bind);
console.log(JSON.stringify({event:"api_started",port,scope:bind==="127.0.0.1"?"loopback":"container"}));
