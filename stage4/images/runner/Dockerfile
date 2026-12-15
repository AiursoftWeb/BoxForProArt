FROM localhost:8080/public_mirror/mcr.microsoft.com/dotnet/sdk:10.0 AS dotnet

FROM localhost:8080/box_starting/local_ubuntu
ENV DEBIAN_FRONTEND=noninteractive

COPY source.list /suggested.sources.list
RUN apt update && apt install -y curl ca-certificates apt-transport-https && \
    cp /suggested.sources.list /etc/apt/sources.list && \
    apt update && \
    rm /etc/apt/sources.list.d/ubuntu.sources || true && \
    apt modernize-sources -y && rm /etc/apt/sources.list.bak && \
    apt upgrade -y

WORKDIR /app

# Install regctl
RUN curl --fail --show-error --location \
    --connect-timeout 20 --max-time 300 \
    --retry 5 --retry-delay 5 --retry-all-errors \
    https://github.com/regclient/regclient/releases/latest/download/regctl-linux-amd64 \
    -o /usr/local/bin/regctl && \
    chmod 755 /usr/local/bin/regctl

ENV PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_BREAK_SYSTEM_PACKAGES=1

# Keep build and test dependencies in the runner image. Repository pipelines
# must not mutate the runner at job time with apt installs.
# Apt tools and Node.js setup
RUN curl -fsSL https://deb.nodesource.com/setup_24.x | bash - && \
    apt-get update && \
    apt-get install -y --no-install-recommends \
      nodejs \
      libgdiplus \
      build-essential \
      bc \
      ffmpeg \
      aria2 \
      zip \
      unzip \
      tar \
      gcc \
      pkg-config \
      libglib2.0-dev \
      libgstreamer1.0-dev \
      libgstreamer-plugins-base1.0-dev \
      docker.io \
      docker-buildx \
      qemu-user-binfmt-hwe \
      gzip \
      iputils-ping \
      net-tools \
      git \
      openssh-client \
      gjs \
      jq \
      ripgrep \
      sudo \
      dbus-daemon \
      xvfb \
      xauth \
      dconf-cli \
      fontconfig \
      fonts-noto-cjk \
      fonts-noto-core \
      gsettings-desktop-schemas \
      netplan.io \
      unattended-upgrades \
      pango1.0-tools \
      python3 \
      python3-gi \
      python3-cairo \
      python3-gi-cairo \
      python3-apt \
      gir1.2-gstreamer-1.0 \
      gir1.2-gtk-4.0 \
      gir1.2-adw-1 \
      gir1.2-nm-1.0 \
      libopencc1.1 \
      gir1.2-gst-plugins-base-1.0 \
      gstreamer1.0-plugins-base \
      gstreamer1.0-plugins-good \
      gstreamer1.0-plugins-bad \
      python3-pip \
      python3-unidecode \
      shellcheck \
      grub2-common \
      sbsigntool \
      libatomic1 \
      libicu78 \
      libssl3t64 \
      zlib1g \
      gettext \
      wget \
      apt-utils \
      dpkg \
      appstream \
      util-linux \
      kmod \
      cpio \
      zstd \
      librsvg2-bin \
      sassc \
      iproute2 \
      libgtk-4-dev \
      libnautilus-extension-dev \
      libpcap-dev \
      libvulkan-dev \
      clang \
      lld \
      libclang-dev \
      libclang-21-dev \
      cmake \
      glslc \
      spirv-headers \
      blueprint-compiler \
      libtorrent-rasterbar-dev \
      libadwaita-1-dev && \
        ln -sf /usr/bin/python3 /usr/local/bin/python && \
        ln -sf /usr/bin/pip3 /usr/local/bin/pip && \
    rm -rf /var/lib/apt/lists/*

# 为 Playwright 的 chrome 通道预装 Google Chrome Stable。
RUN set -eu; \
    download_dir="$(mktemp -d)"; \
    chmod 0755 "$download_dir"; \
    curl --fail --show-error --silent --location \
      --connect-timeout 20 --max-time 300 --retry 5 --retry-all-errors \
      https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb \
      -o "$download_dir/google-chrome-stable.deb"; \
    apt-get update; \
    apt-get install -y --no-install-recommends "$download_dir/google-chrome-stable.deb"; \
    rm -rf "$download_dir" /var/lib/apt/lists/*; \
    test -x /opt/google/chrome/chrome; \
    google-chrome --version

# Watermark rendering tests need CJK and full Noto Core script glyphs at standard paths.
RUN test -r /usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc && \
    test -r /usr/share/fonts/truetype/noto/NotoSans-Regular.ttf && \
    test -r /usr/share/fonts/truetype/noto/NotoSansArabic-Regular.ttf && \
    test -r /usr/share/fonts/truetype/noto/NotoSansDevanagari-Regular.ttf && \
    test -r /usr/share/fonts/truetype/noto/NotoSansThai-Regular.ttf && \
    fc-scan --format '%{family}\n' /usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc /usr/share/fonts/truetype/noto/NotoSans-Regular.ttf

# Fail the image build if headless GTK tests cannot start a display/session.
RUN dbus-run-session -- xvfb-run -a env GDK_BACKEND=x11 python3 -c \
    'import gi; gi.require_version("Gtk", "4.0"); from gi.repository import Gtk; Gtk.init(); assert Gtk.Label(label="Runner GUI smoke test").get_label() == "Runner GUI smoke test"'

# AnduinOS package source tests validate generated GRUB syntax without
# installing a bootloader or building a DEB inside the test job.
RUN grub-script-check --version

# Secure Boot source tests sign real EFI fixtures and verify their signatures.
RUN sbsign --version && sbverify --version

# UEFI helper builds (e.g. anduinos-grub bootnext{x64,aa64}.efi) cross-compile
# freestanding PE/COFF EFI binaries for x86_64 and aarch64 using clang + lld.
RUN set -eu; \
    clang --version; \
    lld-link --version; \
    smoke_dir="$(mktemp -d)"; \
    printf 'unsigned long long efi_main(void *h, void *st) { (void)h; (void)st; return 0; }\n' > "$smoke_dir/stub.c"; \
    clang -target x86_64-unknown-windows -ffreestanding -fno-stack-protector -fshort-wchar -mno-red-zone -mno-stack-arg-probe -O2 -c "$smoke_dir/stub.c" -o "$smoke_dir/x64.o"; \
    lld-link /subsystem:efi_application /entry:efi_main /nodefaultlib /nxcompat /Brepro /out:"$smoke_dir/x64.efi" "$smoke_dir/x64.o"; \
    clang -target aarch64-unknown-windows -ffreestanding -fno-stack-protector -fshort-wchar -mno-stack-arg-probe -O2 -c "$smoke_dir/stub.c" -o "$smoke_dir/aa64.o"; \
    lld-link /subsystem:efi_application /entry:efi_main /nodefaultlib /nxcompat /Brepro /out:"$smoke_dir/aa64.efi" "$smoke_dir/aa64.o"; \
    test -s "$smoke_dir/x64.efi" && test -s "$smoke_dir/aa64.efi"; \
    rm -rf "$smoke_dir"

# ARM64 cross-compilation toolchain for Rust/GTK applications
# No libclang*-arm64 packages here — they conflict with the AMD64 versions
# needed by Rust bindgen (parse C headers at build time). ARM C cross-compilation
# and Rust cross-linking don't require target-arch libclang.
RUN dpkg --add-architecture arm64 && \
    apt update && \
    apt install -y --no-install-recommends \
      gcc-aarch64-linux-gnu \
      g++-aarch64-linux-gnu \
      libc6-dev-arm64-cross \
      libvulkan-dev:arm64 \
      libglib2.0-dev:arm64 \
      libgstreamer1.0-dev:arm64 \
      libgstreamer-plugins-base1.0-dev:arm64 \
      libgtk-4-dev:arm64 \
      libnautilus-extension-dev:arm64 \
      libadwaita-1-dev:arm64 \
      libpcap-dev:arm64 \
      libtorrent-rasterbar-dev:arm64 && \
    rm -rf /var/lib/apt/lists/*

# Rust voice, native Nautilus extension, and GTK/Blueprint torrent builds need
# development metadata, not just runtime plugins/GIR. Check each architecture
# without letting the cross build use host .pc files.
RUN blueprint-compiler --version && \
    pkg-config --exists gio-2.0 gstreamer-1.0 gstreamer-app-1.0 gtk4 libadwaita-1 libnautilus-extension-4 libtorrent-rasterbar && \
    PKG_CONFIG_PATH= \
    PKG_CONFIG_LIBDIR=/usr/lib/aarch64-linux-gnu/pkgconfig:/usr/share/pkgconfig \
    pkg-config --exists gio-2.0 gstreamer-1.0 gstreamer-app-1.0 gtk4 libadwaita-1 libnautilus-extension-4 libtorrent-rasterbar

# Python packages
RUN pip install PyYAML

# Use Microsoft's runtime build, whose bundled unwinder avoids the system
# libunwind race in the Ubuntu-packaged runtime during concurrent exceptions.
COPY --from=dotnet /usr/share/dotnet /usr/share/dotnet
ENV DOTNET_ROOT=/usr/share/dotnet
RUN ln -s /usr/share/dotnet/dotnet /usr/bin/dotnet && \
    dotnet --info

# Pin JB and ReportGenerator; installation failures must fail the image build.
# .NET Global Tools
RUN echo '<?xml version="1.0" encoding="utf-8"?><configuration><packageSources><clear /><add key="nuget.org" value="https://api.nuget.org/v3/index.json" /></packageSources></configuration>' > ./temp.config && \
    dotnet tool install JetBrains.ReSharper.GlobalTools --version 2026.3.0 --global --configfile ./temp.config -v d && \
    dotnet tool install dotnet-reportgenerator-globaltool --version 5.5.12 --global --configfile ./temp.config -v d && \
    dotnet tool install aiursoft.apkg.client --global --configfile ./temp.config -v d && \
    rm ./temp.config

# Node.js Global Tools
RUN npm install -g typescript ts-node npm yarn --registry=https://registry.npmjs.org/ --loglevel verbose

# Install GitLab Runner as a standalone binary. The runner is launched directly
# by entry.sh, so installing a systemd service inside this container is neither
# needed nor valid. Keep the version pinned for reproducible image builds.
ARG GITLAB_RUNNER_VERSION=v19.3.0
RUN --mount=type=cache,target=/var/cache/gitlab-runner-downloads \
    set -eux; \
    download_dir=/var/cache/gitlab-runner-downloads; \
    runner_binary="gitlab-runner-linux-amd64-${GITLAB_RUNNER_VERSION}"; \
    if [ ! -s "$download_dir/$runner_binary" ]; then \
      aria2c \
        --disable-ipv6=true \
        --continue=true \
        --max-connection-per-server=16 \
        --split=16 \
        --min-split-size=1M \
        --max-tries=20 \
        --retry-wait=5 \
        --connect-timeout=20 \
        --timeout=60 \
        --lowest-speed-limit=1K \
        --auto-file-renaming=false \
        --allow-overwrite=true \
        --dir="$download_dir" \
        --out="$runner_binary" \
        "https://s3.dualstack.us-east-1.amazonaws.com/gitlab-runner-downloads/${GITLAB_RUNNER_VERSION}/binaries/gitlab-runner-linux-amd64"; \
    fi; \
    install -m 0755 "$download_dir/$runner_binary" /usr/local/bin/gitlab-runner; \
    ln -s /usr/local/bin/gitlab-runner /usr/local/bin/gitlab-ci-multi-runner; \
    useradd \
      --system \
      --shell /bin/bash \
      --comment 'GitLab Runner' \
      --create-home \
      --skel /dev/null \
      gitlab-runner; \
    install -d -m 0700 /etc/gitlab-runner; \
    gitlab-runner --version

# Validate the baseline shared with the derived worker image. The shell runner
# copies it at startup so tool updates can rename directories in a writable layer.
RUN /root/.dotnet/tools/jb inspectcode --version && \
    /root/.dotnet/tools/reportgenerator -help && \
    /root/.dotnet/tools/apkg --version

# Install the one canonical Rust toolchain used by shell-executor jobs. The
# setup script also cross-links an AArch64 binary, so a broken image fails here.
COPY setup-rust-toolchain.sh /usr/local/sbin/setup-rust-toolchain
RUN chmod 0755 /usr/local/sbin/setup-rust-toolchain && \
    /usr/local/sbin/setup-rust-toolchain

# Match the docker group to the ProArt host without changing the host socket.
RUN groupmod --gid 120 docker && \
    usermod -aG docker root && \
    usermod -aG docker gitlab-runner && \
    usermod -aG sudo gitlab-runner && \
    echo "gitlab-runner ALL=(ALL) NOPASSWD:ALL" >> /etc/sudoers

# Container-aware application tests persist Data Protection keys under /data.
# Shell-executor jobs run as gitlab-runner and cannot create this at filesystem root.
RUN install -d -m 0750 -o gitlab-runner -g gitlab-runner /data

COPY entry.sh /app/entry.sh
RUN chmod +x /app/entry.sh

# Inject Docker hijack script
COPY hijack_docker.sh /usr/local/bin/docker
RUN chmod +x /usr/local/bin/docker

ENTRYPOINT ["/bin/bash", "/app/entry.sh"]
