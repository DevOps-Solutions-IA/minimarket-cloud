import {Injectable,InternalServerErrorException,ServiceUnavailableException} from "@nestjs/common";
import {PDFDocument,StandardFonts,rgb, type PDFFont,type PDFPage} from "pdf-lib";
import {createHash} from "node:crypto";
import {z} from "zod";
import {Database,Prisma} from "./db.js";
import {tokenHash} from "./credentials.js";
import {parse,reportQuerySchema,deliveryTargetSchema,saleReceiptSchema,receiptQuery} from "./contracts.js";

const scalar=z.union([z.string(),z.number(),z.boolean(),z.null()]);
const facts=z.record(z.string(),scalar);
const reportSchema=z.object({
 version:z.literal(1),kind:z.enum(["SHIFT","DAY"]),id:z.string(),capturedAt:z.string(),
 openedAt:z.string().optional(),closedAt:z.string().optional(),day:z.string().optional(),
 identity:facts,inventory:z.object({knownValueMinor:z.string(),unknownValuationCount:z.string(),productCount:z.string(),outCount:z.string(),lowCount:z.string(),exceptions:z.array(facts)}),
 cash:facts.optional(),sales:facts.optional(),refunds:facts.optional(),
 daily:z.object({cash:facts,payments:facts,finance:facts}).optional()
}).refine(s=>s.kind==="SHIFT"?!!s.cash&&!!s.sales&&!!s.refunds:!!s.daily);
type Report=z.infer<typeof reportSchema>;
const labels:Record<string,string>={
 store:"Establecimiento",register:"Caja",cashier:"Cajero",closedBy:"Responsable",day:"Día",basis:"Base del informe",
 openingMinor:"Fondo inicial",salesMinor:"Ventas en efectivo",entriesMinor:"Entradas",withdrawalsMinor:"Retiros",
 expensesMinor:"Gastos",expectedMinor:"Efectivo esperado",countedMinor:"Efectivo contado",differenceMinor:"Diferencia",
 ledgerDifferenceMinor:"Diferencia del libro",closedShifts:"Cajas cerradas",grossSalesMinor:"Ventas brutas",
 cashSalesMinor:"Ventas en efectivo",noncashSalesMinor:"Ventas electrónicas",cardMinor:"Tarjeta",transferMinor:"Transferencia",
 knownCostMinor:"Costo conocido",unknownCostLines:"Líneas sin costo conocido",refundMinor:"Devoluciones",
 cashRefundMinor:"Reintegros en efectivo",returnedCostMinor:"Costo recuperado",netSalesMinor:"Ventas netas",
 grossMarginMinor:"Margen bruto",wasteCostMinor:"Costo de mermas",inventoryAdjustmentMinor:"Ajuste de inventario",supplierCreditMinor:"Créditos de proveedores",supplierReturnCostMinor:"Costo de mercancía devuelta",supplierReturnVarianceMinor:"Diferencia crédito y costo",
 cashExpenseMinor:"Gastos de caja",outsideCashExpenseMinor:"Gastos externos a caja",supplierRecoveryMinor:"Créditos de proveedor recuperados",supplierOffsetMinor:"Créditos compensados con cuentas por pagar",receiptsMinor:"Compras recibidas",recordedSupplierPaymentsMinor:"Pagos a proveedores",
 confirmedCardMinor:"Tarjeta confirmada",confirmedTransferMinor:"Transferencia confirmada",appliedConfirmedMinor:"Confirmaciones aplicadas",
 unappliedConfirmedMinor:"Confirmaciones pendientes",reversedConfirmedMinor:"Confirmaciones revertidas",unappliedCount:"Confirmaciones sin aplicar",
 completedRefundMinor:"Reintegros electrónicos completos",pendingCompletedRefundMinor:"Reintegros completos pendientes",
 partialRefundMinor:"Reintegros electrónicos parciales",pendingPartialRefundMinor:"Reintegros parciales pendientes",
 confirmationBasis:"Base de confirmaciones",saleBasis:"Base de ventas",from:"Desde",to:"Hasta"
};
function money(value:string){
 if(!/^-?\d+$/.test(value))return value;
 const n=BigInt(value),abs=n<0n?-n:n;
 return (n<0n?"-":"")+"COP "+(abs/100n).toString().replace(/\B(?=(\d{3})+(?!\d))/g,".")+","+String(abs%100n).padStart(2,"0");
}
function safe(font:PDFFont,value:string):string{
 return Array.from(value.normalize("NFC")).map(ch=>{
  if(/[\p{Cc}\p{Cf}]/u.test(ch))return " ";
  try{font.encodeText(ch);return ch;}catch{return "[U+"+ch.codePointAt(0)!.toString(16).toUpperCase()+"]";}
 }).join("");
}
export async function renderClosureReport(raw:unknown):Promise<Uint8Array>{
 const parsed=reportSchema.safeParse(raw);
 if(!parsed.success)throw new InternalServerErrorException({code:"REPORT_SNAPSHOT_INVALID"});
 const r:Report=parsed.data;
 if(r.inventory.exceptions.length>10000)throw new ServiceUnavailableException({code:"REPORT_SIZE_LIMIT"});
 const doc=await PDFDocument.create({updateMetadata:false});
 doc.setTitle("Minimarket Cloud - Cierre "+r.kind+" "+r.id);
 doc.setAuthor("DevOps Solutions IA");doc.setCreator("Minimarket Cloud reports v1");
 doc.setProducer("Minimarket Cloud reports v1");doc.setCreationDate(new Date(r.capturedAt));doc.setModificationDate(new Date(r.capturedAt));
 const regular=await doc.embedFont(StandardFonts.Helvetica),bold=await doc.embedFont(StandardFonts.HelveticaBold);
 let page:PDFPage,y=0;
 const ink=rgb(.11,.16,.22),accent=rgb(.06,.34,.42),muted=rgb(.35,.40,.45);
 function newPage(){
  page=doc.addPage([595.28,841.89]);
  page.drawRectangle({x:0,y:790,width:595.28,height:52,color:accent});
  page.drawText("MINIMARKET CLOUD",{x:42,y:810,size:18,font:bold,color:rgb(1,1,1)});
  y=768;
 }
 function line(value:string,heading=false){
  const font=heading?bold:regular,size=heading?12:10;
  const clean=safe(font,value);
  let chunk="";
  for(const ch of clean){
   if(font.widthOfTextAtSize(chunk+ch,size)>510&&chunk){emit(chunk);chunk="";}
   chunk+=ch;
  }
  if(chunk)emit(chunk);
  function emit(s:string){
   if(y<55)newPage();
   page.drawText(s,{x:42,y,size,font,color:heading?accent:ink});
   y-=heading?20:15;
  }
 }
 function section(title:string,fields:Record<string,string|number|boolean|null>){
  if(y<95)newPage();y-=8;line(title,true);
  for(const [key,value] of Object.entries(fields)){
   const formatted=value===null?"No disponible":key.endsWith("Minor")?money(String(value)):String(value);
   line((labels[key]??key)+": "+formatted);
  }
 }
 newPage();
 line(r.kind==="SHIFT"?"Informe de cierre de caja":"Informe consolidado diario",true);
 line("ID: "+r.id);line("Captura: "+r.capturedAt);
 if(r.day)line("Jornada: "+r.day+" (America/Bogota)");
 if(r.openedAt)line("Apertura: "+r.openedAt);
 if(r.closedAt)line("Cierre: "+r.closedAt);
 line("Informe interno no fiscal. Importes COP con escala 2.");
 section("Identificación",r.identity);
 if(r.kind==="SHIFT"){
  section("Arqueo",r.cash!);section("Ventas y medios de pago",r.sales!);section("Devoluciones",r.refunds!);
 }else{
  section("Arqueo consolidado",r.daily!.cash);
  section("Confirmaciones y reintegros electrónicos",r.daily!.payments);
  section("Ventas, costos y mermas",r.daily!.finance);
 }
 section("Inventario observado al capturar el informe",{
  "Valor conocido":money(r.inventory.knownValueMinor),
  "Productos sin valoración":r.inventory.unknownValuationCount,
  "Productos observados":r.inventory.productCount,"Agotados":r.inventory.outCount,"Stock bajo":r.inventory.lowCount
 });
 line("No equivale a inventario histórico de fin de jornada si la captura fue posterior.");
 if(r.inventory.exceptions.length){line("Excepciones de inventario",true);
  for(const item of r.inventory.exceptions){
   line(String(item.sku)+" | "+String(item.name)+" | "+String(item.unit)+" | "+String(item.state));
   line("Existencia: "+String(item.onHand)+"; reserva: "+String(item.reserved)+"; disponible: "+(item.available??"N/D")+"; mínimo: "+(item.minimum??"N/D"));
  }
 }
 const pages=doc.getPages();
 pages.forEach((p,i)=>p.drawText("Privado - DevOps Solutions IA | "+(i+1)+" / "+pages.length,{x:42,y:28,size:9,font:regular,color:muted}));
 return doc.save({useObjectStreams:false,addDefaultPage:false,updateFieldAppearances:false});
}
export async function renderSaleReceipt(raw:unknown):Promise<Uint8Array>{
 const parsed=saleReceiptSchema.safeParse(raw);
 if(!parsed.success||parsed.data.lines.length<1||parsed.data.lines.length>100)throw new InternalServerErrorException({code:"REPORT_SNAPSHOT_INVALID"});
 const r=parsed.data,doc=await PDFDocument.create({updateMetadata:false});
 doc.setTitle("Minimarket Cloud - Comprobante "+r.saleId);
 doc.setAuthor("DevOps Solutions IA");doc.setCreator("Minimarket Cloud receipt v1");doc.setProducer("Minimarket Cloud receipt v1");
 doc.setCreationDate(new Date(r.createdAt));doc.setModificationDate(new Date(r.createdAt));
 const font=await doc.embedFont(StandardFonts.Helvetica),bold=await doc.embedFont(StandardFonts.HelveticaBold);
 let page:PDFPage,y=0;
 function newPage(){page=doc.addPage([595.28,841.89]);page.drawRectangle({x:0,y:790,width:595.28,height:52,color:rgb(.06,.34,.42)});page.drawText("MINIMARKET CLOUD",{x:42,y:810,size:18,font:bold,color:rgb(1,1,1)});y=765;}
 function line(value:string,strong=false){
  const face=strong?bold:font,size=strong?12:10;let chunk="";
  for(const ch of safe(face,value)){if(face.widthOfTextAtSize(chunk+ch,size)>510&&chunk){emit(chunk);chunk="";}chunk+=ch;}if(chunk)emit(chunk);
  function emit(text:string){if(y<55)newPage();page.drawText(text,{x:42,y,size,font:face,color:rgb(.11,.16,.22)});y-=strong?20:15;}
 }
 newPage();line("Comprobante comercial no fiscal",true);line("Venta: "+r.saleId);line("Fecha: "+r.createdAt);line("Establecimiento: "+(r.store??"No consta en el original"));line("Caja: "+(r.register??"No consta en el original"));
 if(r.provenance==="RECONSTRUCTED_IMMUTABLE_LEDGER")line("Reconstrucción de registros históricos; identificación descriptiva no conservada.");
 for(const item of r.lines){line(item.sku===null||item.name===null?"Producto ID: "+item.productId:item.sku+" | "+item.name,true);line(item.quantity+" "+item.unit+" | Bruto: "+money(item.grossMinor)+" | Descuento: "+money(item.discountMinor));line("Neto: "+money(item.totalMinor));}
 line("TOTAL: "+money(r.totalMinor),true);line("Efectivo: "+money(r.cashMinor));line("Electrónico: "+money(r.noncashMinor));line("Recibido en efectivo: "+money(r.receivedMinor));line("Cambio: "+money(r.changeMinor));line("No sustituye factura electrónica ni documento fiscal.");
 const pages=doc.getPages();pages.forEach((p,i)=>p.drawText("DevOps Solutions IA | "+(i+1)+" / "+pages.length,{x:42,y:28,size:9,font,color:rgb(.35,.40,.45)}));
 return doc.save({useObjectStreams:false,addDefaultPage:false,updateFieldAppearances:false});
}
@Injectable()
export class ReportService {
 constructor(private readonly db:Database){}
 async deliveryTarget(token:string,raw:unknown){
  const q=parse(deliveryTargetSchema,raw);
  const [row]=await this.db.query<{result:unknown}>(Prisma.sql`SELECT retail.api_delivery_target(${tokenHash(token)},${q.requestId}::uuid,${BigInt(q.expectedVersion)}::bigint,${q.target},${q.enabled}) AS result`);
  if(!row)throw new InternalServerErrorException({code:"UNEXPECTED_RESULT"});
  return row.result;
 }
 async saleReceipt(token:string,raw:unknown){
  const q=parse(receiptQuery,raw);
  const [row]=await this.db.query<{snapshot:unknown}>(Prisma.sql`SELECT retail.api_sale_receipt(${tokenHash(token)},${q.saleId}::uuid) AS snapshot`);
  if(!row)throw new InternalServerErrorException({code:"REPORT_SNAPSHOT_INVALID"});
  const bytes=Buffer.from(await renderSaleReceipt(row.snapshot));
  return {bytes,sha256:createHash("sha256").update(bytes).digest("hex"),filename:"venta-"+q.saleId+".pdf"};
 }
 async closure(token:string,raw:unknown){
  const q=parse(reportQuerySchema,raw);
  const [row]=await this.db.query<{snapshot:unknown}>(Prisma.sql`SELECT retail.api_closure_report(${tokenHash(token)},${q.kind},${q.id}::uuid) AS snapshot`);
  if(!row)throw new InternalServerErrorException({code:"REPORT_SNAPSHOT_INVALID"});
  const bytes=Buffer.from(await renderClosureReport(row.snapshot));
  return {bytes,sha256:createHash("sha256").update(bytes).digest("hex"),filename:"cierre-"+q.kind.toLowerCase()+"-"+q.id+".pdf"};
 }
}
