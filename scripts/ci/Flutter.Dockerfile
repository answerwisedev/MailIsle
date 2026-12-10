FROM ubuntu:24.04
ARG FLUTTER_VERSION=3.47.9
ARG FLUTTER_REVISION=c197ca5199e9ee5661e865596c9c07294dfab51c
ENV DEBIAN_FRONTEND=noninteractive \
    TAR_OPTIONS=--no-same-owner \
    PATH=/opt/flutter/bin:/opt/flutter/bin/cache/dart-sdk/bin:$PATH \
    FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git unzip xz-utils zip python3 build-essential clang cmake ninja-build pkg-config \
      libgtk-3-0 libglu1-mesa libnss3 libfontconfig1 libfreetype6 libsqlite3-0 \
    && rm -rf /var/lib/apt/lists/*
RUN git clone --depth 1 --branch "$FLUTTER_VERSION" https://github.com/flutter/flutter.git /opt/flutter \
    && test "$(git -C /opt/flutter rev-parse HEAD)" = "$FLUTTER_REVISION" \
    && git config --system --add safe.directory /opt/flutter \
    && flutter config --no-analytics --enable-web \
    && dart --disable-analytics \
    && flutter precache --linux --web \
    && flutter --version
