FROM node:22-alpine
WORKDIR /app
ENV NODE_ENV=production

# Install packages first so Docker can cache this step.
COPY package.json ./
RUN npm install --omit=dev --no-audit --no-fund

COPY src ./src

USER node
EXPOSE 3001
CMD ["node", "src/index.js"]
