FROM node:24-slim@sha256:c86ecead9e55a5210ac1727de38a4ca840bf03dcaf34dc9749addbf383b1920c AS deps

ENV npm_config_update_notifier=false \
    npm_config_audit=false \
    npm_config_fund=false

WORKDIR /docs
RUN chown node:node /docs
USER node

COPY --chown=node:node package.json package-lock.json ./
RUN npm ci --ignore-scripts


FROM gcr.io/distroless/nodejs24-debian13:nonroot@sha256:b8cec4b2f2126ff7bd034ec9ac207ffb3272667dfdc48376e3b035d3270549ba

ENV ASTRO_TELEMETRY_DISABLED=1

WORKDIR /docs
COPY --from=deps --chown=0:0 /docs/node_modules ./node_modules
COPY --chown=0:0 package.json tsconfig.json ./

ENTRYPOINT ["/nodejs/bin/node", "node_modules/astro/bin/astro.mjs"]
CMD ["dev", "--host", "0.0.0.0"]
