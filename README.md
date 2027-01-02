# a

GPU-first Linux DRM/KMS console terminal (`a`) and control CLI (`actl`), written
in Zig.

## Build

Requires Zig 0.17.0 via `mise`.

```sh
mise install
mise run check
mise run build
```

Use `zig build -Dghostty-prefix=/usr` to link the system `libghostty-vt`.

## Run

```sh
./zig-out/bin/a --version
./zig-out/bin/a --headless --dump /tmp/frame.ppm -- /bin/sh -c 'printf "hello\n"'
sudo ./zig-out/bin/a --broker --vt=tty1
```

## Install

Packages are published at
<https://github.com/jkingston/a/releases/latest/download>. The Arch package
layer and local-only offline installer live under `distro/`:

```sh
distro/ci/lint.sh
distro/ci/build-repo.sh --help
distro/ci/build-iso.sh --help
```
