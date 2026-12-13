FROM ubuntu:24.04 AS display
ENV DEBIAN_FRONTEND=noninteractive
ARG VIRTUALGL_VERSION=3.1.5
ARG VIRTUALGL_SHA256=df3f7788ce41b182a47c0d298e5cd6d2d63579522cb41825970b7726e825485e
ADD --checksum=sha256:${VIRTUALGL_SHA256} \
    https://github.com/VirtualGL/virtualgl/releases/download/${VIRTUALGL_VERSION}/virtualgl_${VIRTUALGL_VERSION}_amd64.deb \
    /tmp/virtualgl.deb
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl procps tini \
      xvfb x11-utils mesa-utils \
      libgl1 libglx-mesa0 libegl1 libegl-mesa0 libgl1-mesa-dri libgbm1 \
      libxcursor1 libxrandr2 libxi6 libxinerama1 libxxf86vm1 libxkbcommon0 libxtst6 \
      libopenal1 pulseaudio-utils pulseaudio ffmpeg mesa-va-drivers intel-media-va-driver \
      /tmp/virtualgl.deb \
 && rm -rf /var/lib/apt/lists/* /tmp/virtualgl.deb

FROM display
ARG HEADLESSMC_VERSION=3.0.0-RC9
ARG HEADLESSMC_SHA256=1f262b3e2f35569e437635bb958ab766da70e4619530b46f23cbc69dea85c318
RUN apt-get update \
 && apt-get install -y --no-install-recommends openjdk-21-jre-headless openjdk-25-jre-headless \
 && rm -rf /var/lib/apt/lists/*
ADD --checksum=sha256:${HEADLESSMC_SHA256} --chmod=755 \
    https://github.com/headlesshq/headlessmc/releases/download/${HEADLESSMC_VERSION}/headlessmc-launcher-linux-x64 \
    /usr/local/bin/headlessmc

# Ubuntu's image already has a user with id 1000; the game's files should belong to that id.
RUN userdel -r ubuntu \
 && useradd --create-home --uid 1000 player \
 && install -d -o player -g player /data /data/game /data/minecraft /data/headlessmc \
 && install -d -m 1777 /tmp/.X11-unix
COPY --chmod=755 entrypoint.sh /usr/local/bin/minecraft-client

USER player
VOLUME ["/data/game", "/data/minecraft", "/data/headlessmc"]
EXPOSE 39800 39801
ENTRYPOINT ["tini", "--", "minecraft-client"]
