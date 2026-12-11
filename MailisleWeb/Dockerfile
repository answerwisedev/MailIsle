FROM node:22-alpine AS build
WORKDIR /app
ENV NUXT_TELEMETRY_DISABLED=1

COPY package.json package-lock.json ./
RUN npm ci --legacy-peer-deps --no-audit --no-fund --registry=https://mirrors.cloud.tencent.com/npm/

COPY . .
RUN npm run build && npm test

FROM node:22-alpine
WORKDIR /app
RUN apk add --no-cache curl
ARG SOURCE_REVISION=development
ENV NODE_ENV=production
ENV HOST=0.0.0.0
ENV PORT=3000
ENV APP_REVISION=${SOURCE_REVISION}

COPY --from=build /app/.output ./.output
EXPOSE 3000
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD curl --fail --silent http://127.0.0.1:3000/healthz >/dev/null || exit 1

CMD ["node", ".output/server/index.mjs"]
