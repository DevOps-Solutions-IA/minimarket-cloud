# Acceptance engineering — baseline
Estos mínimos de laboratorio son decisiones de diseño provisionales; no sustituyen SLO comerciales ni autorización AWS. Mantener los 43 contratos originales; cada ID requiere comandos reproducibles, negativos, logs y SHA. No reducir umbrales para aprobar.
| Grupo | Evidencia requerida |
| --- | --- |
| B01-B03 | OpenAPI sin drift, ER/ADR, matriz permisos y prueba cross-tenant, revocación y MFA admin; importación atómica o errores por fila, códigos duplicados rechazados |
| B04-B06 | Conversión exacta y redondeo determinista; FEFO, merma y devolución; Kardex conciliado, dos compradores concurrentes y recepciones parciales idempotentes |
| B07-B09 | Checkout repetido 100 veces con la misma clave produce una venta; competencia por última unidad sin sobreventa; rollback ante error parcial, devoluciones acotadas; arqueo y rentabilidad reconciliados contra dataset conocido |
| B10-B12 | Fixtures con cantidades y pesos distintos, deduplicación de alertas; PDF parseado y conciliado; evento auténtico de conexión/entrega del aprovisionador Baileys y recepción de PDF en cuenta autorizada |
| B13-B15 | Lectura física estable, tara, impresión y desconexión; caída de red/reinicio/reintentos con cola durable y stock reservado; validación fiscal real cuando aplique |
| B16-B19 | PostgreSQL real, migraciones, datos persistentes, IaC reproducible, staging autorizado; restauración aislada y medición RPO/RTO; alertas por fallos inyectados controladamente |
| B20-B23 | Threat model y ASVS aplicable, análisis dependencias/secretos, cero hallazgos críticos/altos explotables pendientes; SBOM y artefactos por digest; staging smoke y contrato SDK |
## Perfil inicial de laboratorio
Dataset sintético: 10.000 SKU, 100.000 movimientos, 10 cajas concurrentes, 20 usuarios lectura; al menos 30 min carga estable y ráfaga de 60 s. Medir p95 lectura catálogo <=250 ms, checkout <=800 ms sin proveedor externo, error inesperado <0.1%, cero pérdida/duplicación/stock negativo. Medir p99, CPU/memoria, cola, disco y recuperación. Repetir en entorno comparable y documentar recursos; no extrapolar a producción. RPO objetivo <=15 min y RTO <=60 min sujetos a presupuesto y prueba real.
## Gates externos
D02 hardware, D03 fiscal, D04 AWS/SLO, D05 WhatsApp, D06 revisión y dispositivos. Implementar contratos independientes sin esperar credenciales; bloquear certificación de controles externos hasta evidencia real. No simular aceptación ni crear recursos de pago sin autorización.
## CI
Mantener job governance requerido. Añadir jobs reales de formato, lint, tipos, dominio, integración PostgreSQL, contratos, concurrencia, Rust, IaC, seguridad, build y smoke. Antes de PR listo para revisión, hacer obligatorios los checks aplicables en protección de main con autorización de administración. PR draft mientras alcance incompleto; nunca autoaprobar. Evidencia pública solo sintética y redactada; evidencias privadas referenciadas por hash.
