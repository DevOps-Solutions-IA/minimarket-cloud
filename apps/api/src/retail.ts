import {Injectable,InternalServerErrorException,ForbiddenException} from "@nestjs/common";
import {Database,Prisma} from "./db.js";
import {tokenHash} from "./credentials.js";
import {parse,catalogSchema,openSchema,checkoutSchema,closeSchema,movementSchema,supplySchema,supplyReportSchema,purchaseReportSchema,reconcileSchema,financePeriodSchema,cartSchema,cartListSchema,cashDailySchema,mixedCheckoutSchema,cancelSaleSchema,finalizeDaySchema,analyticsSchema,dayReconcileSchema,dayRevisionsSchema,cursorSchema,replenishmentSchema,replenishmentPolicySchema,offlineReserveSchema,offlineBatchSchema,offlineReconcileSchema,offlineAbandonSchema,offlineBudgetReserveSchema,offlineBudgetReconcileSchema,offlineBudgetReviewSchema,offlineBudgetReturnSchema,offlineBudgetStatusQuery,offlineQuoteStatusQuery,offlineExceptionCaseSchema,offlineHistoricalPriceSchema,terminalEnrollSchema,terminalRevokeSchema,terminalStatusQuery,terminalRecoverSchema,discountAuthorizationSchema,receiptQuery,weightLabelQuery,catalogImportRowSchema,catalogPreviewSchema,catalogPreviewRowsSchema,weightQuoteSchema,promotionCreateSchema,promotionRevokeSchema,promotionListQuery,promotionQuoteSchema} from "./contracts.js";
// Never persist or send the proof itself to the database. Separate its hash domain from login tokens.
function terminalProofHash(proof:unknown):string|null{
  if(proof===undefined||proof===null)return null;
  if(typeof proof!=="string"||!/^[A-Za-z0-9_-]{43}$/.test(proof))throw new ForbiddenException({code:"FORBIDDEN"});
  return tokenHash("minimarket-terminal-v1:"+proof);
}
@Injectable()
export class RetailService {
  constructor(private readonly db:Database){}
  private async one(sql:Prisma.Sql){const [row]=await this.db.query<Record<string,unknown>>(sql);if(!row)throw new InternalServerErrorException({code:"UNEXPECTED_RESULT"});return row;}
  catalog(token:string,raw:unknown){
    const q=parse(catalogSchema,raw);
    return this.db.query(Prisma.sql`SELECT id,sku,name,base_unit::text AS base_unit,price_minor,price_version,available FROM retail.api_catalog(${tokenHash(token)},${q.after??null}::uuid,${Number(q.limit??"50")}::integer)`);
  }
  open(token:string,raw:unknown){
    const q=parse(openSchema,raw);
    return this.one(Prisma.sql`SELECT * FROM retail.api_open(${tokenHash(token)},${q.registerId}::uuid,${q.requestId}::uuid,${BigInt(q.openingMinor)}::bigint)`);
  }
  checkout(token:string,raw:unknown){
    const q=parse(checkoutSchema,raw);
    return this.one(Prisma.sql`SELECT * FROM retail.api_checkout_online(${tokenHash(token)},${q.shiftId}::uuid,${q.requestId}::uuid,${JSON.stringify(q.lines)}::jsonb,${BigInt(q.receivedMinor)}::bigint,${q.promotionQuote??null}::text)`);
  }
  close(token:string,raw:unknown){
    const q=parse(closeSchema,raw);
    return this.one(Prisma.sql`SELECT * FROM retail.api_close(${tokenHash(token)},${q.shiftId}::uuid,${q.requestId}::uuid,${BigInt(q.countedMinor)}::bigint)`);
  }
  async operationalStatus(token:string){
    return (await this.one(Prisma.sql`SELECT retail.api_operational_status(${tokenHash(token)}) AS result`)).result;
  }
  async supplyCommand(token:string,raw:unknown){
    const {requestId,action,...input}=parse(supplySchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_supply_command(${tokenHash(token)},${requestId}::uuid,${action},${JSON.stringify(input)}::jsonb) AS result`);
    return row.result;
  }
  async catalogImportPreview(token:string,raw:unknown){
    const q=parse(catalogPreviewSchema,raw);
    const checked=q.rows.map((row,i)=>({rowNumber:i+1,parsed:catalogImportRowSchema.safeParse(row)}));
    const valid=checked.flatMap(r=>r.parsed.success?[{rowNumber:r.rowNumber,...r.parsed.data}]:[]);
    const result=await this.one(Prisma.sql`SELECT retail.api_catalog_import_preview(${tokenHash(token)},${JSON.stringify(valid)}::jsonb) AS result`);
    const dbRows=catalogPreviewRowsSchema.parse(result.result);
    if(dbRows.length!==valid.length||new Set(dbRows.map(r=>r.rowNumber)).size!==valid.length||!valid.every(r=>dbRows.some(d=>d.rowNumber===r.rowNumber)))throw new InternalServerErrorException({code:"UNEXPECTED_RESULT"});
    const rows=catalogPreviewRowsSchema.parse([...dbRows,...checked.filter(r=>!r.parsed.success).map(r=>({rowNumber:r.rowNumber,errors:["INVALID_ROW"]}))].sort((a,b)=>a.rowNumber-b.rowNumber));
    return {canImport:rows.every(r=>r.errors.length===0),basis:"ADVISORY_SNAPSHOT",rows};
  }
  async promotionCreate(token:string,raw:unknown){
    const q=parse(promotionCreateSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_promotion_create(${tokenHash(token)},${q.id}::uuid,${q.productId}::uuid,${q.priority}::integer,${BigInt(q.minimumQuantity)}::bigint,${q.discountBps}::integer,${q.startsAt}::timestamptz,${q.endsAt}::timestamptz,${q.reason}) AS result`)).result;
  }
  async promotionRevoke(token:string,raw:unknown){
    const q=parse(promotionRevokeSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_promotion_revoke(${tokenHash(token)},${q.id}::uuid,${q.requestId}::uuid,${q.reason}) AS result`)).result;
  }
  async promotionList(token:string,raw:unknown){
    const q=parse(promotionListQuery,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_promotion_list(${tokenHash(token)},${q.productId}::uuid,${q.after??null}::uuid,${Number(q.limit??"50")}::integer) AS result`)).result;
  }
  async promotionQuote(token:string,raw:unknown){
    const q=parse(promotionQuoteSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_promotion_quote(${tokenHash(token)},${q.shiftId}::uuid,${JSON.stringify(q.lines)}::jsonb) AS result`)).result;
  }
  async promotionEvidence(token:string,raw:unknown){
    const q=parse(receiptQuery,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_sale_promotion_evidence(${tokenHash(token)},${q.saleId}::uuid) AS result`)).result;
  }
  async weightQuote(token:string,raw:unknown){
    const q=parse(weightQuoteSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_weight_quote(${tokenHash(token)},${q.productId}::uuid,${BigInt(q.priceVersion)}::bigint,${BigInt(q.grossGrams)}::bigint,${BigInt(q.tareGrams)}::bigint,${BigInt(q.resolutionGrams)}::bigint,${q.stable}) AS result`)).result;
  }
  async stockAudit(token:string,raw:unknown){
    const q=parse(supplyReportSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_stock_audit(${tokenHash(token)},${q.productId}::uuid) AS result`)).result;
  }
  async purchaseReport(token:string,raw:unknown){
    const q=parse(purchaseReportSchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_purchase_report(${tokenHash(token)},${q.orderId}::uuid) AS result`);
    return row.result;
  }
  async supplyReport(token:string,raw:unknown){
    const q=parse(supplyReportSchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_supply_report(${tokenHash(token)},${q.productId}::uuid) AS result`);
    return row.result;
  }
  async reconcileCommand(token:string,raw:unknown){
    const {requestId,action,...input}=parse(reconcileSchema,raw);
    const row=await this.one(action==="refund-mixed"?Prisma.sql`SELECT retail.api_refund_mixed(${tokenHash(token)},${requestId}::uuid,${action},${JSON.stringify(input)}::jsonb) AS result`:Prisma.sql`SELECT retail.api_reconcile_command(${tokenHash(token)},${requestId}::uuid,${action},${JSON.stringify(input)}::jsonb) AS result`);
    return row.result;
  }
  async liability(token:string,raw:unknown){
    const q=parse(purchaseReportSchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_liability(${tokenHash(token)},${q.orderId}::uuid) AS result`);
    return row.result;
  }
  async discountAuthorize(token:string,raw:unknown){
    const q=parse(discountAuthorizationSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_discount_authorize(${tokenHash(token)},${q.requestId}::uuid,${q.shiftId}::uuid,${JSON.stringify(q.lines)}::jsonb,${q.reason}) AS result`)).result;
  }
  async saleReceipt(token:string,raw:unknown){
    const q=parse(receiptQuery,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_sale_receipt(${tokenHash(token)},${q.saleId}::uuid) AS result`)).result;
  }
  async weightLabel(token:string,raw:unknown){
    const q=parse(weightLabelQuery,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_weight_label(${tokenHash(token)},${q.code}) AS result`)).result;
  }
  async operatingResult(token:string,raw:unknown){
    const q=parse(financePeriodSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_operating_result(${tokenHash(token)},${q.from}::date,${q.to}::date) AS result`)).result;
  }
  async financePeriod(token:string,raw:unknown){
    const q=parse(financePeriodSchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_finance_period(${tokenHash(token)},${q.from}::date,${q.to}::date) AS result`);
    return row.result;
  }
  async cartCommand(token:string,raw:unknown){
    const {requestId,action,...rest}=parse(cartSchema,raw);
    const input=action==="checkout-mixed"&&"paymentIds" in rest?{...rest,paymentIds:[...rest.paymentIds].sort()}:rest;
    const row=await this.one(Prisma.sql`SELECT retail.api_cart_command(${tokenHash(token)},${requestId}::uuid,${action},${JSON.stringify(input)}::jsonb) AS result`);
    return row.result;
  }
  async cartList(token:string,raw:unknown){
    const q=parse(cartListSchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_cart_list(${tokenHash(token)},${q.shiftId}::uuid) AS result`);
    return row.result;
  }
  async cashDaily(token:string,raw:unknown){
    const q=parse(cashDailySchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_cash_daily(${tokenHash(token)},${q.day}::date) AS result`);
    return row.result;
  }
  async mixedCheckout(token:string,raw:unknown){
    const q=parse(mixedCheckoutSchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_checkout_mixed_online(${tokenHash(token)},${q.shiftId}::uuid,${q.requestId}::uuid,${JSON.stringify(q.lines)}::jsonb,${BigInt(q.receivedMinor)}::bigint,${JSON.stringify([...q.paymentIds].sort())}::jsonb,${q.promotionQuote??null}::text) AS result`);
    return row.result;
  }
  async paymentDaily(token:string,raw:unknown){
    const q=parse(cashDailySchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_payment_daily(${tokenHash(token)},${q.day}::date) AS result`);
    return row.result;
  }
  async cancelSale(token:string,raw:unknown){
    const q=parse(cancelSaleSchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_cancel_sale(${tokenHash(token)},${q.requestId}::uuid,${q.saleId}::uuid,${q.shiftId}::uuid,${q.reason}) AS result`);
    return row.result;
  }
  async finalizeDay(token:string,raw:unknown){
    const q=parse(finalizeDaySchema,raw);
    const [row]=await this.db.serializable<{result:unknown}>(Prisma.sql`SELECT retail.api_finalize_day(${tokenHash(token)},${q.requestId}::uuid,${q.day}::date) AS result`);
    if(!row)throw new InternalServerErrorException({code:"UNEXPECTED_RESULT"});return row.result;
  }
  async getFinalDay(token:string,raw:unknown){
    const q=parse(cashDailySchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_get_final_day(${tokenHash(token)},${q.day}::date) AS result`);
    return row.result;
  }
  async analytics(token:string,raw:unknown){
    const q=parse(analyticsSchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_analytics(${tokenHash(token)},${q.from}::date,${q.to}::date,${Number(q.limit??"50")}::integer) AS result`);
    return row.result;
  }
  async reconcileDay(token:string,raw:unknown){
    const q=parse(dayReconcileSchema,raw);
    const [row]=await this.db.serializable<{result:unknown}>(Prisma.sql`SELECT retail.api_reconcile_day(${tokenHash(token)},${q.requestId}::uuid,${q.day}::date,${q.reason}) AS result`);
    if(!row)throw new InternalServerErrorException({code:"UNEXPECTED_RESULT"});return row.result;
  }
  async dayRevisions(token:string,raw:unknown){
    const q=parse(dayRevisionsSchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_day_revisions(${tokenHash(token)},${q.day}::date,${BigInt(q.after??"0")}::bigint,${Number(q.limit??"50")}::integer) AS result`);
    return row.result;
  }
  async refreshAlerts(token:string){
    const row=await this.one(Prisma.sql`SELECT retail.api_refresh_alerts(${tokenHash(token)}) AS result`);
    return row.result;
  }
  async alertHistory(token:string,raw:unknown){
    const q=parse(cursorSchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_alert_history(${tokenHash(token)},${BigInt(q.after??"0")}::bigint,${Number(q.limit??"50")}::integer) AS result`);
    return row.result;
  }
  async replenishment(token:string,raw:unknown){
    const q=parse(replenishmentSchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_replenishment(${tokenHash(token)},${q.from}::date,${q.to}::date,${q.after??null}::uuid,${Number(q.limit??"50")}::integer) AS result`);
    return row.result;
  }
  async replenishmentPolicy(token:string,raw:unknown){
    const q=parse(replenishmentPolicySchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_replenishment_policy(${tokenHash(token)},${q.requestId}::uuid,${q.productId}::uuid,${BigInt(q.expectedVersion)}::bigint,${q.leadDays}::integer,${q.safetyDays}::integer,${q.shelfDays}::integer) AS result`);
    return row.result;
  }
  async offlineReserveBatch(token:string,raw:unknown,proof:unknown){
    const q=parse(offlineBatchSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_offline_reserve_batch_trusted(${tokenHash(token)},${q.batchId}::uuid,${q.shiftId}::uuid,${q.terminalId}::uuid,${JSON.stringify(q.intents)}::jsonb,${q.ttlSeconds}::integer,${terminalProofHash(proof)}) AS result`)).result;
  }
  async offlineReserve(token:string,raw:unknown,proof:unknown){
    const q=parse(offlineReserveSchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_offline_reserve_trusted(${tokenHash(token)},${q.requestId}::uuid,${q.shiftId}::uuid,${q.terminalId}::uuid,${JSON.stringify(q.lines)}::jsonb,${q.ttlSeconds}::integer,${terminalProofHash(proof)}) AS result`);return row.result;
  }
  async offlineReconcile(token:string,raw:unknown,proof:unknown){
    const q=parse(offlineReconcileSchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_offline_reconcile_trusted(${tokenHash(token)},${q.canonicalPayload},${q.payloadHash},${BigInt(q.totalMinor)}::bigint,${BigInt(q.receivedMinor)}::bigint,${BigInt(q.changeMinor)}::bigint,${terminalProofHash(proof)}) AS result`);return row.result;
  }
  async offlineBudgetReserve(token:string,raw:unknown,proof:unknown){
    const q=parse(offlineBudgetReserveSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_offline_budget_reserve_trusted(${tokenHash(token)},${q.budgetId}::uuid,${q.shiftId}::uuid,${q.terminalId}::uuid,${JSON.stringify(q.lines)}::jsonb,${q.ttlSeconds}::integer,${terminalProofHash(proof)}) AS result`)).result;
  }
  async offlineBudgetReconcile(token:string,raw:unknown,proof:unknown){
    const q=parse(offlineBudgetReconcileSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_offline_budget_reconcile_trusted(${tokenHash(token)},${q.budgetId}::uuid,${q.canonicalPayload},${q.payloadHash},${BigInt(q.totalMinor)}::bigint,${BigInt(q.receivedMinor)}::bigint,${BigInt(q.changeMinor)}::bigint,${terminalProofHash(proof)}) AS result`)).result;
  }
  async offlineBudgetReview(token:string,raw:unknown){
    const q=parse(offlineBudgetReviewSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_offline_budget_review(${tokenHash(token)},${q.requestId}::uuid,${q.action},${q.reason},${q.verifiedEvidence}) AS result`)).result;
  }
  async offlineBudgetStatus(token:string,raw:unknown){
    const q=parse(offlineBudgetStatusQuery,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_offline_budget_status(${tokenHash(token)},${q.budgetId}::uuid,${q.after??null}::uuid) AS result`)).result;
  }
  async offlineBudgetReturn(token:string,raw:unknown){
    const q=parse(offlineBudgetReturnSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_offline_budget_return(${tokenHash(token)},${q.budgetId}::uuid,${q.reason},${q.verifiedQueueEmpty}) AS result`)).result;
  }
  async offlineQuoteReview(token:string,raw:unknown){
    const q=parse(offlineBudgetReviewSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_offline_quote_review(${tokenHash(token)},${q.requestId}::uuid,${q.action},${q.reason},${q.verifiedEvidence}) AS result`)).result;
  }
  async offlineQuoteStatus(token:string,raw:unknown){
    const q=parse(offlineQuoteStatusQuery,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_offline_quote_status(${tokenHash(token)},${q.requestId}::uuid) AS result`)).result;
  }
  async offlineExceptionCase(token:string,raw:unknown){
    const q=parse(offlineExceptionCaseSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_offline_exception_case(${tokenHash(token)},${q.kind},${q.requestId}::uuid) AS result`)).result;
  }
  async offlineHistoricalPrice(token:string,raw:unknown){
    const q=parse(offlineHistoricalPriceSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_offline_historical_price_approve(${tokenHash(token)},${q.kind},${q.requestId}::uuid,${q.payloadHash},${q.evidenceSha256},${BigInt(q.verifiedNetCashMinor)}::bigint,${q.reason},${q.verifiedPhysicalSale}) AS result`)).result;
  }
  async offlineTerminalEnroll(token:string,raw:unknown){
    const q=parse(terminalEnrollSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_offline_terminal_enroll(${tokenHash(token)},${q.enrollmentId}::uuid,${q.terminalId}::uuid,${q.credentialHash},${q.reason}) AS result`)).result;
  }
  async offlineTerminalRevoke(token:string,raw:unknown){
    const q=parse(terminalRevokeSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_offline_terminal_revoke(${tokenHash(token)},${q.enrollmentId}::uuid,${q.reason}) AS result`)).result;
  }
  async offlineTerminalStatus(token:string,raw:unknown){
    const q=parse(terminalStatusQuery,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_offline_terminal_status(${tokenHash(token)},${q.terminalId}::uuid) AS result`)).result;
  }
  async offlineTerminalRecover(token:string,raw:unknown){
    const q=parse(terminalRecoverSchema,raw);
    return (await this.one(Prisma.sql`SELECT retail.api_offline_terminal_recover(${tokenHash(token)},${q.kind},${q.requestId}::uuid,${q.enrollmentId}::uuid,${q.payloadHash},${q.reason},${q.verifiedEvidence}) AS result`)).result;
  }
  async offlineAbandon(token:string,raw:unknown){
    const q=parse(offlineAbandonSchema,raw);
    const row=await this.one(Prisma.sql`SELECT retail.api_offline_abandon(${tokenHash(token)},${q.requestId}::uuid,${q.reason},${q.verifiedNoPhysicalSale}) AS result`);return row.result;
  }
  movement(token:string,raw:unknown){
    const q=parse(movementSchema,raw);
    return this.one(Prisma.sql`SELECT request_id,kind::text AS kind,amount_minor FROM retail.api_cash_movement(${tokenHash(token)},${q.shiftId}::uuid,${q.requestId}::uuid,${q.kind}::retail.cash_kind,${BigInt(q.amountMinor)}::bigint,${q.reason})`);
  }
}
