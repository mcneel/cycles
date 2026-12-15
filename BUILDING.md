Building Cycles for Rhino
=========================

Most Rhino developers never build Cycles: the plain configurations deploy the
prebuilt payload from `big_libs`. Build it only to change Cycles, ccycles or the GPU
kernels. Paths starting with `src4/` or `big_libs/` are relative to the Rhino
repository root; all others are relative to cycles-core.

Upstream's standalone and Hydra builds are documented in upstream's own
`BUILDING.md` (https://projects.blender.org/blender/cycles).

## Payloads

A payload is the Cycles library, its dependency libraries, the GPU kernels (`lib/`)
and the kernel sources (`source/`). They live in `big_libs/RhinoCycles/ccycles/`:

| Folder | Written by | In git |
| --- | --- | --- |
| `win/release`, `osx/release` | `publish_payload.ps1` (Windows), `make payload` (macOS) | yes |
| `win/local` | `Cycles.sln`, or ccycles with Build from source in Rhino.sln | no |
| `osx/local` | the macOS Cycles schemes | no |

Which one a build deploys:

- **Windows** (`RhinoCyclesCore.csproj`, whose deploy targets a from-source build of
  `ccycles.vcxproj` also runs): `local` if its `ccycles.dll` is newer than
  `release`'s, otherwise `release`.
  The build prints `RhinoCycles: deployed Cycles payload from ...`. Output:
  `src4/bin/<Debug|Release>/Plug-ins/`, kernels in `Plug-ins/RhinoCycles/lib`,
  sources in `Plug-ins/RhinoCycles/source`.
- **macOS** (`src4/BuildSolutions/MacDotNetMakefile`): `local` if newer than
  `release`, otherwise `release`, into `RhinoCycles.rhp` and `Contents/Frameworks`.

A pull that republishes `release` makes it newer, so it wins again by itself.

## Windows

### Prerequisites

- A Rhino checkout set up with `bootstrap.exe`. It installs Git LFS and Visual
  Studio with Rhino's `.vsconfig`, which covers what Cycles needs from VS:
  - Visual Studio 2022 or newer with the C++ toolset and "C++ CMake tools for
    Windows" (CMake and Ninja come from there).
  - MSVC v143 14.4x. Required whenever GPU kernels are compiled: nvcc and ROCm's
    clang reject newer MSVC.
- `bootstrap.exe /cycles`, once, from PowerShell or cmd: Git Bash turns `/cycles` into
  a path. Also installs the CUDA 12.9 and 11.8 toolkits
  (winget) and the OptiX headers (cloned from NVIDIA's public `optix-dev` repository
  into `C:\ProgramData\NVIDIA Corporation\OptiX SDK <version>`). Only publishing needs
  CUDA 11.8: built by CUDA 12, the generic kernel for NVIDIA cards with no kernel of
  their own needs a much newer driver (RH-98331).
- ROCm / HIP SDK 6.x, by hand: bootstrap offers AMD's download page. Only needed to
  build AMD kernels, which publishing requires. No AMD GPU is needed. To have bootstrap
  launch a copy of the installer instead, set `RHINO_ROCM_INSTALLER` to its path with
  `setx` (user or machine level, because bootstrap relaunches itself elevated).
- git and Git LFS on `PATH` for the first from-source build, which fetches
  Blender's precompiled libraries (about 6.5 GB) into `lib/windows_x64`.

No SDK is fatal. CUDA and HIP device support is compiled in regardless; a missing SDK
only means those kernels are copied from the committed payload instead of built.
OptiX without an 8.0+ SDK is compiled out of your build.

### Build

Build `src4/BuildSolutions/Cycles.sln`, Debug or Release. It holds only
`ccycles.vcxproj`: it builds Cycles from source into `win/local`, then deploys it into
`src4/bin/Debug` or `src4/bin/Release` if Rhino is built there (Release is where
Rhino.sln's ReleaseDebuggable builds). Otherwise the next Rhino build deploys it.
In RhinoBuilder, tick Cycles.sln, alone or with Rhino.sln; it builds after Rhino.sln.
From a shell:

    msbuild src4\BuildSolutions\Cycles.sln /p:Configuration=Debug /p:Platform=x64 /m

In Visual Studio, `Rhino.sln` uses the prebuilt payload; no CMake or SDK needed. To
build Rhino and Cycles together, open the properties of ccycles (Rhino Render > Cycles >
cycles-core) and set Configuration Properties > Cycles > Build from source to Yes. It is
saved for you only, in `ccycles.vcxproj.user`, per configuration; pick All Configurations
to set it for Debug and ReleaseDebuggable at once. From a shell, pass
`/p:CyclesBuildFromSource=true`.

Debug and ReleaseDebuggable build Cycles as RelWithDebInfo, as Cycles.sln does:
release-speed kernels, and `ccycles.pdb` stays in `build/bin/RelWithDebInfo`, so ccycles is steppable on the
machine that built it. `ccycles.vcxproj` runs

    build_cycles.ps1 -Configuration RelWithDebInfo -InstallDir <payload folder>

with the CMake build tree in `build/` (Rebuild and Clean delete it, RhinoBuilder's too:
a Rebuild of several solutions cleans them all first).
It builds kernels only for the GPUs in this machine (found with `amdgpu-arch` and
`nvidia-smi`) and copies the rest from `win/release`. Those copied kernels do not
contain your kernel changes; see [What your build got](#what-your-build-got).

After installing, it runs `fix-cycles-sxs.ps1` on the DLLs it installed. Every DLL
that imports one ccycles' side-by-side manifest lists (`tbb12.dll`,
`OpenImageIO_Util.dll`, `sycl8.dll`...) gets a manifest of its own. Without one,
a DLL of that name loaded first by something else wins: RDK's tbb12.dll 2021.11
used to stop `ccycles.dll` loading.

**Cycles.sln refreshes a Rhino build; it does not make one.** Like `ccycles.vcxproj`
built alone, it updates `big_libs` and the Cycles payload in an existing `bin`, nothing
else; `RhinoCyclesCore.csproj` alone deploys whatever `big_libs` holds.
`RhinoCyclesKernelCompiler.exe` only reaches the plug-in folder in a Rhino.sln build.
Without it no GPU kernels compile, and the compile log says it is missing: Rebuild the
`RhinoCyclesKernelCompiler` project.

Environment variables `build_cycles.ps1` reads, also from Visual Studio:

| Variable | Effect |
| --- | --- |
| `CYCLES_DEVICES` | kernel backends to build, e.g. `cpu,hip` (from `cpu`, `cuda`, `optix`, `hip`, `oneapi`) |
| `CYCLES_NATIVE_ONLY=1` | CPU kernel for this CPU only. Much faster kernel rebuilds; the result is not portable. |
| `CUDA_PATH`, `OPTIX_ROOT_DIR`, `HIP_PATH` | SDK locations, if not in the default install folders |

Run directly, `build_cycles.ps1` also takes `-Devices`, `-AllArches`, `-Force`
(overwrite `release` with a narrow build), `-ConfigureOnly`, `-Generator vs` (CMake's
own `Cycles.sln` in the build tree, to open), `-Jobs` and `-BuildDir`. `-InstallDir`
must be absolute. An unoptimised Cycles, for example:

    powershell -File build_cycles.ps1 -Configuration Debug -InstallDir <rhino>\big_libs\RhinoCycles\ccycles\win\local

### What your build got

A from-source build can succeed and still lack something for this machine: no OptiX
(no 8.0+ SDK), or a GPU running kernels copied from `win/release` (no SDK for it).
Copied kernels do not contain your kernel changes, and when the kernel sources differ
from the last publish they can render wrong or crash. None of this fails the build or
reaches the Error List. Two places say it:

- **Visual Studio's Output window** (RhinoBuilder: `LOG_<Configuration>_build_Cycles.txt`
  in its log folder), also on a successful build: under
  `== Detecting GPU toolkits`, what was found, what was left out and which
  architectures are built.
- **Rhino's kernel compile log** (`RhinoCyclesCompileLog`, or *Show compile log* in the
  Cycles device settings): the `--- This Cycles build ---` section at the top, read
  from `ccycles_build_notes.txt` beside `ccycles.dll`. Only local builds write it; a
  published payload has none.

