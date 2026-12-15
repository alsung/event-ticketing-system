# Production image for the Next.js frontend, used by the Kubernetes deploy.
# Local development still runs `npm run dev` against the compose stack.
#
# NEXT_PUBLIC_* values are inlined into the browser bundle at build time, so
# they are build arguments, not runtime environment. GATEWAY_URL is different:
# only Server Components read it, on the server, so it is set at runtime.

FROM node:22-alpine AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci

FROM node:22-alpine AS builder
WORKDIR /app
COPY --from=deps /app/node_modules ./node_modules
COPY . .
# "/api" makes the browser call the same origin it loaded the page from. On AWS
# the load balancer sends /api/* to the gateway, so there is no second domain
# and no CORS preflight on every request.
ARG NEXT_PUBLIC_GATEWAY_URL=/api
# A Stripe publishable key is public by design (it ships in every page). Empty
# leaves checkout showing "Stripe is not configured".
ARG NEXT_PUBLIC_STRIPE_PUBLISHABLE_KEY=
ENV NEXT_PUBLIC_GATEWAY_URL=$NEXT_PUBLIC_GATEWAY_URL \
    NEXT_PUBLIC_STRIPE_PUBLISHABLE_KEY=$NEXT_PUBLIC_STRIPE_PUBLISHABLE_KEY \
    NEXT_TELEMETRY_DISABLED=1
RUN npm run build

FROM node:22-alpine AS runner
WORKDIR /app
ENV NODE_ENV=production \
    NEXT_TELEMETRY_DISABLED=1 \
    PORT=3000 \
    HOSTNAME=0.0.0.0
COPY --from=builder --chown=node:node /app/.next/standalone ./
COPY --from=builder --chown=node:node /app/.next/static ./.next/static
COPY --from=builder --chown=node:node /app/public ./public
# Numeric, so Kubernetes can verify runAsNonRoot (uid 1000 is the image's node user).
USER 1000
EXPOSE 3000
CMD ["node", "server.js"]
