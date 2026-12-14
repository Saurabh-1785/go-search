FROM node:22-alpine AS build
WORKDIR /app
COPY frontend/package*.json ./
RUN npm ci
COPY frontend/ ./
RUN npm run build

FROM nginx:stable-alpine
# Defaults suit Docker Compose; Azure overrides them (see azure.sh).
ENV GO_UPSTREAM=go:8080 AI_UPSTREAM=ai:8000 NGINX_RESOLVER=127.0.0.11
COPY deployement/frontend.conf.template /etc/nginx/templates/default.conf.template
COPY --from=build /app/dist/ /usr/share/nginx/html/
