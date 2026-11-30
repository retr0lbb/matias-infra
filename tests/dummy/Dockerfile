FROM nginx:stable-alpine
# MODE=unhealthy => ja nasce falhando (o healthcheck nunca passa)
ARG MODE=good
COPY default.conf /etc/nginx/conf.d/default.conf
RUN if [ "$MODE" = "unhealthy" ]; then touch /tmp/fail; fi
