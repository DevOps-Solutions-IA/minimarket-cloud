FROM node@sha256:59135993a4302ab1a0934d462b54ae756d6826c5d29122f26ea27478928689f0 AS build
WORKDIR /app
ARG SOURCE_DATE_EPOCH=0
RUN npm install --global --ignore-scripts pnpm@10.16.0
COPY package.json pnpm-lock.yaml ./
RUN pnpm install --frozen-lockfile --ignore-scripts
COPY prisma ./prisma
COPY tsconfig.api.json ./
COPY apps/api/src ./apps/api/src
RUN DATABASE_URL=postgresql://unused:unused@127.0.0.1:1/unused pnpm prisma:generate \
 && pnpm build:api \
 && CI=true pnpm prune --prod --ignore-scripts
# Normalize package-manager volatile timestamps and all source/runtime copy mtimes.
# The package graph, versions, binaries and generated program content are unchanged.
RUN node -e 'const fs=require("node:fs");const e=Number(process.env.SOURCE_DATE_EPOCH);if(!Number.isSafeInteger(e)||e<0||e>253402300799)throw Error("Invalid SOURCE_DATE_EPOCH");const p="/app/node_modules/.modules.yaml";const s=fs.readFileSync(p,"utf8");if((s.match(/^prunedAt: .*$/gm)||[]).length!==1)throw Error("Unexpected pnpm prune metadata");fs.writeFileSync(p,s.replace(/^prunedAt: .*$/m,"prunedAt: "+new Date(e*1000).toUTCString()));const q="/app/node_modules/.pnpm-workspace-state-v1.json";const x=JSON.parse(fs.readFileSync(q,"utf8"));if(typeof x.lastValidatedTimestamp!=="number")throw Error("Unexpected pnpm workspace metadata");x.lastValidatedTimestamp=e*1000;fs.writeFileSync(q,JSON.stringify(x))' \
 && find /app -xdev -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +
FROM gcr.io/distroless/nodejs22-debian13@sha256:c9dc1b97b3c2bf6cc2186429f2f074e6f3e47d44aca76a96bee6850e1beaf684 AS runtime
WORKDIR /app
ENV PATH=/nodejs/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin NODE_ENV=production API_CONTAINER_MODE=1 API_BIND_HOST=0.0.0.0 API_PORT=3302 API_ACCESS_LOG=1 API_METRICS_LOG=1
COPY --from=build /app/package.json ./package.json
COPY --from=build /app/node_modules ./node_modules
COPY --from=build /app/dist/api ./dist/api
USER 1000:1000
EXPOSE 3302
HEALTHCHECK --interval=15s --timeout=5s --start-period=20s --retries=3 CMD ["node","-e","fetch('http://127.0.0.1:3302/v1/ready',{signal:AbortSignal.timeout(3500)}).then(r=>{if(!r.ok)process.exitCode=1}).catch(()=>{process.exitCode=1})"]
ENTRYPOINT []
CMD ["node","dist/api/main.js"]
