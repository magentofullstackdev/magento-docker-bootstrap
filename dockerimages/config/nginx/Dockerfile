FROM nginx:1.30-alpine

LABEL org.opencontainers.image.authors="Sergiu Ro. <sergiu.ro@magentofullstack.dev>"
LABEL org.opencontainers.image.source="https://magentofullstack.dev"
LABEL org.opencontainers.image.title="magento-docker-bootstrap / nginx"
LABEL org.opencontainers.image.licenses="MIT"

# Host UID/GID for the nginx worker user, so static files in httpdocs/ are
# read with the same identity that owns them on the host (works with a
# restrictive umask too). The master process stays root.
ARG USER_UID=1000
ARG USER_GID=1000

# The image knows nothing about the project: the domain arrives as SITE_HOST
# at run time (compose.yaml), so changing it needs no rebuild.
ENV SITE_HOST=magento.local

EXPOSE 80 443

RUN apk add --no-cache openssl gettext bash

# Remap the nginx user/group in place (busybox has no usermod -o; editing
# passwd/group directly tolerates an id that already exists, e.g. gid 20).
RUN set -eux; \
    sed -i "s/^nginx:x:[0-9]*:[0-9]*:/nginx:x:${USER_UID}:${USER_GID}:/" /etc/passwd; \
    sed -i "s/^nginx:x:[0-9]*:/nginx:x:${USER_GID}:/" /etc/group; \
    chown -R nginx:nginx /var/cache/nginx /var/log/nginx; \
    id nginx

# The TLS certificate is chosen at container start (entrypoint.sh): the one
# from `make cert` when there is one, a self-signed one otherwise.
RUN mkdir -p /etc/nginx/certs/magento_site /etc/nginx/certs/host

# Pick the certificate and substitute env vars into the vhost template at
# container start, then run nginx.
COPY entrypoint.sh /docker-entrypoint.d/40-render-vhost.sh
RUN chmod +x /docker-entrypoint.d/40-render-vhost.sh

USER root
CMD ["nginx", "-g", "daemon off;"]
