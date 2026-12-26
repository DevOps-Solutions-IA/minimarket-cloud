import "reflect-metadata";
import {randomUUID} from "node:crypto";
import type {IncomingMessage,ServerResponse} from "node:http";
import {type ArgumentsHost,Body,Catch,Controller,type ExceptionFilter,Get,Headers,HttpCode,HttpException,Ip,Module,Post,Query,Res,StreamableFile,ServiceUnavailableException} from "@nestjs/common";
import {NestFactory} from "@nestjs/core";
import type {NestExpressApplication} from "@nestjs/platform-express";
import {Database,Prisma} from "./db.js";
import {AuthService} from "./auth.js";
import {ReportService} from "./reports.js";
import {RetailService} from "./retail.js";
import {bearer,openApi} from "./contracts.js";
import {traceContext} from "./trace-context.js";

const conflictCodes=["PROMOTION_PRIORITY_CONFLICT","STALE_PROMOTION_QUOTE","IDEMPOTENCY_CONFLICT","SHIFT_CLOSED","SHIFT_ALREADY_CLOSED","STALE_PRICE","INSUFFICIENT_AVAILABLE_STOCK","PRICE_UNAVAILABLE","REGISTER_UNAVAILABLE","LEGACY_STOCK_RECONCILIATION_REQUIRED","INSUFFICIENT_UNEXPIRED_STOCK","RECEIPT_EXCEEDS_ORDER","TRACKED_MOVEMENT_UNSUPPORTED","REFUND_EXCEEDS_SALE","REFUND_EXCEEDS_LOT","REFUND_LOT_EXPIRED","REFUND_UNKNOWN_COST","REFUND_CASH_INSUFFICIENT","STALE_STOCK_COUNT","PAYMENT_EXCEEDS_LIABILITY","LOT_RESERVED","SHIFT_HAS_HELD_CARTS","CART_LIMIT","CART_TRACKED_STOCK_REQUIRED","CART_NOT_HELD","CART_EXPIRED","PAYMENT_NOT_CONFIRMED","PAYMENT_SELECTION_INCOMPLETE","NONCASH_EXCEEDS_TOTAL","MIXED_REFUND_UNSUPPORTED","SHIFT_HAS_UNAPPLIED_PAYMENTS","SALE_ALREADY_PARTIALLY_REFUNDED","ELECTRONIC_REFUND_REQUIRED","DAY_ALREADY_FINALIZED","DAY_HAS_OPEN_SHIFTS","DAY_HAS_UNAPPLIED_PAYMENTS","DAY_HAS_PENDING_REFUNDS","CASH_LEDGER_DIVERGED","STALE_CREDENTIAL_VERSION","STAFF_HAS_OPEN_SHIFT","REFUND_CORRELATION_CONFLICT","REFUND_EXCEEDS_TENDER","NO_RECONCILIATION_CHANGE","STALE_REPLENISHMENT_POLICY","STALE_DELIVERY_TARGET","OFFLINE_LEASE_REQUIRED","OFFLINE_LEASE_UNAVAILABLE","PURCHASE_NOT_CANCELLABLE","SUPPLIER_RETURN_EXCEEDS_AVAILABLE","SUPPLIER_RETURN_EXCEEDS_LIABILITY","STALE_CONVERSION","DISCOUNT_AUTHORIZATION_REQUIRED","RECOVERY_EXCEEDS_CREDIT","EXPENSE_ALREADY_REVERSED","CREDIT_TERMS_REQUIRED","STALE_CREDIT_TERMS","LEGACY_OPENING_CONFLICT","TRANSFER_TARGET_NOT_TRACKED","TRANSFER_EXCEEDS_AVAILABLE"];
const validationCodes=["INVALID_PROMOTION","INVALID_LIMIT","INVALID_SHIFT_OPEN","INVALID_SHIFT_CLOSE","INVALID_CHECKOUT","INVALID_CHECKOUT_LINES","INVALID_CHECKOUT_LINE","DUPLICATE_CHECKOUT_PRODUCT","INSUFFICIENT_CASH","INVALID_CASH_MOVEMENT","INVALID_SUPPLY_COMMAND","INVALID_RECEIPT","SUPPLIER_UNAVAILABLE","SUPPLY_PRODUCT_UNAVAILABLE","PURCHASE_UNAVAILABLE","INVALID_RECONCILE_COMMAND","INVALID_REFUND","REFUND_SALE_UNAVAILABLE","INVALID_STOCK_COUNT","INVALID_SUPPLIER_PAYMENT","INVALID_FINANCE_PERIOD","INVALID_CART","INVALID_PAYMENT_SELECTION","INVALID_CANCELLATION","INVALID_CLOSURE_DAY","CLOSURE_UNAVAILABLE","INVALID_STAFF_COMMAND","INVALID_PARTIAL_REFUND","INVALID_DAY_RECONCILIATION","INVALID_REPLENISHMENT_POLICY","REPORT_UNAVAILABLE","INVALID_DELIVERY_TARGET","INVALID_OFFLINE_INTENT","INVALID_SUPPLIER_RETURN","INEXACT_CONVERSION","INVALID_WEIGHT_LABEL","DISCOUNT_EXCEEDS_GROSS","INVALID_OPERATING_EXPENSE","INVALID_CART_DISCOUNTS","INVALID_SUPPLIER_OFFSET","INVALID_STOCK_TRANSFER","INVALID_WEIGHT_READING"];
@Catch()
class ApiErrorFilter implements ExceptionFilter {
  catch(e:unknown,host:ArgumentsHost){
    const response=host.switchToHttp().getResponse<{status(n:number):{json(x:unknown):void}}>();
    let status=500,code="INTERNAL_ERROR";
    if(e instanceof HttpException){
      status=e.getStatus();const x=e.getResponse();
      code=typeof x==="object"&&x!==null&&"code" in x&&typeof x.code==="string"?x.code:status===400?"INVALID_INPUT":status===404?"NOT_FOUND":"REQUEST_REJECTED";
    } else if(e instanceof Prisma.PrismaClientKnownRequestError){
      if(e.code==="P2010"){
        const sqlstate=String(e.meta?.code??"");
        const msg=String(e.meta?.message??"");
        const has=(x:string)=>new RegExp("\\b"+x+"\\b").test(msg);
        if(has("AUTH_DENIED")||has("SESSION_INVALID")){status=401;code=has("AUTH_DENIED")?"AUTH_DENIED":"SESSION_INVALID";}
        else if(sqlstate==="42501"){status=403;code="FORBIDDEN";}
        else if(conflictCodes.some(has)){status=409;code=conflictCodes.find(has)!;}
        else if(validationCodes.some(has)){status=400;code=validationCodes.find(has)!;}
        else if(["23503","23514","23502","22007","22008","22P02"].includes(sqlstate)){status=400;code="INVALID_INPUT";}
        else if(sqlstate==="23505"){status=409;code="RESOURCE_CONFLICT";}
        else if(sqlstate==="22003"){status=400;code="INTEGER_OVERFLOW";}
        else if(["40001","40P01","55P03"].includes(sqlstate)){status=409;code="RETRY_TRANSACTION";}
      } else if(e.code==="P2034"){status=409;code="RETRY_TRANSACTION";} else if(["P1001","P1002","P2024"].includes(e.code)){status=503;code="DATABASE_UNAVAILABLE";}
    } else if(e instanceof Prisma.PrismaClientInitializationError){status=503;code="DATABASE_UNAVAILABLE";}
    response.status(status).json({code});
  }
}
@Controller("v1")
class ApiController {
  constructor(private readonly auth:AuthService,private readonly retail:RetailService,private readonly reports:ReportService,private readonly db:Database){}
  @Post("reports/delivery-target") @HttpCode(200) deliveryTarget(@Headers("authorization") value:unknown,@Body() q:unknown){return this.reports.deliveryTarget(bearer(value),q);}
  @Get("reports/closure") async closureReport(@Headers("authorization") value:unknown,@Query() q:unknown,@Res({passthrough:true}) response:{setHeader(k:string,v:string):void}){
    const r=await this.reports.closure(bearer(value),q);
    response.setHeader("X-Report-SHA256",r.sha256);
    return new StreamableFile(r.bytes,{type:"application/pdf",disposition:'attachment; filename="'+r.filename+'"',length:r.bytes.length});
  }
  @Get("operations/status") operationalStatus(@Headers("authorization") value:unknown){return this.retail.operationalStatus(bearer(value));}
  @Get("ready") async ready(){if(!await this.db.ready())throw new ServiceUnavailableException({code:"DATABASE_UNAVAILABLE"});return {status:"ready"};}
  @Get("health") health(){return {status:"ok"};}
  @Get("openapi.json") contract(){return openApi();}
  @Post("auth/recovery/issue") @HttpCode(200) issueRecovery(@Headers("authorization") value:unknown){return this.auth.issueRecovery(bearer(value));}
  @Post("auth/recovery/complete") @HttpCode(200) completeRecovery(@Body() body:unknown,@Ip() ip:string){return this.auth.completeRecovery(body,ip);}
  @Post("auth/login") @HttpCode(200) login(@Body() body:unknown,@Ip() ip:string){return this.auth.login(body,ip);}
  @Get("auth/me") me(@Headers("authorization") value:unknown){return this.auth.identity(bearer(value));}
  @Post("auth/logout") @HttpCode(200) logout(@Headers("authorization") value:unknown){return this.auth.logout(bearer(value));}
  @Get("catalog") catalog(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.catalog(bearer(value),q);}
  @Post("cash/open") @HttpCode(200) open(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.open(bearer(value),q);}
  @Post("cash/checkout") @HttpCode(200) checkout(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.checkout(bearer(value),q);}
  @Post("cash/close") @HttpCode(200) close(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.close(bearer(value),q);}
  @Post("supply/commands") @HttpCode(200) supply(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.supplyCommand(bearer(value),q);}
  @Post("catalog/import-preview") @HttpCode(200) catalogImportPreview(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.catalogImportPreview(bearer(value),q);}
  @Post("catalog/promotions/create") @HttpCode(200) promotionCreate(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.promotionCreate(bearer(value),q);}
  @Post("catalog/promotions/revoke") @HttpCode(200) promotionRevoke(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.promotionRevoke(bearer(value),q);}
  @Get("catalog/promotions") promotionList(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.promotionList(bearer(value),q);}
  @Post("cash/promotion-quote") @HttpCode(200) promotionQuote(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.promotionQuote(bearer(value),q);}
  @Get("sales/promotion-evidence") promotionEvidence(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.promotionEvidence(bearer(value),q);}
  @Post("catalog/weight-quote") @HttpCode(200) weightQuote(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.weightQuote(bearer(value),q);}
  @Get("supply/stock-audit") stockAudit(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.stockAudit(bearer(value),q);}
  @Get("supply/purchase") purchaseReport(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.purchaseReport(bearer(value),q);}
  @Get("supply/report") supplyReport(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.supplyReport(bearer(value),q);}
  @Post("reconciliation/commands") @HttpCode(200) reconcile(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.reconcileCommand(bearer(value),q);}
  @Get("reconciliation/liability") liability(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.liability(bearer(value),q);}
  @Post("sales/discount-authorize") @HttpCode(200) discountAuthorize(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.discountAuthorize(bearer(value),q);}
  @Get("sales/receipt-pdf") async saleReceiptPDF(@Headers("authorization") value:unknown,@Query() q:unknown,@Res({passthrough:true}) response:{setHeader(k:string,v:string):void}){
    const r=await this.reports.saleReceipt(bearer(value),q);
    response.setHeader("X-Report-SHA256",r.sha256);
    return new StreamableFile(r.bytes,{type:"application/pdf",disposition:'attachment; filename="'+r.filename+'"',length:r.bytes.length});
  }
  @Get("sales/receipt") saleReceipt(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.saleReceipt(bearer(value),q);}
  @Get("catalog/weight-label") weightLabel(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.weightLabel(bearer(value),q);}
  @Get("finance/operating-result") operatingResult(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.operatingResult(bearer(value),q);}
  @Get("finance/period") finance(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.financePeriod(bearer(value),q);}
  @Post("cart/commands") @HttpCode(200) cart(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.cartCommand(bearer(value),q);}
  @Get("cart/held") held(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.cartList(bearer(value),q);}
  @Get("cash/daily") daily(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.cashDaily(bearer(value),q);}
  @Post("cash/checkout-mixed") @HttpCode(200) mixed(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.mixedCheckout(bearer(value),q);}
  @Get("payments/daily") payments(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.paymentDaily(bearer(value),q);}
  @Post("sales/cancel") @HttpCode(200) cancelSale(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.cancelSale(bearer(value),q);}
  @Post("cash/finalize-day") @HttpCode(200) finalizeDay(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.finalizeDay(bearer(value),q);}
  @Get("cash/finalized-day") finalDay(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.getFinalDay(bearer(value),q);}
  @Post("staff/commands") @HttpCode(200) staffManage(@Headers("authorization") value:unknown,@Body() q:unknown){return this.auth.staffManage(bearer(value),q);}
  @Get("staff") staff(@Headers("authorization") value:unknown,@Query() q:unknown){return this.auth.staffList(bearer(value),q);}
  @Get("analytics") analytics(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.analytics(bearer(value),q);}
  @Post("cash/reconcile-day") @HttpCode(200) reconcileDay(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.reconcileDay(bearer(value),q);}
  @Get("cash/day-revisions") revisions(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.dayRevisions(bearer(value),q);}
  @Post("analytics/alerts/refresh") @HttpCode(200) refreshAlerts(@Headers("authorization") value:unknown){return this.retail.refreshAlerts(bearer(value));}
  @Get("analytics/alerts/history") alertHistory(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.alertHistory(bearer(value),q);}
  @Get("analytics/replenishment") replenishment(@Headers("authorization") value:unknown,@Query() q:unknown){return this.retail.replenishment(bearer(value),q);}
  @Post("analytics/replenishment/policy") @HttpCode(200) replenishmentPolicy(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.replenishmentPolicy(bearer(value),q);}
  @Post("offline/reserve-batch") @HttpCode(200) offlineReserveBatch(@Headers("authorization") value:unknown,@Headers("x-terminal-proof") proof:unknown,@Body() q:unknown){return this.retail.offlineReserveBatch(bearer(value),q,proof);}
  @Post("offline/reserve") @HttpCode(200) offlineReserve(@Headers("authorization") value:unknown,@Headers("x-terminal-proof") proof:unknown,@Body() q:unknown){return this.retail.offlineReserve(bearer(value),q,proof);}
  @Post("offline/reconcile") @HttpCode(200) offlineReconcile(@Headers("authorization") value:unknown,@Headers("x-terminal-proof") proof:unknown,@Body() q:unknown){return this.retail.offlineReconcile(bearer(value),q,proof);}
  @Post("offline/budget/reserve") @HttpCode(200) offlineBudgetReserve(@Headers("authorization") value:unknown,@Headers("x-terminal-proof") proof:unknown,@Body() q:unknown){return this.retail.offlineBudgetReserve(bearer(value),q,proof);}
  @Post("offline/budget/reconcile") @HttpCode(200) offlineBudgetReconcile(@Headers("authorization") value:unknown,@Headers("x-terminal-proof") proof:unknown,@Body() q:unknown){return this.retail.offlineBudgetReconcile(bearer(value),q,proof);}
  @Post("offline/budget/review") @HttpCode(200) offlineBudgetReview(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.offlineBudgetReview(bearer(value),q);}
  @Post("offline/budget/status") @HttpCode(200) offlineBudgetStatus(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.offlineBudgetStatus(bearer(value),q);}
  @Post("offline/budget/return") @HttpCode(200) offlineBudgetReturn(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.offlineBudgetReturn(bearer(value),q);}
  @Post("offline/quote/review") @HttpCode(200) offlineQuoteReview(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.offlineQuoteReview(bearer(value),q);}
  @Post("offline/quote/status") @HttpCode(200) offlineQuoteStatus(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.offlineQuoteStatus(bearer(value),q);}
  @Post("offline/exception/case") @HttpCode(200) offlineExceptionCase(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.offlineExceptionCase(bearer(value),q);}
  @Post("offline/exception/historical-price") @HttpCode(200) offlineHistoricalPrice(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.offlineHistoricalPrice(bearer(value),q);}
  @Post("offline/terminal/enroll") @HttpCode(200) offlineTerminalEnroll(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.offlineTerminalEnroll(bearer(value),q);}
  @Post("offline/terminal/revoke") @HttpCode(200) offlineTerminalRevoke(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.offlineTerminalRevoke(bearer(value),q);}
  @Post("offline/terminal/status") @HttpCode(200) offlineTerminalStatus(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.offlineTerminalStatus(bearer(value),q);}
  @Post("offline/terminal/recover") @HttpCode(200) offlineTerminalRecover(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.offlineTerminalRecover(bearer(value),q);}
  @Post("offline/abandon") @HttpCode(200) offlineAbandon(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.offlineAbandon(bearer(value),q);}
  @Post("cash/movements") @HttpCode(200) movement(@Headers("authorization") value:unknown,@Body() q:unknown){return this.retail.movement(bearer(value),q);}
}
@Module({controllers:[ApiController],providers:[Database,AuthService,RetailService,ReportService]})
class ApiModule {}
export async function createApi(){
  const app=await NestFactory.create<NestExpressApplication>(ApiModule,{logger:false,bodyParser:false,abortOnError:false});
  app.getHttpAdapter().getInstance().disable("x-powered-by");
  app.getHttpAdapter().getInstance().set("trust proxy",false);
  const metrics=app.get(Database).metrics;
  app.use((req:IncomingMessage,res:ServerResponse,next:()=>void)=>{
    const id=randomUUID(),start=process.hrtime.bigint(),trace=traceContext(req.headers.traceparent);
    res.setHeader("X-Request-ID",id);
    let observed=false;
    const complete=(status:number)=>{
      if(observed)return;observed=true;
      const durationMs=Number(process.hrtime.bigint()-start)/1e6;
      const method=["GET","POST","HEAD","OPTIONS","PUT","DELETE","PATCH"].includes(req.method??"")?req.method??"OTHER":"OTHER";
      metrics.observeHttp((req.url??"").split("?")[0]??"",method,status,durationMs);
      if(process.env.API_ACCESS_LOG==="1")console.log(JSON.stringify({event:"http_request",requestId:id,method,status,durationMs,...trace}));
    };
    res.once("finish",()=>complete(res.statusCode));
    res.once("close",()=>complete(499));
    next();
  });
  app.useBodyParser("json",{limit:"32kb"});
  app.use((_req:unknown,res:{setHeader(k:string,v:string):void},next:()=>void)=>{
    res.setHeader("Cache-Control","no-store");res.setHeader("X-Content-Type-Options","nosniff");next();
  });
  app.useGlobalFilters(new ApiErrorFilter());
  return app;
}
