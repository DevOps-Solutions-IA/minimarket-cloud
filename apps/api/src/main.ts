import {createApi} from "./app.js";
const port=Number(process.env.API_PORT??"3302");
if(!Number.isInteger(port)||port<1024||port>65535)throw new Error("Invalid API_PORT");
const app=await createApi();
app.enableShutdownHooks();
await app.listen(port,"127.0.0.1");
console.log("Minimarket API listening on loopback; laboratory only");
