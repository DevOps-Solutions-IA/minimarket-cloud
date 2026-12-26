import {BadRequestException,UnauthorizedException} from "@nestjs/common";
import {z} from "zod";
const id=z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
const integer=z.string().regex(/^(?:0|[1-9][0-9]{0,18})$/).refine(v=>BigInt(v)<=9223372036854775807n);
const positive=integer.refine(v=>v!=="0");
export const loginSchema=z.strictObject({tenantId:id,storeId:id,username:z.string().regex(/^[a-z0-9][a-z0-9._-]{2,63}$/),password:z.string().min(12).max(128),mfaCode:z.string().regex(/^[0-9]{6}$/).optional()});
export const catalogSchema=z.strictObject({after:id.optional(),limit:z.string().regex(/^(?:[1-9]|[1-9][0-9]|100)$/).optional()});
export const openSchema=z.strictObject({registerId:id,requestId:id,openingMinor:integer});
const baseCheckoutLine=z.strictObject({product_id:id,quantity:positive,price_version:positive});
const promotionQuoteHash=z.string().regex(/^[a-f0-9]{64}$/);
export const checkoutSchema=z.strictObject({shiftId:id,requestId:id,receivedMinor:integer,promotionQuote:promotionQuoteHash.optional(),lines:z.array(baseCheckoutLine.extend({discount_minor:positive.optional()})).min(1).max(100)});
export const closeSchema=z.strictObject({shiftId:id,requestId:id,countedMinor:integer});
export const movementSchema=z.strictObject({shiftId:id,requestId:id,kind:z.enum(["ENTRY","WITHDRAWAL","EXPENSE"]),amountMinor:positive,reason:z.string().trim().min(1).max(500)});
const label=(max:number)=>z.string().trim().min(1).max(max);
const commandBase={requestId:id};
export const catalogImportRowSchema=z.strictObject({productId:id,categoryId:id,sku:label(100),name:label(200),unit:z.enum(["EACH","GRAM"]),priceMinor:integer,minimum:integer,maximum:integer,codes:z.array(z.strictObject({code:label(100),kind:z.enum(["EAN","PLU","ALTERNATE"])})).max(5)});
export const catalogPreviewSchema=z.strictObject({rows:z.array(z.unknown()).min(1).max(50)});
const importIssue=z.enum(["INVALID_ROW","THRESHOLD_ORDER","DUPLICATE_PRODUCT_ID","DUPLICATE_SKU","DUPLICATE_CODE","CATEGORY_UNAVAILABLE","PRODUCT_ID_EXISTS","SKU_EXISTS","CODE_EXISTS"]);
export const catalogPreviewRowsSchema=z.array(z.strictObject({rowNumber:z.number().int().min(1).max(50),errors:z.array(importIssue)}));
export const catalogPreviewResultSchema=z.object({canImport:z.boolean(),basis:z.literal("ADVISORY_SNAPSHOT"),rows:catalogPreviewRowsSchema});
export const weightQuoteSchema=z.strictObject({productId:id,priceVersion:positive,grossGrams:integer,tareGrams:integer,resolutionGrams:positive,stable:z.boolean()});
export const weightQuoteResultSchema=z.object({productId:id,quantity:positive,priceVersion:positive,priceMinor:integer,totalMinor:integer,basis:z.literal("UNVERIFIED_SCALE_READING"),reserved:z.literal(false)});
// Promotion pricing is authoritative in SQL, durations are explicit UTC instants.
export const promotionCreateSchema=z.strictObject({id,productId:id,priority:z.number().int().min(1).max(1000000),minimumQuantity:positive,discountBps:z.number().int().min(1).max(10000),startsAt:z.iso.datetime({offset:true}),endsAt:z.iso.datetime({offset:true}),reason:label(500)});
export const promotionCreateResultSchema=z.object({id,approvedAt:z.string()});
export const promotionRevokeSchema=z.strictObject({id,requestId:id,reason:label(500)});
export const promotionRevokeResultSchema=z.object({id,revokedAt:z.string()});
export const promotionListQuery=z.strictObject({productId:id,after:id.optional(),limit:z.string().regex(/^(?:[1-9]|[1-9][0-9]|100)$/).optional()});
export const promotionListResultSchema=z.array(z.object({id,productId:id,priority:z.number().int(),minimumQuantity:positive,discountBps:z.number().int(),startsAt:z.string(),endsAt:z.string(),adminId:id,reason:z.string(),approvedAt:z.string(),revokedAt:z.string().nullable(),revokedBy:id.nullable(),revocationReason:z.string().nullable()}));
const promotionPricedLine=z.object({productId:id,quantity:positive,priceVersion:positive,grossMinor:integer,discountMinor:integer,totalMinor:integer,promotionId:id.nullable()});
export const promotionQuoteSchema=z.strictObject({shiftId:id,lines:z.array(baseCheckoutLine).min(1).max(100)});
export const promotionQuoteResultSchema=z.object({basis:z.literal("ADVISORY_ONLINE"),reserved:z.literal(false),quoteHash:promotionQuoteHash,lines:z.array(promotionPricedLine),totalMinor:integer,selectedAt:z.string()});
export const promotionEvidenceSchema=z.union([z.object({saleId:id,mode:z.literal("NO_ONLINE_PRICING_EVIDENCE")}),z.object({saleId:id,mode:z.enum(["AUTOMATIC","MANUAL"]),selectedAt:z.string(),quoteHash:promotionQuoteHash,expectedQuote:promotionQuoteHash.nullable(),lines:z.array(promotionPricedLine)})]);
const signedDecimal=z.string().regex(/^-?(?:0|[1-9][0-9]*)$/);
export const stockAuditResultSchema=z.object({
 productId:id,basis:z.literal("LEDGER_SNAPSHOT"),physicalQuantity:integer,reservedQuantity:integer,stockVersion:integer,movementCount:integer,
 ledgerPhysical:signedDecimal,ledgerReserved:signedDecimal,physicalReconciled:z.boolean(),valuationKnown:z.boolean(),
 lotQuantity:signedDecimal.nullable(),lotReserved:signedDecimal.nullable(),openingQuantity:signedDecimal.nullable(),openingCostMinor:signedDecimal.nullable(),
 valuationQuantity:signedDecimal.nullable(),expectedValueMinor:signedDecimal.nullable(),actualValueMinor:integer.nullable(),
 valuationReconciled:z.boolean().nullable(),status:z.enum(["RECONCILED","PHYSICAL_ONLY_UNVALUED","DIVERGED"])
});
export const supplySchema=z.discriminatedUnion("action",[
 z.strictObject({...commandBase,action:z.literal("weight-label-profile"),prefix:z.string().regex(/^2[0-9]$/)}),
 z.strictObject({...commandBase,action:z.literal("conversion-version"),supplierId:id,productId:id,sourceUnit:label(50),expectedVersion:integer,numerator:positive,denominator:positive}),
 z.strictObject({...commandBase,action:z.literal("receive-versioned"),orderId:id,productId:id,quantity:positive,sourceUnit:label(50),conversionVersion:positive,batch:label(100),expiresOn:z.iso.date().nullable()}),
 z.strictObject({...commandBase,action:z.literal("credit-terms-amend"),orderId:id,expectedVersion:positive,dueDate:z.iso.date(),reference:label(100),reason:label(500)}),
 z.strictObject({...commandBase,action:z.literal("credit-terms"),orderId:id,dueDate:z.iso.date(),reference:label(100)}),
 z.strictObject({...commandBase,action:z.literal("catalog-import"),rows:z.array(catalogImportRowSchema).min(1).max(50)}),
 z.strictObject({...commandBase,action:z.literal("cancel-pending-purchase"),orderId:id,reason:label(500)}),
 z.strictObject({...commandBase,action:z.literal("category"),name:label(100)}),
 z.strictObject({...commandBase,action:z.literal("supplier"),name:label(200)}),
 z.strictObject({...commandBase,action:z.literal("product"),sku:label(100),name:label(200),unit:z.enum(["EACH","GRAM"]),categoryId:id}),
 z.strictObject({...commandBase,action:z.literal("product-update"),productId:id,name:label(200),categoryId:id,active:z.boolean()}),
 z.strictObject({...commandBase,action:z.literal("code"),productId:id,code:label(100),kind:z.enum(["EAN","PLU","ALTERNATE"])}),
 z.strictObject({...commandBase,action:z.literal("price"),productId:id,priceMinor:integer,expectedVersion:integer}),
 z.strictObject({...commandBase,action:z.literal("legacy-opening-mixed"),productId:id,expectedVersion:integer,minimum:integer,maximum:integer,reference:label(100),reason:label(500),lots:z.array(z.strictObject({lotId:id,quantity:positive,costMinor:integer,batch:label(100),expiresOn:z.iso.date().nullable(),evidenceReference:label(100)})).min(2).max(100)}),
 z.strictObject({...commandBase,action:z.literal("legacy-opening"),productId:id,quantity:positive,costMinor:integer,expectedVersion:integer,minimum:integer,maximum:integer,batch:label(100),expiresOn:z.iso.date().nullable(),reference:label(100),reason:label(500)}),
 z.strictObject({...commandBase,action:z.literal("stock-transfer"),targetStoreId:id,lotId:id,quantity:positive,reference:label(100),confirmedHandover:z.literal(true)}),
 z.strictObject({...commandBase,action:z.literal("track"),productId:id,minimum:integer,maximum:integer}),
 z.strictObject({...commandBase,action:z.literal("order"),supplierId:id,lines:z.array(z.strictObject({productId:id,quantity:positive,unitCostMinor:integer})).min(1).max(50)}),
 z.strictObject({...commandBase,action:z.literal("receive-converted"),orderId:id,productId:id,quantity:positive,numerator:positive,denominator:positive,sourceUnit:label(50),batch:label(100),expiresOn:z.iso.date().nullable()}),
 z.strictObject({...commandBase,action:z.literal("receive"),orderId:id,productId:id,quantity:positive,batch:label(100),expiresOn:z.iso.date().nullable()}),
 z.strictObject({...commandBase,action:z.literal("waste"),productId:id,quantity:positive,reason:label(500)})
]);
export const purchaseReportSchema=z.strictObject({orderId:id});
export const purchaseSnapshotSchema=z.object({id,supplierId:id,status:z.enum(["OPEN","PARTIAL","RECEIVED","CANCELLED_PENDING"]),receivedCostMinor:z.string(),lines:z.array(z.object({productId:id,ordered:positive,received:integer,remaining:integer,cancelled:integer,unitCostMinor:integer,receivedCostMinor:integer}))});
export const supplyReportSchema=z.strictObject({productId:id});
export const operationalStatusSchema=z.object({asOf:z.string(),delivery:z.object({pending:integer,retry:integer,failed:integer,uncertain:integer,staleClaimed:integer,overdue:integer}),cart:z.object({held:integer,staleHeld:integer}),expiredOffline:integer,alerts:z.array(z.enum(["DELIVERY_FAILED","DELIVERY_UNCERTAIN","DELIVERY_STALE_CLAIM","DELIVERY_OVERDUE","CART_EXPIRY_OVERDUE","OFFLINE_RESOLUTION_REQUIRED"]))});
export const supplyResultSchema=z.object({id,importedIds:z.array(id).optional(),status:z.literal("CANCELLED_PENDING").optional(),version:positive.optional(),priceMinor:integer.optional(),quantity:positive.optional(),costMinor:integer.optional(),remaining:integer.optional()});
export const supplySnapshotSchema=z.object({id,sku:z.string(),quantity:integer,valuationKnown:z.boolean(),stockVersion:integer,valueMinor:integer.nullable(),minimum:integer.nullable(),maximum:integer.nullable(),sellable:integer.nullable(),alert:z.enum(["UNKNOWN","OUT","LOW","NORMAL","EXCESS"]),lotCount:integer,lots:z.array(z.object({id,batch:z.string(),expiresOn:z.string().nullable(),remaining:positive,reserved:integer})),sales:z.object({revenueMinor:z.string(),knownCostMinor:z.string(),unknownCostLines:integer,grossMarginMinor:z.string().nullable()}),refundMinor:z.string(),returnedCostMinor:z.string(),wasteCostMinor:z.string()});
export const reconcileSchema=z.discriminatedUnion("action",[
 z.strictObject({...commandBase,action:z.literal("refund"),saleId:id,productId:id,lotId:id,shiftId:id,quantity:positive,resellable:z.literal(true),reason:label(500)}),
 z.strictObject({...commandBase,action:z.literal("refund-mixed"),saleId:id,productId:id,lotId:id,shiftId:id,quantity:positive,resellable:z.literal(true),reason:label(500),cashRefundMinor:integer}),
 z.strictObject({...commandBase,action:z.literal("count"),productId:id,lotId:id,expectedVersion:integer,countedQuantity:integer,addedCostMinor:integer.nullable(),reason:label(500)}),
 z.strictObject({...commandBase,action:z.literal("supplier-return"),receiptId:id,quantity:positive,creditReference:label(100),reason:label(500),recognizeRecoverable:z.literal(true).optional()}),
 z.strictObject({...commandBase,action:z.literal("operating-expense-reverse"),expenseId:id,reason:label(500)}),
 z.strictObject({...commandBase,action:z.literal("operating-expense"),incurredOn:z.iso.date(),amountMinor:positive,category:z.enum(["RENT","UTILITIES","PAYROLL","SERVICES","OTHER"]),reference:label(100),reason:label(500),outsideCashLedger:z.literal(true)}),
 z.strictObject({...commandBase,action:z.literal("supplier-credit-offset"),returnId:id,targetOrderId:id,amountMinor:positive,reference:label(100)}),
 z.strictObject({...commandBase,action:z.literal("supplier-credit-recovery"),returnId:id,amountMinor:positive,reference:label(100)}),
 z.strictObject({...commandBase,action:z.literal("supplier-payment"),orderId:id,amountMinor:positive,reference:label(100)})
]);
export const reconcileResultSchema=z.object({id,creditMinor:integer.optional(),recoverableMinor:integer.optional(),quantity:positive.optional(),refundMinor:integer.optional(),costMinor:integer.optional(),remaining:integer.optional(),quantityDelta:z.string().optional(),costDeltaMinor:z.string().optional(),version:integer.optional(),amountMinor:positive.optional(),outstandingMinor:z.string().optional(),cashRefundMinor:integer.optional(),electronicRefundMinor:integer.optional()});
export const financePeriodSchema=z.strictObject({from:z.iso.date(),to:z.iso.date()});
export const financeSnapshotSchema=z.object({from:z.string(),to:z.string(),grossSalesMinor:z.string(),refundMinor:z.string(),netSalesMinor:z.string(),knownCostMinor:z.string(),unknownCostLines:integer,grossMarginMinor:z.string().nullable(),wasteCostMinor:z.string(),inventoryAdjustmentMinor:z.string(),cashExpenseMinor:z.string(),receiptsMinor:z.string(),recordedSupplierPaymentsMinor:z.string(),supplierCreditMinor:z.string().optional(),supplierReturnCostMinor:z.string().optional(),supplierReturnVarianceMinor:z.string().optional(),outsideCashExpenseMinor:z.string().optional(),supplierRecoveryMinor:z.string().optional(),supplierOffsetMinor:z.string().optional()});
export const discountAuthorizationSchema=z.strictObject({requestId:id,shiftId:id,lines:checkoutSchema.shape.lines,reason:label(500)});
export const discountAuthorizationResult=z.object({requestId:id,expiresAt:z.string()});
export const receiptQuery=z.strictObject({saleId:id});
export const saleReceiptSchema=z.object({saleId:id,createdAt:z.string(),currency:z.literal("COP"),store:z.string().nullable(),register:z.string().nullable(),cashierId:id,totalMinor:integer,cashMinor:integer,noncashMinor:integer,receivedMinor:integer,changeMinor:integer,kind:z.literal("COMMERCIAL_NON_FISCAL"),provenance:z.literal("RECONSTRUCTED_IMMUTABLE_LEDGER").optional(),lines:z.array(z.object({productId:id,sku:z.string().nullable(),name:z.string().nullable(),unit:z.enum(["EACH","GRAM"]),quantity:positive,priceVersion:positive,priceMinor:integer,grossMinor:integer,discountMinor:integer,totalMinor:integer}))});
export const weightLabelQuery=z.strictObject({code:z.string().regex(/^[0-9]{13}$/)});
export const weightLabelResult=z.object({productId:id,quantity:positive,priceVersion:positive,priceMinor:integer,totalMinor:integer});
export const operatingResultSchema=financeSnapshotSchema.extend({operatingResultMinor:z.string().nullable(),basis:z.literal("RECORDED_OPERATIONS_ONLY"),isCompleteAccounting:z.literal(false)});
export const liabilitySchema=z.object({orderId:id,offsetReceivedMinor:z.string().optional(),offsetAppliedMinor:z.string().optional(),recoverableMinor:z.string().optional(),recoveredMinor:z.string().optional(),dueDate:z.iso.date().optional(),creditTermsVersion:positive.optional(),creditReference:z.string().optional(),supplierCreditMinor:z.string().optional(),receivedMinor:z.string(),paidMinor:z.string(),outstandingMinor:z.string()});
const cartBase={requestId:id,shiftId:id};
const cartDiscounts=z.array(z.strictObject({product_id:id,discount_minor:positive})).min(1).max(50).optional();
export const cartSchema=z.discriminatedUnion("action",[
 z.strictObject({...cartBase,action:z.literal("hold"),ttlSeconds:z.number().int().min(30).max(1800),lines:z.array(baseCheckoutLine).min(1).max(50)}),
 z.strictObject({...cartBase,action:z.literal("release"),cartId:id}),
 z.strictObject({...cartBase,action:z.literal("checkout"),cartId:id,receivedMinor:integer,promotionQuote:promotionQuoteHash.optional(),discounts:cartDiscounts}),
 z.strictObject({...cartBase,action:z.literal("checkout-mixed"),cartId:id,receivedMinor:integer,promotionQuote:promotionQuoteHash.optional(),discounts:cartDiscounts,paymentIds:z.array(id).min(1).max(10)})
]);
export const cartListSchema=z.strictObject({shiftId:id});
export const cartResultSchema=z.object({id,status:z.enum(["HELD","RELEASED","EXPIRED","SOLD"]),expiresAt:z.string().optional(),saleId:id.optional(),totalMinor:integer.optional(),changeMinor:integer.optional(),cashMinor:integer.optional(),noncashMinor:integer.optional()});
export const cartSnapshotSchema=z.array(z.object({id,status:z.literal("HELD"),expiresAt:z.string(),lines:checkoutSchema.shape.lines}));
export const cashDailySchema=z.strictObject({day:z.iso.date()});
export const cashDailySnapshotSchema=z.object({day:z.string(),basis:z.literal("SHIFT_CLOSE_DATE"),closedShifts:integer,openingMinor:z.string(),salesMinor:z.string(),refundMinor:z.string(),entriesMinor:z.string(),withdrawalsMinor:z.string(),expensesMinor:z.string(),expectedMinor:z.string(),countedMinor:z.string(),differenceMinor:z.string(),ledgerDifferenceMinor:z.string()});
export const mixedCheckoutSchema=z.strictObject({...checkoutSchema.shape,paymentIds:z.array(id).min(1).max(10)});
export const mixedCheckoutResultSchema=z.object({id,totalMinor:integer,cashMinor:integer,noncashMinor:integer,changeMinor:integer,currency:z.literal("COP")});
export const paymentDailySchema=z.object({day:z.string(),confirmationBasis:z.literal("PROVIDER_CONFIRMATION_DATE"),saleBasis:z.literal("SALE_DATE"),confirmedCardMinor:z.string(),confirmedTransferMinor:z.string(),appliedConfirmedMinor:z.string(),unappliedConfirmedMinor:z.string(),reversedConfirmedMinor:z.string(),unappliedCount:integer,grossSalesMinor:z.string(),cashSalesMinor:z.string(),noncashSalesMinor:z.string(),completedRefundMinor:z.string(),pendingCompletedRefundMinor:z.string(),partialRefundMinor:z.string().optional(),pendingPartialRefundMinor:z.string().optional()});
export const cancelSaleSchema=z.strictObject({requestId:id,saleId:id,shiftId:id,resellable:z.literal(true),reason:label(500)});
export const cancellationResultSchema=z.object({id,saleId:id,refundMinor:integer,cashRefundMinor:integer,electronicRefundMinor:integer});
export const finalizeDaySchema=z.strictObject({requestId:id,day:z.iso.date()});
export const finalDaySnapshotSchema=z.object({id,day:z.string(),finalizedAt:z.string(),cash:cashDailySnapshotSchema,payments:paymentDailySchema,finance:financeSnapshotSchema});
const staffBase={requestId:id,targetId:id};
const newPassword=z.string().min(16).max(128);
const username=loginSchema.shape.username;
export const staffManageSchema=z.discriminatedUnion("action",[
 z.strictObject({...staffBase,action:z.literal("create"),username,password:newPassword}),
 z.strictObject({...staffBase,action:z.literal("create-admin"),username,password:newPassword,mfaSecretHex:z.string().regex(/^[0-9a-f]{40,128}$/).refine(v=>v.length%2===0),mfaCode:z.string().regex(/^[0-9]{6}$/)}),
 z.strictObject({...staffBase,action:z.literal("reset"),expectedVersion:positive,password:newPassword}),
 z.strictObject({...staffBase,action:z.literal("activate"),expectedVersion:positive}),
 z.strictObject({...staffBase,action:z.literal("deactivate"),expectedVersion:positive})
]);
export const staffResultSchema=z.object({id,version:positive});
export const staffListSnapshotSchema=z.array(z.object({id,username:z.string(),role:z.enum(["ADMIN","CASHIER"]),active:z.boolean(),version:positive}));
export const analyticsSchema=z.strictObject({...financePeriodSchema.shape,limit:catalogSchema.shape.limit});
export const analyticsSnapshotSchema=z.object({from:z.string(),to:z.string(),basis:z.literal("NET_EVENT_DATE"),products:z.array(z.object({id,sku:z.string(),name:z.string(),unit:z.enum(["EACH","GRAM"]),netQuantity:z.string(),netRevenueMinor:z.string(),knownCostMinor:z.string().nullable(),grossMarginMinor:z.string().nullable(),revenueRank:z.string(),quantityRank:z.string(),marginRank:z.string().nullable()})),alerts:z.array(z.object({id,sku:z.string(),name:z.string(),unit:z.enum(["EACH","GRAM"]),available:z.string(),minimum:integer,maximum:integer,state:z.enum(["OUT","LOW","NORMAL","EXCESS"]),nearestExpiry:z.string().nullable()})),productCount:integer,alertCount:integer});
export const recoveryCodeSchema=z.string().regex(/^[A-Za-z0-9_-]{43}$/);
export const recoveryCompleteSchema=z.strictObject({tenantId:id,storeId:id,username,recoveryCode:recoveryCodeSchema,password:newPassword,mfaSecretHex:z.string().regex(/^[0-9a-f]{40,128}$/).refine(v=>v.length%2===0),mfaCode:z.string().regex(/^[0-9]{6}$/)});
export const dayReconcileSchema=z.strictObject({requestId:id,day:z.iso.date(),reason:label(500)});
export const cursorSchema=z.strictObject({after:integer.optional(),limit:catalogSchema.shape.limit});
export const dayRevisionsSchema=z.strictObject({...cursorSchema.shape,day:z.iso.date()});
const revisionFacts=z.object({cash:cashDailySnapshotSchema,payments:paymentDailySchema,finance:financeSnapshotSchema});
export const dayRevisionSchema=z.object({id,day:z.string(),version:positive,reason:z.string(),recordedAt:z.string(),previous:revisionFacts,current:revisionFacts,status:z.enum(["UNRESOLVED","RECONCILED"])});
export const alertHistorySchema=z.array(z.object({id:positive,productId:id,type:z.enum(["OUT","LOW","EXCESS","EXPIRING","EXPIRED"]),transition:z.enum(["OPENED","RESOLVED"]),observed:z.string(),threshold:z.string(),createdAt:z.string()}));
export const alertRefreshSchema=z.object({transitions:integer});
export const replenishmentPolicySchema=z.strictObject({requestId:id,productId:id,expectedVersion:integer,leadDays:z.number().int().min(0).max(365),safetyDays:z.number().int().min(0).max(365),shelfDays:z.number().int().min(1).max(3650).nullable()});
export const replenishmentPolicyResultSchema=replenishmentPolicySchema.omit({requestId:true,expectedVersion:true}).extend({version:positive});
export const replenishmentSchema=z.strictObject({...financePeriodSchema.shape,...catalogSchema.shape});
export const replenishmentSnapshotSchema=z.object({from:z.string(),to:z.string(),asOfDay:z.string(),includesPartialDay:z.boolean(),windowDays:z.string(),basis:z.literal("NET_EVENT_DATE"),items:z.array(z.object({id,sku:z.string(),name:z.string(),unit:z.enum(["EACH","GRAM"]),policyVersion:positive.nullable(),leadDays:z.number().nullable(),safetyDays:z.number().nullable(),shelfDays:z.number().nullable(),soldQuantity:z.string(),returnedQuantity:z.string(),netDemand:z.string(),availableQuantity:z.string(),expiredQuantity:z.string(),incomingQuantity:z.string(),minimum:integer,maximum:integer,daysOfStock:z.string().nullable(),targetQuantity:z.string().nullable(),suggestedOrderQuantity:z.string().nullable(),status:z.enum(["POLICY_REQUIRED","NO_NET_DEMAND","OBSERVED"]),cappedByMaxStock:z.boolean(),cappedByShelfLife:z.boolean()}))});
export const reportQuerySchema=z.strictObject({kind:z.enum(["SHIFT","DAY"]),id});
export const deliveryTargetSchema=z.strictObject({requestId:id,expectedVersion:integer,target:label(200),enabled:z.boolean()});
export const deliveryTargetResultSchema=z.object({version:positive,enabled:z.boolean()});
export const offlineReserveSchema=z.strictObject({requestId:id,shiftId:id,terminalId:id,lines:z.array(baseCheckoutLine).min(1).max(50),ttlSeconds:z.number().int().min(30).max(1800)});
export const offlineLeaseSchema=z.object({requestId:id,tenantId:id,storeId:id,terminalId:id,shiftId:id,cashierId:id,issuedAtMs:positive,expiresAtMs:positive,ttlSeconds:z.number(),totalMinor:integer,allocations:z.array(z.object({allocationId:id,productId:id,quantity:positive,priceVersion:positive,priceMinor:integer,baseUnit:z.enum(["EACH","GRAM"])}))});
export const offlineBatchSchema=z.strictObject({batchId:id,shiftId:id,terminalId:id,ttlSeconds:z.number().int().min(30).max(1800),intents:z.array(z.strictObject({requestId:id,lines:z.array(baseCheckoutLine).min(1).max(50)})).min(2).max(10)});
export const offlineBatchResult=z.object({batchId:id,quotes:z.array(offlineLeaseSchema).min(2).max(10)});
export const offlineReconcileSchema=z.strictObject({canonicalPayload:z.string().min(1).max(24000),payloadHash:z.string().regex(/^[a-f0-9]{64}$/),totalMinor:integer,receivedMinor:integer,changeMinor:integer});
export const offlineReceiptSchema=z.object({outcome:z.literal("ACKNOWLEDGED"),tenantId:id,storeId:id,terminalId:id,requestId:id,payloadHash:z.string(),saleId:id,totalMinor:integer,receivedMinor:integer,changeMinor:integer});
export const offlineAbandonSchema=z.strictObject({requestId:id,reason:label(500),verifiedNoPhysicalSale:z.literal(true)});
export const offlineAbandonedSchema=z.object({requestId:id,status:z.literal("ABANDONED")});
export const offlineBudgetReserveSchema=offlineReserveSchema.omit({requestId:true}).extend({budgetId:id});
export const offlineBudgetGrantSchema=offlineLeaseSchema.omit({requestId:true,totalMinor:true}).extend({budgetId:id,lines:z.array(baseCheckoutLine)});
export const offlineBudgetReconcileSchema=offlineReconcileSchema.extend({budgetId:id});
export const offlineBudgetOutcomeSchema=z.discriminatedUnion("outcome",[offlineReceiptSchema,z.object({outcome:z.literal("PENDING_REVIEW"),tenantId:id,storeId:id,terminalId:id,requestId:id,payloadHash:z.string(),reason:z.string()}),z.object({outcome:z.literal("NO_PHYSICAL_SALE"),tenantId:id,storeId:id,terminalId:id,requestId:id,payloadHash:z.string()})]);
export const offlineBudgetReviewSchema=z.strictObject({requestId:id,action:z.enum(["APPROVE_LATE","NO_PHYSICAL_SALE"]),reason:label(500),verifiedEvidence:z.literal(true)});
export const offlineBudgetReviewResultSchema=z.object({requestId:id,status:z.enum(["APPROVE_LATE","NO_PHYSICAL_SALE"])});
export const offlineBudgetReturnSchema=z.strictObject({budgetId:id,reason:label(500),verifiedQueueEmpty:z.literal(true)});
export const offlineBudgetReturnedSchema=z.object({budgetId:id,status:z.literal("RETURNED")});
export const offlineBudgetStatusQuery=z.strictObject({budgetId:id,after:id.optional()});
export const offlineBudgetStatusResult=z.object({budgetId:id,state:z.enum(["ACTIVE","EXPIRED","RETURNED"]),remaining:z.array(baseCheckoutLine),pendingCount:integer,intents:z.array(z.object({requestId:id,payloadHash:z.string(),totalMinor:integer,receivedMinor:integer,changeMinor:integer,resolution:z.enum(["COMMIT","NO_PHYSICAL_SALE","PENDING_REVIEW"]),exceptionReason:z.string().nullable(),review:z.enum(["APPROVE_LATE","NO_PHYSICAL_SALE"]).nullable()})),nextAfter:id.nullable()});
export const offlineQuoteStatusQuery=z.strictObject({requestId:id});
export const offlineQuoteStatusResult=z.object({requestId:id,state:z.enum(["HELD","EXPIRED","PENDING_REVIEW","COMMIT","ABANDONED"]),payloadHash:z.string().nullable(),exceptionReason:z.string().nullable(),review:z.enum(["APPROVE_LATE","NO_PHYSICAL_SALE"]).nullable()});
export const offlineExceptionCaseSchema=z.strictObject({kind:z.enum(["QUOTE","BUDGET"]),requestId:id});
export const offlineExceptionCaseResult=z.object({kind:z.enum(["QUOTE","BUDGET"]),requestId:id,payloadHash:z.string(),firstReason:z.string(),state:z.enum(["PENDING_REVIEW","COMMIT","ABANDONED","NO_PHYSICAL_SALE"]),shiftId:id,terminalId:id,cashierId:id,reportedTotalMinor:integer,reportedReceivedMinor:integer,reportedChangeMinor:integer,observations:z.array(z.object({reason:z.string(),observedAt:z.string()})),physicalEvidenceVerified:z.literal(false)});
export const offlineHistoricalPriceSchema=z.strictObject({kind:z.enum(["QUOTE","BUDGET"]),requestId:id,payloadHash:z.string().regex(/^[a-f0-9]{64}$/),evidenceSha256:z.string().regex(/^[a-f0-9]{64}$/),verifiedNetCashMinor:integer,reason:label(500),verifiedPhysicalSale:z.literal(true)});
export const offlineHistoricalPriceResult=z.object({kind:z.enum(["QUOTE","BUDGET"]),requestId:id,status:z.literal("AUTHORIZED"),evidenceSha256:z.string()});
export const terminalEnrollSchema=z.strictObject({enrollmentId:id,terminalId:id,credentialHash:z.string().regex(/^[a-f0-9]{64}$/),reason:label(500)});
export const terminalRevokeSchema=z.strictObject({enrollmentId:id,reason:label(500)});
export const terminalEnrollmentResult=z.object({enrollmentId:id,terminalId:id,status:z.enum(["ACTIVE","REVOKED"])});
export const terminalStatusQuery=z.strictObject({terminalId:id});
export const terminalStatusResult=z.object({terminalId:id,activeEnrollmentId:id.nullable()});
export const terminalRecoverSchema=z.strictObject({kind:z.enum(["QUOTE","BUDGET"]),requestId:id,enrollmentId:id,payloadHash:z.string().regex(/^[a-f0-9]{64}$/),reason:label(500),verifiedEvidence:z.literal(true)});
export const terminalRecoverResult=z.object({requestId:id,enrollmentId:id,status:z.literal("AUTHORIZED")});
export function parse<T>(schema:z.ZodType<T>,value:unknown):T {
  const r=schema.safeParse(value);if(!r.success)throw new BadRequestException({code:"INVALID_INPUT"});return r.data;
}
export function bearer(value:unknown):string {
  if(typeof value!=="string"||!/^Bearer [A-Za-z0-9_-]{43}$/.test(value))throw new UnauthorizedException({code:"SESSION_INVALID"});
  return value.slice(7);
}
export const responseSchemas={
  identity:z.object({tenant_id:id,store_id:id,staff_id:id,role:z.enum(["ADMIN","CASHIER"])}),
  login:z.object({accessToken:z.string(),expiresAt:z.string(),tokenType:z.literal("Bearer")}),
  catalog:z.array(z.object({id,sku:z.string(),name:z.string(),base_unit:z.enum(["EACH","GRAM"]),price_minor:integer,price_version:positive,available:integer})),
  open:z.object({id,opened_at:z.string(),opening_minor:integer}),
  checkout:z.object({id,total_minor:integer,change_minor:integer,currency:z.literal("COP")}),
  close:z.object({id,expected_minor:z.string(),counted_minor:integer,difference_minor:z.string(),closed_at:z.string()}),
  movement:z.object({request_id:id,kind:z.enum(["ENTRY","WITHDRAWAL","EXPENSE"]),amount_minor:positive})
};
const jsonSchema=(s:z.ZodType)=>z.toJSONSchema(s,{target:"draft-2020-12"});
export function openApi(){
  const paths:Record<string,unknown>={};
  const error=(description:string)=>({description,content:{"application/json":{schema:jsonSchema(z.object({code:z.string()}) )}}});
  const add=(path:string,method:string,operationId:string,auth:boolean,body?:z.ZodType,result?:z.ZodType)=>{
    const operation:Record<string,unknown>={operationId,security:auth?[{bearerAuth:[]}]:[],responses:{
      "200":{description:"Successful operation",...(result?{content:{"application/json":{schema:jsonSchema(result)}}}:{})},
      "400":error("Invalid request"),"401":error("Invalid credentials or session"),"403":error("Forbidden"),"409":error("Commercial conflict"),"413":error("Payload too large"),"429":error("Rate limit"),"500":error("Internal error"),"503":error("Unavailable")
    }};
    const reserve=["offlineReserve","offlineReserveBatch","offlineBudgetReserve"].includes(operationId);
    const reconcile=["offlineReconcile","offlineBudgetReconcile"].includes(operationId);
    if(reserve||reconcile){
      operation.parameters=[{name:"x-terminal-proof",in:"header",required:reserve,schema:{type:"string",pattern:"^[A-Za-z0-9_-]{43}$"}}];
      operation.security=reserve?[{bearerAuth:[],terminalProof:[]}]:[{bearerAuth:[],terminalProof:[]},{bearerAuth:[]}];
    }
    if(body)operation.requestBody={required:true,content:{"application/json":{schema:jsonSchema(body)}}};
    if(operationId==="catalog"||operationId==="staffList")operation.parameters=[{name:"after",in:"query",schema:jsonSchema(id)},{name:"limit",in:"query",schema:{type:"string",pattern:"^(?:[1-9]|[1-9][0-9]|100)$"}}];
    if(operationId==="saleReceipt"||operationId==="saleReceiptPDF"||operationId==="promotionEvidence")operation.parameters=[{name:"saleId",in:"query",required:true,schema:jsonSchema(id)}];
    if(operationId==="promotionList")operation.parameters=[{name:"productId",in:"query",required:true,schema:jsonSchema(id)},{name:"after",in:"query",schema:jsonSchema(id)},{name:"limit",in:"query",schema:{type:"string",pattern:"^(?:[1-9]|[1-9][0-9]|100)$"}}];
    if(operationId==="weightLabel")operation.parameters=[{name:"code",in:"query",required:true,schema:jsonSchema(weightLabelQuery.shape.code)}];
    if(operationId==="supplyReport"||operationId==="stockAudit")operation.parameters=[{name:"productId",in:"query",required:true,schema:jsonSchema(id)}];
    if(operationId==="purchaseReport"||operationId==="liability")operation.parameters=[{name:"orderId",in:"query",required:true,schema:jsonSchema(id)}];
    if(operationId==="financePeriod"||operationId==="operatingResult"||operationId==="analytics")operation.parameters=["from","to"].map(name=>({name,in:"query",required:true,schema:jsonSchema(z.iso.date())}));
    if(operationId==="cartList")operation.parameters=[{name:"shiftId",in:"query",required:true,schema:jsonSchema(id)}];
    if(operationId==="cashDaily"||operationId==="paymentDaily"||operationId==="getFinalDay")operation.parameters=[{name:"day",in:"query",required:true,schema:jsonSchema(z.iso.date())}];
    if(operationId==="analytics")operation.parameters=[...["from","to"].map(name=>({name,in:"query",required:true,schema:jsonSchema(z.iso.date())})),{name:"limit",in:"query",schema:{type:"string",pattern:"^(?:[1-9]|[1-9][0-9]|100)$"}}];
    if(operationId==="dayRevisions"||operationId==="alertHistory")operation.parameters=[...(operationId==="dayRevisions"?[{name:"day",in:"query",required:true,schema:jsonSchema(z.iso.date())}]:[]),{name:"after",in:"query",schema:jsonSchema(integer)},{name:"limit",in:"query",schema:{type:"string",pattern:"^(?:[1-9]|[1-9][0-9]|100)$"}}];
    if(operationId==="replenishment")operation.parameters=[...["from","to"].map(name=>({name,in:"query",required:true,schema:jsonSchema(z.iso.date())})),{name:"after",in:"query",schema:jsonSchema(id)},{name:"limit",in:"query",schema:{type:"string",pattern:"^(?:[1-9]|[1-9][0-9]|100)$"}}];
    if(operationId==="saleReceiptPDF"){
      (operation.responses as Record<string,unknown>)["200"]={description:"Private commercial non-fiscal receipt PDF",headers:{"X-Report-SHA256":{schema:{type:"string",pattern:"^[a-f0-9]{64}$"}}},content:{"application/pdf":{schema:{type:"string",format:"binary"}}}};
    }
    if(operationId==="closureReport"){
      operation.parameters=[{name:"kind",in:"query",required:true,schema:jsonSchema(z.enum(["SHIFT","DAY"]))},{name:"id",in:"query",required:true,schema:jsonSchema(id)}];
      (operation.responses as Record<string,unknown>)["200"]={description:"Private deterministic closure PDF",headers:{"X-Report-SHA256":{schema:{type:"string",pattern:"^[a-f0-9]{64}$"}}},content:{"application/pdf":{schema:{type:"string",format:"binary"}}}};
    }
    paths[path]={[method]:operation};
  };
  add("/v1/auth/recovery/issue","post","issueRecovery",true,undefined,z.object({recoveryCode:recoveryCodeSchema}));
  add("/v1/auth/recovery/complete","post","completeRecovery",false,recoveryCompleteSchema,z.object({recovered:z.literal(true)}));
  add("/v1/auth/login","post","login",false,loginSchema,responseSchemas.login);
  add("/v1/auth/me","get","identity",true,undefined,responseSchemas.identity);
  add("/v1/auth/logout","post","logout",true,undefined,z.object({revoked:z.boolean()}));
  add("/v1/catalog","get","catalog",true,undefined,responseSchemas.catalog);
  add("/v1/cash/open","post","openShift",true,openSchema,responseSchemas.open);
  add("/v1/cash/checkout","post","checkoutCash",true,checkoutSchema,responseSchemas.checkout);
  add("/v1/cash/close","post","closeShift",true,closeSchema,responseSchemas.close);
  add("/v1/cash/movements","post","cashMovement",true,movementSchema,responseSchemas.movement);
  add("/v1/supply/commands","post","supplyCommand",true,supplySchema,supplyResultSchema);
  add("/v1/supply/report","get","supplyReport",true,undefined,supplySnapshotSchema);
  add("/v1/catalog/import-preview","post","catalogImportPreview",true,catalogPreviewSchema,catalogPreviewResultSchema);
  add("/v1/catalog/promotions","get","promotionList",true,undefined,promotionListResultSchema);
  add("/v1/catalog/promotions/create","post","promotionCreate",true,promotionCreateSchema,promotionCreateResultSchema);
  add("/v1/catalog/promotions/revoke","post","promotionRevoke",true,promotionRevokeSchema,promotionRevokeResultSchema);
  add("/v1/cash/promotion-quote","post","promotionQuote",true,promotionQuoteSchema,promotionQuoteResultSchema);
  add("/v1/sales/promotion-evidence","get","promotionEvidence",true,undefined,promotionEvidenceSchema);
  add("/v1/catalog/weight-quote","post","weightQuote",true,weightQuoteSchema,weightQuoteResultSchema);
  add("/v1/supply/stock-audit","get","stockAudit",true,undefined,stockAuditResultSchema);
  add("/v1/supply/purchase","get","purchaseReport",true,undefined,purchaseSnapshotSchema);
  add("/v1/reconciliation/commands","post","reconcileCommand",true,reconcileSchema,reconcileResultSchema);
  add("/v1/reconciliation/liability","get","liability",true,undefined,liabilitySchema);
  add("/v1/finance/period","get","financePeriod",true,undefined,financeSnapshotSchema);
  add("/v1/cart/commands","post","cartCommand",true,cartSchema,cartResultSchema);
  add("/v1/cart/held","get","cartList",true,undefined,cartSnapshotSchema);
  add("/v1/cash/daily","get","cashDaily",true,undefined,cashDailySnapshotSchema);
  add("/v1/cash/checkout-mixed","post","mixedCheckout",true,mixedCheckoutSchema,mixedCheckoutResultSchema);
  add("/v1/payments/daily","get","paymentDaily",true,undefined,paymentDailySchema);
  add("/v1/sales/cancel","post","cancelSale",true,cancelSaleSchema,cancellationResultSchema);
  add("/v1/cash/finalize-day","post","finalizeDay",true,finalizeDaySchema,finalDaySnapshotSchema);
  add("/v1/cash/finalized-day","get","getFinalDay",true,undefined,finalDaySnapshotSchema);
  add("/v1/staff/commands","post","staffManage",true,staffManageSchema,staffResultSchema);
  add("/v1/staff","get","staffList",true,undefined,staffListSnapshotSchema);
  add("/v1/analytics","get","analytics",true,undefined,analyticsSnapshotSchema);
  add("/v1/cash/reconcile-day","post","reconcileDay",true,dayReconcileSchema,dayRevisionSchema);
  add("/v1/cash/day-revisions","get","dayRevisions",true,undefined,z.array(dayRevisionSchema));
  add("/v1/analytics/alerts/refresh","post","alertRefresh",true,undefined,alertRefreshSchema);
  add("/v1/analytics/alerts/history","get","alertHistory",true,undefined,alertHistorySchema);
  add("/v1/analytics/replenishment","get","replenishment",true,undefined,replenishmentSnapshotSchema);
  add("/v1/analytics/replenishment/policy","post","replenishmentPolicy",true,replenishmentPolicySchema,replenishmentPolicyResultSchema);
  add("/v1/reports/closure","get","closureReport",true);
  add("/v1/reports/delivery-target","post","deliveryTarget",true,deliveryTargetSchema,deliveryTargetResultSchema);
  add("/v1/operations/status","get","operationalStatus",true,undefined,operationalStatusSchema);
  add("/v1/ready","get","ready",false,undefined,z.object({status:z.literal("ready")}));
  add("/v1/offline/reserve-batch","post","offlineReserveBatch",true,offlineBatchSchema,offlineBatchResult);
  add("/v1/offline/reserve","post","offlineReserve",true,offlineReserveSchema,offlineLeaseSchema);
  add("/v1/offline/reconcile","post","offlineReconcile",true,offlineReconcileSchema,offlineBudgetOutcomeSchema);
  add("/v1/offline/budget/reserve","post","offlineBudgetReserve",true,offlineBudgetReserveSchema,offlineBudgetGrantSchema);
  add("/v1/offline/budget/reconcile","post","offlineBudgetReconcile",true,offlineBudgetReconcileSchema,offlineBudgetOutcomeSchema);
  add("/v1/offline/budget/review","post","offlineBudgetReview",true,offlineBudgetReviewSchema,offlineBudgetReviewResultSchema);
  add("/v1/offline/budget/status","post","offlineBudgetStatus",true,offlineBudgetStatusQuery,offlineBudgetStatusResult);
  add("/v1/offline/budget/return","post","offlineBudgetReturn",true,offlineBudgetReturnSchema,offlineBudgetReturnedSchema);
  add("/v1/offline/quote/review","post","offlineQuoteReview",true,offlineBudgetReviewSchema,offlineBudgetReviewResultSchema);
  add("/v1/offline/quote/status","post","offlineQuoteStatus",true,offlineQuoteStatusQuery,offlineQuoteStatusResult);
  add("/v1/offline/exception/case","post","offlineExceptionCase",true,offlineExceptionCaseSchema,offlineExceptionCaseResult);
  add("/v1/offline/exception/historical-price","post","offlineHistoricalPrice",true,offlineHistoricalPriceSchema,offlineHistoricalPriceResult);
  add("/v1/offline/terminal/enroll","post","offlineTerminalEnroll",true,terminalEnrollSchema,terminalEnrollmentResult);
  add("/v1/offline/terminal/revoke","post","offlineTerminalRevoke",true,terminalRevokeSchema,terminalEnrollmentResult);
  add("/v1/offline/terminal/status","post","offlineTerminalStatus",true,terminalStatusQuery,terminalStatusResult);
  add("/v1/offline/terminal/recover","post","offlineTerminalRecover",true,terminalRecoverSchema,terminalRecoverResult);
  add("/v1/offline/abandon","post","offlineAbandon",true,offlineAbandonSchema,offlineAbandonedSchema);
  add("/v1/sales/discount-authorize","post","discountAuthorize",true,discountAuthorizationSchema,discountAuthorizationResult);
  add("/v1/sales/receipt-pdf","get","saleReceiptPDF",true);
  add("/v1/sales/receipt","get","saleReceipt",true,undefined,saleReceiptSchema);
  add("/v1/catalog/weight-label","get","weightLabel",true,undefined,weightLabelResult);
  add("/v1/finance/operating-result","get","operatingResult",true,undefined,operatingResultSchema);
  add("/v1/health","get","health",false,undefined,z.object({status:z.literal("ok")}));
  return {openapi:"3.1.0",info:{title:"Minimarket Cloud API",version:"0.1.0",description:"F01 laboratory API; not production-certified."},paths,components:{securitySchemes:{bearerAuth:{type:"http",scheme:"bearer"},terminalProof:{type:"apiKey",in:"header",name:"x-terminal-proof"}}}};
}
