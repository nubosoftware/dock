# One image, two programs: src/main.ts (control service) and src/relay-main.ts (relay).
FROM node:22-alpine
WORKDIR /app
COPY package.json package-lock.json ./
# The optional secret supplies npm settings for a private registry. It does not end up in the image.
RUN --mount=type=secret,id=npmrc,target=/root/.npmrc npm ci --omit=dev --no-audit --no-fund
COPY src ./src
RUN mkdir /data && chown node /data
USER node
ENV DATA_DIR=/data HOST=0.0.0.0
VOLUME /data
CMD ["node", "--disable-warning=ExperimentalWarning", "src/main.ts"]
