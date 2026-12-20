FROM node:24-alpine
WORKDIR /app
RUN apk add --no-cache su-exec
COPY package*.json ./
RUN npm ci --omit=dev --ignore-scripts
COPY src ./src
COPY assets ./assets
COPY *.html ./
ENV NODE_ENV=production DATA_DIR=/data/library PORT=8080
EXPOSE 8080
CMD ["sh", "-ec", "if [ -n \"$FLY_APP_NAME\" ]; then grep -q ' /data ' /proc/mounts || exit 1; fi; mkdir -p \"$DATA_DIR\"; chown node:node \"$DATA_DIR\"; exec su-exec node node src/index.js"]
