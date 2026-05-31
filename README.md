# zig-nvidia-open

Zig build wrapper for building the platform-independent `nv-kernel.o`
artifact from NVIDIA's `open-gpu-kernel-modules`.

The build script replaces the Makefile recipes used in NVIDIA's repo.
The Zig toolchain is used as a drop-in replacement for C and C++ compilers.

## Build

Set `-Dsources` when running `zig build` to provide the path to the `open-gpu-kernel-modules` root.

```sh
zig build -Dsources=/path/to/open-gpu-kernel-modules
```

Output: `zig-out/bin/nv-kernel.o`

## Usage

You can include this repo as a Zig dependency:
```sh
zig fetch --save git+https://github.com/bagggage/zig-nvidia-open
```

You may also want to include the NVIDIA sources:
```sh
zig fetch --save=nvidia_sources git+https://github.com/NVIDIA/open-gpu-kernel-modules
```

To access the `nv-kernel.o` artifact inside a `build.zig`:
```zig
const nvidia_sources = b.dependency("nvidia_sources", .{});
const zig_nvidia = b.dependency("zig_nvidia_open", .{
    .target = target,
    .optimize = optimize,
    .sources = nvidia_sources.path(&.{}),
});

const nv_kernel = zig_nvidia.namedLazyPath("nv-kernel.o");
```

## Notes

- This wrapper targets the OS-agnostic `src/nvidia` object, not the Linux
  `kernel-open/` interface layer.
- `objcopy` must be available on the host system as `zig objcopy` don't support options
  originally used in NVIDIA's Makefile recipes.
