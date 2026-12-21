FROM rust:1-bookworm AS build
WORKDIR /src
COPY . .
RUN cargo build --release --locked

FROM debian:bookworm-slim
RUN useradd --system maru && install -d -o maru /data/uploads
COPY --from=build /src/target/release/slack-backend /usr/local/bin/
USER maru
ENV UPLOAD_DIR=/data/uploads
VOLUME /data/uploads
EXPOSE 8080
CMD ["slack-backend"]
