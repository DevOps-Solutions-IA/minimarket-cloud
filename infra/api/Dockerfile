FROM node@sha256:363e1587494626837fa7f9a23bdb453d13b0ff3c67c705c2805cfc69c2d2fad7 AS build
WORKDIR /app
RUN npm install --global --ignore-scripts pnpm@10.16.0
COPY package.json pnpm-lock.yaml ./
RUN pnpm install --frozen-lockfile --ignore-scripts
COPY prisma ./prisma
COPY tsconfig.api.json ./
COPY apps/api/src ./apps/api/src
RUN DATABASE_URL=postgresql://unused:unused@127.0.0.1:1/unused pnpm prisma:generate \
 && pnpm build:api \
 && CI=true pnpm prune --prod --ignore-scripts
FROM node@sha256:363e1587494626837fa7f9a23bdb453d13b0ff3c67c705c2805cfc69c2d2fad7 AS runtime
WORKDIR /app
ENV NODE_ENV=production API_CONTAINER_MODE=1 API_BIND_HOST=0.0.0.0 API_PORT=3302 API_ACCESS_LOG=1 API_METRICS_LOG=1
COPY --from=build /app/package.json ./package.json
COPY --from=build /app/node_modules ./node_modules
COPY --from=build /app/dist/api ./dist/api
USER 1000:1000
EXPOSE 3302
HEALTHCHECK --interval=15s --timeout=5s --start-period=20s --retries=3 CMD ["node","-e","fetch('http://127.0.0.1:3302/v1/ready',{signal:AbortSignal.timeout(3500)}).then(r=>{if(!r.ok)process.exitCode=1}).catch(()=>{process.exitCode=1})"]
CMD ["node","dist/api/main.js"]
