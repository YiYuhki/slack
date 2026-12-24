FROM debian:bookworm-slim AS build
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl git unzip xz-utils
RUN git clone --depth 1 --branch 3.50.4 https://github.com/flutter/flutter /flutter
ENV PATH=/flutter/bin:$PATH
WORKDIR /src
COPY . .
# Everything is served from here rather than from Google's CDN, and compressed only once.
RUN flutter build web --no-web-resources-cdn \
 && find build/web -type f \( -name '*.js' -o -name '*.wasm' -o -name '*.json' -o -name '*.otf' -o -name '*.ttf' \) -exec gzip -9k {} +

FROM nginx:1-alpine
# Everyone online holds two connections, one on either side; the default allows for 500 per core.
RUN sed -i 's/worker_connections .*/worker_connections 16384;/' /etc/nginx/nginx.conf \
 && grep -q 'worker_connections 16384;' /etc/nginx/nginx.conf
COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY --from=build /src/build/web /usr/share/nginx/html