Check the compile log first when a GPU device is missing or a kernel change does not
show up.

A failed build adds one Error List entry, `CYC0001`, naming the step that failed and
its first error. The full build output is in `build/build_cycles_last.log`.

### Library bundle

`lib_pins.txt` pins the Blender library bundles everyone builds against:
`windows_x64` here, `macos_arm64` on the Mac. They are not submodules, unlike
upstream's: TeamCity fetches every submodule of a Rhino build, even `update = none`
ones, so Blender's server being down broke Rhino builds. Every build checks
`lib/windows_x64` with `tools/check_lib_bundle.ps1` and stops with a red banner and
the fix on a mismatch or on unpulled LFS files (`-AllowLibraryMismatch` overrides).
`build_cycles.ps1` fetches a missing bundle itself, into `lib/windows_x64.partial`
until it is complete, and resumes that folder after an interruption; to fetch it
again, delete `lib/windows_x64` and build. `make.bat update` no longer fetches
libraries.

A checkout that had the bundle as a submodule keeps it, and git warns once that it is
`unable to rmdir 'lib/windows_x64'`. If git recurses into submodules
(`submodule.recurse`, `--recurse-submodules`), it deletes the folder instead, and the
next build fetches the bundle again. Once a former submodule's folder is gone, its
git data, LFS files included (about 6.5 GB), stays behind in the folder
`git rev-parse --git-path modules/lib/windows_x64` prints in cycles-core; delete it.

