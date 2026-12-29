FROM node:22-alpine

WORKDIR /app
COPY package.json index.mjs ./

ENV MAILISLE_API_URL=https://api.mailisle.com

ENTRYPOINT ["node", "/app/index.mjs"]
