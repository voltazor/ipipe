# syntax=docker/dockerfile:1
ARG DENO_VERSION=2.9.8

FROM denoland/deno:bin-${DENO_VERSION} AS deno

# ---- build: compile the Ktor server into an install directory.
FROM gradle:9.9.1-jdk21-noble AS build
WORKDIR /src
COPY settings.gradle.kts build.gradle.kts ./
COPY gradle/libs.versions.toml gradle/libs.versions.toml
COPY src src
RUN gradle installDist --no-daemon -q

# ---- media: JRE + yt-dlp (venv) + ffmpeg + Deno. Also used on its own by `make spike`.
FROM eclipse-temurin:21-jre-noble AS media
RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 python3-venv ffmpeg ca-certificates \
 && rm -rf /var/lib/apt/lists/*
COPY --from=deno /deno /usr/local/bin/deno
COPY ytdlp/requirements.txt /opt/ytdlp/requirements.txt
RUN python3 -m venv /opt/ytdlp/venv \
 && /opt/ytdlp/venv/bin/pip install --no-cache-dir -r /opt/ytdlp/requirements.txt \
 && ln -s /opt/ytdlp/venv/bin/yt-dlp /usr/local/bin/yt-dlp

# ---- server: the default target.
FROM media AS server
COPY --from=build /src/build/install/ytserver /app
ENV CACHE_DIR=/data/cache
VOLUME /data/cache
EXPOSE 8080
ENTRYPOINT ["/app/bin/ytserver"]
