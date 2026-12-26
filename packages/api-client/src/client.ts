import createClient from "openapi-fetch";
import type {paths} from "./schema.ts";

/** The caller owns session storage. No persistence, redirects or automatic retries. */
export function createRetailClient(baseUrl:string,token?:string) {
  const url=new URL(baseUrl);
  const local=url.protocol==="http:"&&["127.0.0.1","[::1]"].includes(url.hostname);
  if((url.protocol!=="https:"&&!local)||url.username||url.password||url.pathname!=="/"||url.search||url.hash) {
    throw new Error("API_ORIGIN_INVALID");
  }
  if(token!==undefined&&!/^[A-Za-z0-9_-]{43}$/.test(token))throw new Error("SESSION_TOKEN_INVALID");
  return createClient<paths>({
    baseUrl:url.origin,
    headers:token===undefined?{}:{Authorization:"Bearer "+token},
    fetch:request=>globalThis.fetch(request,{redirect:"error",credentials:"omit",cache:"no-store"})
  });
}
export type {paths} from "./schema.ts";
