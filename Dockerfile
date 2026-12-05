ARG NODE_VERSION=24

# build de la spa con todas las dependencias
FROM node:${NODE_VERSION}-trixie-slim AS build
ENV PNPM_HOME=/pnpm PATH=/pnpm:$PATH CI=true COREPACK_ENABLE_DOWNLOAD_PROMPT=0
RUN corepack enable
WORKDIR /app
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
RUN --mount=type=cache,id=pnpm-store,target=/pnpm/store \
    pnpm install --frozen-lockfile
COPY tsconfig.json vite.config.ts index.html ./
COPY src ./src
RUN pnpm run build

# runtime nginx sin privilegios en el puerto 8080
FROM nginxinc/nginx-unprivileged:stable-alpine AS runtime
# La imagen oficial puede traer paquetes de Alpine sin parchear (Grype detectó CVEs en curl,
# busybox y brotli): se actualizan como root y luego se vuelve al usuario sin privilegios.
USER root
RUN apk upgrade --no-cache
COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY --from=build /app/dist /usr/share/nginx/html
USER nginx
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
  CMD wget -q --spider http://127.0.0.1:8080/ || exit 1
