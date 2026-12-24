FROM rust:1-bookworm AS build
WORKDIR /src
COPY . .
RUN cargo build --release --locked

FROM debian:bookworm-slim
# To verify the certificates of the services it talks to.
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/*
RUN useradd --system maru && install -d -o maru /data/uploads
COPY --from=build /src/target/release/slack-backend /usr/local/bin/
USER maru
ENV UPLOAD_DIR=/data/uploads
# Returns the memory of password hashes to the system instead of keeping some for every thread.
ENV MALLOC_MMAP_THRESHOLD_=1048576
VOLUME /data/uploads
EXPOSE 8080
CMD ["slack-backend"]
