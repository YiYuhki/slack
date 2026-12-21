FROM debian:bookworm-slim AS build
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl git unzip xz-utils
RUN git clone --depth 1 --branch 3.50.4 https://github.com/flutter/flutter /flutter
ENV PATH=/flutter/bin:$PATH
WORKDIR /src
COPY . .
RUN flutter build web

FROM nginx:1-alpine
COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY --from=build /src/build/web /usr/share/nginx/html
