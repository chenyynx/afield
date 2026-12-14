FROM node:22-alpine AS builder
WORKDIR /repo
RUN corepack enable

ARG NEXT_PUBLIC_AFIELD_CONTROL_URL=/api/control
ARG YARN_NPM_REGISTRY_SERVER=https://registry.npmjs.org
ARG COREPACK_NPM_REGISTRY=https://registry.npmjs.org
ENV NEXT_PUBLIC_AFIELD_CONTROL_URL=$NEXT_PUBLIC_AFIELD_CONTROL_URL
ENV YARN_NPM_REGISTRY_SERVER=$YARN_NPM_REGISTRY_SERVER
ENV COREPACK_NPM_REGISTRY=$COREPACK_NPM_REGISTRY
ENV NEXT_TELEMETRY_DISABLED=1

COPY vendor/aap ./vendor/aap
COPY web-v1/package.json web-v1/.yarnrc.yml ./web-v1/

WORKDIR /repo/web-v1
RUN --mount=type=cache,target=/root/.yarn/berry/cache \
    --mount=type=cache,target=/root/.cache/node/corepack \
    yarn install --no-immutable

WORKDIR /repo
COPY changelog ./changelog
COPY web-v1 ./web-v1
WORKDIR /repo/web-v1
RUN yarn build

FROM node:22-alpine AS runner
WORKDIR /app
ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1
ENV HOSTNAME=0.0.0.0
ENV PORT=3000

COPY --from=builder /repo/web-v1/.next/standalone ./
COPY --from=builder /repo/web-v1/.next/static ./.next/static
COPY --from=builder /repo/web-v1/public ./public

EXPOSE 3000
CMD ["node", "server.js"]