If projects.blender.org is unreachable, delete any leftover `lib/windows_x64` or
`lib/windows_x64.partial` and unpack the backup of the pinned bundle into `lib/`
(each zip holds its platform folder, with the commit in `BLENDER_LIB_COMMIT`):
[windows_x64 60d6e96b](https://drive.google.com/file/d/1p1FFWUEBsW7MEa-Cg61ogiLHecCfK0mH/view),
[macos_arm64 5a140a8c](https://drive.google.com/file/d/1SyOiga28Mz93MhJMF9R787f16IxILER-/view).

Moving a pin is a commit to `lib_pins.txt` followed by a republish, plus backups of
the new bundles next to the old ones;
`.github/workflows/lib-bundle-watch.yaml` opens an issue when upstream's pin moves.
Merging upstream Cycles brings its `lib/` submodules and `.gitmodules` back: delete
them again and copy upstream's `lib/windows_x64` and `lib/macos_arm64` commits into
`lib_pins.txt`. After moving a pin, regenerate the third-party notices from the
matching Blender release's `license/license.md`:

    python tools\gather_licenses.py <Blender>\license\license.md

### OpenImageIO_Cycles

The bundle's OpenImageIO links libheif (LGPL-3.0) statically, so Cycles uses its own
build instead: the same release with Blender's options, without libheif, named
`OpenImageIO_Cycles`, committed prebuilt in `big_libs/OpenImageIO-<version>-Cycles`
(RH-99462). Builds pick it up from there and fall back to the bundle's with a warning.
After moving the bundle pin, rebuild it for the bundle's OpenImageIO version and commit
the result in big_libs:

    tools\build_oiio.ps1 -Version <bundle's OpenImageIO version>
    tools/build_oiio.sh <bundle's OpenImageIO version>          (macOS)

### Publish a payload

Needed whenever kernel code (`src/kernel`, `src/util`) changes, or everyone on a
plain build gets the new `ccycles.dll` with the old kernels. From cycles-core:

    powershell -File publish_payload.ps1

It builds every backend for every architecture in `kernel_arches.ps1` (22 HIP
fatbins, 9 CUDA cubins plus one PTX, 3 OptiX modules, oneAPI), checks the files by
name, writes `ccycles_payload.json` (including a hash of the kernel sources), stages
`win/release` in `big_libs` and prints the two commits to make: `big_libs`, then the
`big_libs` pointer in the Rhino repository. It needs CUDA 12 and 11.8, OptiX and ROCm
(oneAPI comes from the library bundle) and no GPU, and takes about an hour. It stops
rather than stage an incomplete payload, or one without the side-by-side manifests.
`-SkipBuild` re-checks and re-stages.

`ccycles.dll` and `cycles_kernel_oneapi_jit.dll` get their version from Rhino's
generated, gitignored `src4/version.h`, and an installer upgrade keeps an installed DLL
unless the new one is higher (RH-98458). So before building it checks that `version.h`
is this branch's (`build/build_dates.msbuild`) and newer than the committed
`ccycles.dll`; building UpdateVersionNumbers in Rhino.sln regenerates it. Before staging
it checks that no changed DLL lost its version or went down (`payload_version_guard.ps1`).
`-SkipVersionGuard` builds and checks anyway, but does not stage.

### Check

    powershell -ExecutionPolicy Bypass -File tools/run_checks.ps1

About a second, no build needed (python for the audits). Runs the static audits,
checks that the committed payload matches the kernel sources and carries this branch's
version, that the library bundle is the pinned one, and that the installer's kernel
list matches. Exit code is
non-zero on failure.

### Run

Start `src4/bin/Debug/Rhino.exe`. `RhinoCycles_ListDevices` prints the Cycles
version, the path and date of the `ccycles.dll` in use, the payload manifest
(configuration, source commit, kernel counts) and the devices.

- *"Error Loading RhinoCore.dll" on a fresh `bin`*: RhinoCore needs `OpenImageIORH` and
  `OpenImageIO_UtilRH` (`_d` in Debug), which the `OpenImageIO_Rhino` project in
  `Rhino.sln` builds into `bin/<Config>`. Build the solution.
- *A `bin/Release` Rhino (Release, ReleaseDebuggable) has no RhinoCycles*: it runs
  under the `<version>-WIP-Developer-Release-trunk` settings scheme, and bootstrap
  registers plug-ins only under `...-Developer-Debug-trunk`
  (`HKCU\Software\McNeel\Rhinoceros\<scheme>\Plug-Ins`). Register them for the
  Release scheme too.

## macOS

Apple Silicon only: Blender publishes no Intel macOS libraries for Cycles 5.

### Prerequisites

Xcode, git, and CMake (the cmake.org app in `/Applications`, or Homebrew).

### Build

Open `src4/rhino4/MacRhino.xcworkspace` and build the scheme
`RhinoApplication - Debug Cycles` or `RhinoApplication - Release Cycles`. Both run
`make local` in cycles-core, which:

1. fetches Blender's libraries into `lib/macos_arm64` at the pinned commit (about
   2.4 GB, once; `make deps`),
2. builds RelWithDebInfo in `build-local/` and `install-local/`,
3. runs `fix-cycles-rpaths.sh` (portable `@loader_path` rpaths; MacDotNetMakefile
   fails the build without them, RH-96549) and `fix-cycles-tbb.sh` (renames the
   payload's oneTBB to `libtbb.12.cycles.dylib` so it does not replace Rhino's TBB
   2020.3, RH-98415),
4. copies the result into `big_libs/RhinoCycles/ccycles/osx/local`.

`RhinoApplication - Debug` and `- Release` use the prebuilt payload.

There are no kernel binaries on macOS: Metal compiles the kernels from `source/` on
the first render after a payload change (minutes, once; cached afterwards).

### Publish a payload

From cycles-core:

    make payload

runs `make deps`, `make release` (build plus both fixups) and `make publish`
(`rsync --delete` into `osx/release`). Then commit in `big_libs`, and the `big_libs`
pointer in the Rhino repository. `make clean` deletes `build/` and `install/`; do it
after changing CMake options, because `install/` is only ever added to.
