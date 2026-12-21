import {setTimeout as sleep} from "node:timers/promises";
import {OfflineSyncError,SYNC_OUTCOME} from "./sync.mjs";

/**
 * Unattended terminal worker entrypoint. Owner must supply the enrolled queue,
 * authenticated transport coordinator and shutdown signal. No global daemon,
 * credential storage, retry of quarantined intents or production activation.
 * All dispatch decisions and attempt counters live in the SQLite journal.
 */
export async function runOfflineRetryLoop({coordinator,signal,shiftId,baseDelayMs=15000,maxDelayMs=300000,pollMs=1000,maxAttemptsPerCycle=20}={}){
  if(!coordinator||typeof coordinator.syncDue!=="function"||!(signal instanceof AbortSignal)||
     !Number.isSafeInteger(pollMs)||pollMs<100||pollMs>60000||
     !Number.isSafeInteger(maxAttemptsPerCycle)||maxAttemptsPerCycle<1||maxAttemptsPerCycle>100)
    throw new OfflineSyncError("INVALID_RETRY_CONFIG");
  const counts={attempted:0,acknowledged:0,uncertain:0,conflict:0};
  while(!signal.aborted){
    for(let i=0;i<maxAttemptsPerCycle&&!signal.aborted&&!coordinator.isBusy;i++){
      let result;
      try{result=await coordinator.syncDue({shiftId,baseDelayMs,maxDelayMs});}
      catch(err){
        if(err instanceof OfflineSyncError&&["SYNC_IN_FLIGHT","TRANSPORT_STILL_RUNNING"].includes(err.code))break;
        throw err; // Database corruption or an invalid policy is never silently hidden.
      }
      if(result===null)break;
      counts.attempted++;
      if(result.outcome===SYNC_OUTCOME.ACKNOWLEDGED)counts.acknowledged++;
      else if(result.outcome===SYNC_OUTCOME.UNCERTAIN)counts.uncertain++;
      else if(result.outcome===SYNC_OUTCOME.CONFLICT)counts.conflict++;
      else throw new OfflineSyncError("INVALID_RETRY_OUTCOME");
    }
    if(signal.aborted)break;
    try{await sleep(pollMs,undefined,{signal});}
    catch(err){if(!signal.aborted||err?.name!=="AbortError")throw err;}
  }
  return counts;
}
