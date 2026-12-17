import {createRetailClient} from "../src/client.ts";
const client=createRetailClient("https://example.invalid");
// Compile-time assertions only; never executed.
export async function contractExamples(){
  await client.GET("/v1/catalog",{params:{query:{limit:"10"}}});
  await client.POST("/v1/cash/open",{body:{registerId:"uuid",requestId:"uuid",openingMinor:"10000"}});
  // @ts-expect-error monetary fields are decimal strings, not JSON numbers
  await client.POST("/v1/cash/open",{body:{registerId:"uuid",requestId:"uuid",openingMinor:10000}});
  // @ts-expect-error unknown routes must not be accepted
  await client.GET("/v1/fake");
}
