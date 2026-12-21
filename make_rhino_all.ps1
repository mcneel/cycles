[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    # release = what ships (Release kernels + RelWithDebInfo ccycles.dll/pdb).
    # wrapper = wrapper-only fast rebuild; leaves kernels and kernel sources untouched.
    [ValidateSet("release", "wrapper")]
    [string]$BuildType = "release",
    [string]$RhinoBranchName
)

$ErrorActionPreference = "Stop"

$scriptRoot = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
. (Join-Path $scriptRoot "..\rhino_branch_info.ps1")

$branchInfo = Resolve-RhinoBranchInfo -StartPath $scriptRoot -RhinoBranchName $RhinoBranchName
$logPath = Join-Path $scriptRoot "make_rhino_all.log"
try {
    if (Test-Path $logPath) {
        Remove-Item -LiteralPath $logPath -Force -ErrorAction SilentlyContinue
    }
}
catch {
}

$transcriptStarted = $false
try {
    Start-Transcript -Path $logPath -Force | Out-Null
    $transcriptStarted = $true
}
catch {
}

$script:LogPath = $logPath
$script:TranscriptStarted = $transcriptStarted
$script:StageTimings = New-Object System.Collections.Generic.List[object]
$script:OutputErrors = New-Object System.Collections.Generic.List[string]

function Write-Log {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Message)

    $line = "{0} {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
    Write-Host $line

    if (-not $script:TranscriptStarted) {
        Add-Content -LiteralPath $script:LogPath -Value $line
    }
}

function PathsEqual {
    param(
        [Parameter(Mandatory = $true)][string]$A,
        [Parameter(Mandatory = $true)][string]$B
    )

    $fullA = [System.IO.Path]::GetFullPath($A)
    $fullB = [System.IO.Path]::GetFullPath($B)
    return [string]::Equals($fullA, $fullB, [System.StringComparison]::OrdinalIgnoreCase)
}

function Assert-AllowedCleanupPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    foreach ($allowed in $script:AllowedCleanupPaths) {
        if (PathsEqual -A $fullPath -B $allowed) {
            return
        }
    }

    throw "Refusing to clean non-whitelisted path '$fullPath'. Allowed paths: $($script:AllowedCleanupPaths -join ', ')"
}

function Invoke-TimedStage {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][scriptblock]$Action
    )

    Write-Log ""
    Write-Log "=== $Name ==="

    $stageSw = [System.Diagnostics.Stopwatch]::StartNew()
    $status = "success"

    try {
        & $Action
    }
    catch {
        $status = "failed"
        throw
    }
    finally {
        $stageSw.Stop()
        [void]$script:StageTimings.Add([PSCustomObject]@{
                Name    = $Name
                Seconds = [Math]::Round($stageSw.Elapsed.TotalSeconds, 1)
                Status  = $status
            })
        Write-Log ("=== {0} ({1:N1}s, {2}) ===" -f $Name, $stageSw.Elapsed.TotalSeconds, $status)
    }
}

function Resolve-VsBuildEnv {
    # Auto-detect the newest installed Visual Studio that this CMake can target (VS2019/VS2022;
    # VS18+ has no CMake generator yet) and derive the generator name + MSVC redist dir from it.
    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path $vswhere)) {
        throw "vswhere.exe not found at '$vswhere'; cannot locate Visual Studio."
    }

    $query = @("-products", "*", "-requires", "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
        "-version", "[16.0,18.0)", "-latest", "-property")
    $installPath = (& $vswhere @query "installationPath") | Select-Object -First 1
    $installVersion = (& $vswhere @query "installationVersion") | Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace($installPath)) {
        throw "No Visual Studio 2019/2022 with the C++ toolset (VC.Tools.x86.x64) was found."
    }

    $major = [int]($installVersion.Split('.')[0])
    $generator = switch ($major) {
        17 { "Visual Studio 17 2022" }
        16 { "Visual Studio 16 2019" }
        default { throw "Unsupported Visual Studio major version '$major' for this CMake's generators." }
    }

    $redistRoot = Join-Path $installPath "VC\Redist\MSVC"
    if (-not (Test-Path $redistRoot)) {
        throw "MSVC redist folder not found at '$redistRoot'."
    }
    $redistDir = Get-ChildItem $redistRoot -Directory |
        Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' } |
        Sort-Object { [version]$_.Name } |
        Select-Object -Last 1 -ExpandProperty FullName
    if ([string]::IsNullOrWhiteSpace($redistDir)) {
        throw "No numbered MSVC redist version folder found under '$redistRoot'."
    }

    return [PSCustomObject]@{
        Generator   = $generator
        RedistDir   = ($redistDir -replace '\\', '/')
        InstallPath = $installPath
    }
}

function Import-CudaHostToolsetEnv {
    # nvcc resolves its own host compiler and headers from the environment, so -T v142 (which
    # only steers the C++ projects) does not reach it. MSVC 14.40+ ships an STL that hard-errors
    # on any CUDA older than 12.4 ("STL1002"), so with 12.2 pinned for the PTX ISA (RH-98331) the
    # kernels cannot compile until the environment is pinned to a 14.3x-or-older toolset too.
    # Import a vcvars environment for the newest toolset that predates that assert.
    param([Parameter(Mandatory = $true)][string]$InstallPath,
          [string]$MaxToolsetVersion = "14.39")

    $toolsRoot = Join-Path $InstallPath "VC\Tools\MSVC"
    if (-not (Test-Path $toolsRoot)) {
        throw "MSVC tools folder not found at '$toolsRoot'."
    }

    $max = [version]$MaxToolsetVersion
    $toolset = Get-ChildItem $toolsRoot -Directory |
        Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' } |
        Where-Object { [version]("{0}.{1}" -f $_.Name.Split('.')[0], $_.Name.Split('.')[1]) -le $max } |
        Sort-Object { [version]$_.Name } |
        Select-Object -Last 1

    if (-not $toolset) {
        $installed = (Get-ChildItem $toolsRoot -Directory | ForEach-Object { $_.Name }) -join ', '
        throw ("No MSVC toolset <= $MaxToolsetVersion found under '$toolsRoot' (installed: $installed). " +
               "nvcc needs one: 14.40+ ships an STL that refuses CUDA older than 12.4, and the kernels " +
               "must be built with 12.2 (RH-98331). Install the 'MSVC v142 - VS 2019 C++ build tools' " +
               "component from the Visual Studio Installer -- it sits alongside your current toolset.")
    }

    $vcvarsall = Join-Path $InstallPath "VC\Auxiliary\Build\vcvarsall.bat"
    if (-not (Test-Path $vcvarsall)) {
        throw "vcvarsall.bat not found at '$vcvarsall'."
    }

    $verArg = "{0}.{1}" -f $toolset.Name.Split('.')[0], $toolset.Name.Split('.')[1]
    $imported = 0
    cmd /c "`"$vcvarsall`" x64 -vcvars_ver=$verArg >nul 2>&1 && set" | ForEach-Object {
        if ($_ -match '^([^=]+)=(.*)$') {
            Set-Item -Path ("Env:" + $matches[1]) -Value $matches[2] -ErrorAction SilentlyContinue
            $imported++
        }
    }

    if ($imported -eq 0 -or [string]::IsNullOrWhiteSpace($env:VCToolsVersion)) {
        throw "Failed to import a vcvars environment for MSVC $verArg from '$vcvarsall'."
    }

    Write-Log "nvcc host toolset pinned to MSVC $env:VCToolsVersion (<= $MaxToolsetVersion, so its STL accepts CUDA $requiredCudaVersion)."
}

function Restore-ProcessEnvironment {
    # Undo the build's environment changes, or a later build in this shell gets its MSVC toolset and PATH.
    param([Parameter(Mandatory = $true)][System.Collections.IDictionary]$Saved)

    $savedNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($name in $Saved.Keys) { [void]$savedNames.Add([string]$name) }
    # Env: rather than [Environment]: PowerShell's own view of a deleted variable can lag otherwise.
    foreach ($item in @(Get-ChildItem Env:)) {
        if (-not $savedNames.Contains($item.Name)) {
            Remove-Item -LiteralPath "Env:$($item.Name)" -ErrorAction SilentlyContinue
        }
    }
    foreach ($entry in $Saved.GetEnumerator()) {
        Set-Item -LiteralPath "Env:$($entry.Key)" -Value ([string]$entry.Value)
    }
}

function Resolve-CudaToolkit {
    # Deliberately does NOT consult PATH or CUDA_PATH -- drifting to whatever toolkit the
    # machine happens to have is the bug this guards against. Set RHINO_CUDA_ROOT to
    # override with a non-standard install (an extracted conda tarball works fine).
    param([string]$Version, [switch]$AllowAnyVersion)

    $candidates = @(
        $env:RHINO_CUDA_ROOT,
        "C:\cuda$($Version -replace '\.', '')",
        "C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA\v$Version"
    ) | Where-Object { $_ }

    foreach ($candidate in $candidates) {
        $nvcc = Join-Path $candidate "bin\nvcc.exe"
        if (-not (Test-Path $nvcc)) { continue }
        $reported = (& $nvcc --version 2>&1 | Select-String -Pattern 'release ([0-9]+\.[0-9]+)').Matches.Groups[1].Value
        if ($reported -eq $Version) {
            Write-Log "CUDA $Version toolkit: $candidate"
            return $candidate
        }
        Write-Log "Ignoring CUDA toolkit at '$candidate': reports $reported, need $Version."
    }

    if ($AllowAnyVersion) {
        # Wrapper mode compiles no kernels, but DEVICE_CUDA/DEVICE_OPTIX stay ON, so CMake
        # still needs a toolkit for headers and the driver stubs -- just not a specific one.
        $anyRoots = @($env:RHINO_CUDA_ROOT, $env:CUDA_PATH)
        $anyRoots += @(Get-ChildItem -Path "C:\" -Directory -Filter "cuda*" -ErrorAction SilentlyContinue |
                       Sort-Object Name -Descending | ForEach-Object { $_.FullName })
        $anyRoots += @(Get-ChildItem -Path "C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA" -Directory -ErrorAction SilentlyContinue |
                       Sort-Object Name -Descending | ForEach-Object { $_.FullName })

        foreach ($root in ($anyRoots | Where-Object { $_ })) {
            $nvcc = Join-Path $root "bin\nvcc.exe"
            if (-not (Test-Path $nvcc)) { continue }
            $reported = (& $nvcc --version 2>&1 | Select-String -Pattern 'release ([0-9]+\.[0-9]+)').Matches.Groups[1].Value
            Write-Log ("WARNING: wrapper mode is using CUDA $reported at '$root' (wanted $Version). " +
                       "No kernels are built here so the PTX ISA pin is not at stake, but a release " +
                       "build on this machine will still fail until $Version is installed.")
            return $root
        }
    }

    throw ("No CUDA $Version toolkit found (looked in: $($candidates -join '; ')). " +
           "Kernels MUST be built with $Version -- a newer nvcc emits a PTX ISA that older " +
           "drivers reject (RH-98331). Install it, or point RHINO_CUDA_ROOT at it. " +
           "No admin needed: extract " +
           "https://conda.anaconda.org/nvidia/win-64/cuda-nvcc-$Version.140-0.tar.bz2 " +
           "(plus cuda-cudart-dev- and cuda-cccl- of the same version) into one folder.")
}

function Assert-KernelPtxIsaVersion {
    # Backstop for anyone who bypasses this script or hand-copies kernels: the ISA version
    # is right there in the PTX header, so check it rather than trusting the build.
    param([string]$LibDir, [string]$MaxIsaVersion)

    $ptxFiles = @(Get-ChildItem -Path $LibDir -Filter "*.ptx" -File -ErrorAction SilentlyContinue)
    if ($ptxFiles.Count -eq 0) {
        Write-Log "No PTX in '$LibDir' to verify."
        return
    }

    $max = [version]$MaxIsaVersion
    foreach ($ptx in $ptxFiles) {
        $line = Select-String -Path $ptx.FullName -Pattern '^\.version\s+([0-9]+\.[0-9]+)' | Select-Object -First 1
        if (-not $line) { throw "No .version directive in '$($ptx.Name)'." }
        $isa = [version]$line.Matches.Groups[1].Value
        if ($isa -gt $max) {
            throw ("'$($ptx.Name)' is PTX ISA $isa, max allowed is $max. Built with too new a " +
                   "CUDA toolkit -- older drivers will fail with 'Unsupported PTX version' (RH-98331).")
        }
        Write-Log "PTX ISA OK: $($ptx.Name) = $isa"
    }
}

$buildDirInput = if ($env:BUILD_DIR) { $env:BUILD_DIR } else { "build" }
$buildDir = if ([System.IO.Path]::IsPathRooted($buildDirInput)) { [System.IO.Path]::GetFullPath($buildDirInput) } else { [System.IO.Path]::GetFullPath((Join-Path $scriptRoot $buildDirInput)) }
$expectedBuildDir = [System.IO.Path]::GetFullPath((Join-Path $scriptRoot "build"))
$installDir = [System.IO.Path]::GetFullPath((Join-Path $scriptRoot "install"))
$expectedInstallDir = $installDir
$hipBuildDir = [System.IO.Path]::GetFullPath((Join-Path $scriptRoot "build_hip"))
$expectedHipBuildDir = $hipBuildDir

$guardErrors = New-Object System.Collections.Generic.List[string]
if (-not (PathsEqual -A $buildDir -B $expectedBuildDir)) {
    [void]$guardErrors.Add("For safety, BUILD_DIR must resolve to '$expectedBuildDir'. Current value resolves to '$buildDir'.")
}
if (-not (PathsEqual -A $installDir -B $expectedInstallDir)) {
    [void]$guardErrors.Add("For safety, install directory must resolve to '$expectedInstallDir'. Current value resolves to '$installDir'.")
}

$script:AllowedCleanupPaths = @($expectedBuildDir, $expectedInstallDir, $expectedHipBuildDir)

$libRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptRoot "..\lib"))
$rhinoCyclesRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptRoot "..\..\..\..\..\..\big_libs\RhinoCycles"))
$dllDest = Join-Path $rhinoCyclesRoot "ccycles\win\release"
$kernelDestinations = @(
    (Join-Path $dllDest "lib")
)

$cmakeExe = if (Test-Path "C:\Tools\cmake329\bin\cmake.exe") { "C:\Tools\cmake329\bin\cmake.exe" } else { "cmake" }
$optixDefaultRoot = "C:\ProgramData\NVIDIA Corporation\OptiX SDK 7.6.0"
# OPTIX_ROOT_DIR only when it holds 7.6.0: Rhino 10 devs point it at OptiX 8 or newer.
$optixRoot = @($env:OPTIX_ROOT_DIR, $optixDefaultRoot) | Where-Object {
    $_ -and (Select-String -LiteralPath (Join-Path $_ "include\optix.h") -Pattern '^#define\s+OPTIX_VERSION\s+70600\b' -Quiet -ErrorAction SilentlyContinue)
} | Select-Object -First 1
if (-not $optixRoot) {
    # CMake leaves OptiX out without a word when it finds no SDK.
    [void]$guardErrors.Add("No OptiX SDK 7.6.0 at '$optixDefaultRoot' or OPTIX_ROOT_DIR ('$env:OPTIX_ROOT_DIR'). Without it ccycles.dll has no OptiX.")
    $optixRoot = $optixDefaultRoot
}
# The nested cycles landing branch whose kernels the big_libs payload ships.
$kernelLandingBranch = "rhino-9.x"

# nvcc stamps the PTX ISA version, and a driver refuses any PTX newer than it knows.
# 12.2 => ISA 8.2 => back to driver r535. A 12.9 toolkit emits ISA 8.8, which needs r576
# and breaks OptiX outright (no cubin fallback). That regression has shipped twice:
# RH-87727, then RH-98331. Pinned explicitly because CMake would otherwise take nvcc from
# CUDA_PATH/PATH, so building on a 12.9 box silently reintroduces it.
$requiredCudaVersion = "12.2"
$maxPtxIsaVersion = "8.2"
# Absolute, so the build no longer depends on being launched from the cycles folder.
$dpcppRoot = ([System.IO.Path]::GetFullPath((Join-Path $libRoot "win64_vc15\dpcpp"))) -replace '\\', '/'
$levelZeroRoot = ([System.IO.Path]::GetFullPath((Join-Path $libRoot "win64_vc15\level-zero"))) -replace '\\', '/'
$vsBuildEnv = Resolve-VsBuildEnv
$vsGenerator = $vsBuildEnv.Generator
$msvcRedistDir = $vsBuildEnv.RedistDir
$windowsKitsDir = "C:/Program Files (x86)/Windows Kits/10"
$rhinoBranchRoot = $branchInfo.BranchRoot
$rhinoBranchName = $branchInfo.BranchName
$rhinoMajorVersion = $branchInfo.MajorVersion
$dockerHostRoot = $rhinoBranchRoot -replace '\\', '/'
$dockerContainerRoot = "/rhino/repo"
$dockerVolume = "${dockerHostRoot}:$dockerContainerRoot"
$dockerImage = "ubuntu-cycles-hip-build"
$hipContainer = "cycles-hip-$PID"
$hipLogPath = Join-Path $hipBuildDir "docker.log"
# Half the cores for HIP: the Windows build runs alongside.
$hipJobs = [Math]::Max(1, [int][Math]::Floor([Environment]::ProcessorCount / 2))
# Projects at once; each compiles its own files in parallel (/MP).
$msbuildJobs = [Math]::Max(1, [int][Math]::Floor([Environment]::ProcessorCount / 4))
$script:hipProcess = $null

$buildMode = $BuildType.ToLowerInvariant()

$buildConfig = switch ($buildMode) {
    "release" { "Release" }
    "wrapper" { "RelWithDebInfo" }
    default { throw "Unsupported build mode '$BuildType'." }
}

$wrappersConfig = if ($buildMode -eq "release") { "RelWithDebInfo" } else { $null }
$isWrapperMode = ($buildMode -eq "wrapper")
# Resolved here, not with the other roots above, because how strict we can be about the
# toolkit version depends on whether this build actually compiles kernels.
$processEnvBefore = $null
$script:SvnRetryCount = 500
$script:SvnRetryDelaySeconds = 1

function Test-RequiredLibContent {
    param([Parameter(Mandatory = $true)][string]$LibPath)
    if (-not (Test-Path (Join-Path $LibPath "openimageio\include\OpenImageIO\imageio.h"))) { return $false }
    if (-not (Test-Path (Join-Path $LibPath "openimageio\lib"))) { return $false }
    if (-not (Test-Path (Join-Path $LibPath "openexr\include\OpenEXR\ImfVersion.h"))) { return $false }
    return $true
}

function Get-CyclesLibrariesVersion {
    $versionHeaderPath = Join-Path $scriptRoot "src\util\version.h"
    if (-not (Test-Path $versionHeaderPath)) {
        throw "Could not find src\util\version.h."
    }

    $versionMatch = Select-String -Path $versionHeaderPath -Pattern '^\s*#define\s+CYCLES_BLENDER_LIBRARIES_VERSION\s+(\S+)'
    if (-not $versionMatch -or -not $versionMatch.Matches -or $versionMatch.Matches.Count -eq 0) {
        throw "Could not determine CYCLES_BLENDER_LIBRARIES_VERSION from src\util\version.h."
    }

    return $versionMatch.Matches[0].Groups[1].Value.Trim('"')
}

function Get-SvnRetryDelaySeconds {
    return $script:SvnRetryDelaySeconds
}

function Invoke-SvnCommand {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)

    & svn @Arguments 2>&1 | Out-Host
    return $LASTEXITCODE
}

function Ensure-SvnLib {
    param(
        [Parameter(Mandatory = $true)][string]$LibName,
        [Parameter(Mandatory = $true)][string]$SvnLibBaseUrl
    )

    $libPath = Join-Path $libRoot $LibName
    if ((Test-Path $libPath) -and (Test-RequiredLibContent -LibPath $libPath)) {
        Write-Log "[SVN] $LibName ready."
        return
    }

    if (-not (Test-Path $libRoot)) {
        New-Item -Path $libRoot -ItemType Directory -Force | Out-Null
    }

    $maxAttempts = $script:SvnRetryCount + 1
    $lastSvnExitCode = 0

    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        $workingCopyExists = Test-Path (Join-Path $libPath ".svn")
        $operation = if ($workingCopyExists) { "update" } else { "checkout" }
        Write-Log "[SVN] $LibName attempt $attempt/$maxAttempts ($operation)."

        if ($workingCopyExists) {
            $cleanupExitCode = Invoke-SvnCommand -Arguments @("--non-interactive", "cleanup", $libPath)
            if ($cleanupExitCode -ne 0) {
                $lastSvnExitCode = $cleanupExitCode
            }
            else {
                $lastSvnExitCode = Invoke-SvnCommand -Arguments @("--non-interactive", "update", $libPath)
            }
        }
        else {
            $lastSvnExitCode = Invoke-SvnCommand -Arguments @("--non-interactive", "checkout", "--force", "$SvnLibBaseUrl/$LibName", $libPath)
        }

        if ($lastSvnExitCode -eq 0 -and (Test-RequiredLibContent -LibPath $libPath)) {
            Write-Log "[SVN] $LibName ready."
            return
        }

        if ($attempt -lt $maxAttempts) {
            $reason = if ($lastSvnExitCode -ne 0) { "svn exit code $lastSvnExitCode" } else { "required files are still missing" }
            $delaySeconds = Get-SvnRetryDelaySeconds
            Write-Log "[SVN] $LibName attempt $attempt/$maxAttempts failed ($reason). Retrying in $delaySeconds seconds."
            Start-Sleep -Seconds $delaySeconds
        }
    }

    throw "Failed to prepare SVN library '$LibName' after $maxAttempts attempt(s)."
}

function Remove-DirectorySafe {
    param([Parameter(Mandatory = $true)][string]$Path)

    Assert-AllowedCleanupPath -Path $Path

    if (-not (Test-Path $Path)) {
        Write-Log "Cleanup skipped; folder not found: '$Path'."
        return
    }

    $previousProgressPreference = $ProgressPreference
    try {
        $ProgressPreference = "SilentlyContinue"
        try {
            Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
            Write-Log "Cleaned '$Path'."
        }
        catch {
            $stalePath = "$Path.stale.$([DateTime]::Now.ToString('yyyyMMdd_HHmmss'))"
            try {
                Rename-Item -LiteralPath $Path -NewName (Split-Path -Leaf $stalePath) -ErrorAction Stop
                Write-Log "WARNING: Could not clean '$Path'. Renamed to '$stalePath'."
            }
            catch {
                Write-Log "WARNING: Could not clean '$Path'. Continuing."
            }
        }
    }
    finally {
        $ProgressPreference = $previousProgressPreference
    }
}

function Copy-PrimaryBinaries {
    $files = @(
        "ccycles.dll",
        "ccycles.pdb",
        "cycles_kernel_oneapi_jit.dll",
        "sycl6.dll",
        "pi_level_zero.dll",
        "xptifw.dll",
        "ze_loader.dll"
    )

    foreach ($file in $files) {
        $source = Join-Path $installDir $file
        if (Test-Path $source) {
            Copy-Item -LiteralPath $source -Destination $dllDest -Force
            $destination = Join-Path $dllDest $file
            $stamp = (Get-Item -LiteralPath $destination).LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss")
            Write-Log "Copied $file ($stamp)."
        }
        else {
            # Do not stall the build, but record it so it is reported loudly at the end.
            [void]$script:OutputErrors.Add("Missing build output: $source")
            Write-Log "ERROR: Missing build output '$source'."
        }
    }
}

function Copy-KernelArtifacts {
    # PurgePatterns names the kernel families this run owns, so binaries for an arch
    # that is no longer built cannot linger in the destination and get loaded later.
    # A family is only purged when this run actually produced one, otherwise a failed
    # or skipped stage would wipe good kernels (e.g. the HIP fatbins without Docker).
    param([string[]]$PurgePatterns = @())

    $installLibDir = Join-Path $installDir "lib"
    if (-not (Test-Path $installLibDir)) {
        Write-Log "WARNING: Missing '$installLibDir'."
        return
    }

    foreach ($destination in $kernelDestinations) {
        New-Item -ItemType Directory -Path $destination -Force | Out-Null

        foreach ($pattern in $PurgePatterns) {
            $fresh = @(Get-ChildItem -Path $installLibDir -Filter $pattern -File -ErrorAction SilentlyContinue)
            if ($fresh.Count -eq 0) {
                Write-Log "Not purging '$pattern' in '$destination'; this build produced none."
                continue
            }

            $freshNames = $fresh.Name
            Get-ChildItem -Path $destination -Filter $pattern -File -ErrorAction SilentlyContinue |
                Where-Object { $freshNames -notcontains $_.Name } |
                ForEach-Object {
                    Remove-Item -LiteralPath $_.FullName -Force
                    Write-Log "Purged stale kernel '$($_.Name)' from '$destination'."
                }
        }

        Copy-Item -Path (Join-Path $installLibDir "*") -Destination $destination -Force
        Assert-KernelPtxIsaVersion -LibDir $destination -MaxIsaVersion $maxPtxIsaVersion
    }
}

function Copy-KernelSources {
    # RhinoCyclesKernelCompiler compiles these at runtime; if they drift from
    # ccycles.dll the KernelData layouts mismatch and GPU compiles break.
    param([switch]$Optional)

    $installSourceDir = Join-Path $installDir "source"
    if (-not (Test-Path $installSourceDir)) {
        if ($Optional) {
            # Only the CMake install target stages install\source, so wrapper builds
            # legitimately have none; they leave the deployed sources as they are.
            Write-Log "WARNING: No kernel source tree at '$installSourceDir'; kernel sources NOT refreshed."
        }
        else {
            [void]$script:OutputErrors.Add("Missing build output: $installSourceDir")
            Write-Log "ERROR: Missing kernel source tree '$installSourceDir'."
        }
        return
    }

    $sourceDest = Join-Path $dllDest "source"
    robocopy $installSourceDir $sourceDest /MIR /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) {
        [void]$script:OutputErrors.Add("Failed to copy kernel sources to '$sourceDest' (robocopy $LASTEXITCODE).")
        Write-Log "ERROR: robocopy of kernel sources failed ($LASTEXITCODE)."
    }
    else {
        Write-Log "Copied kernel source tree to '$sourceDest'."
    }
}

function Copy-AllOutputs {
    New-Item -ItemType Directory -Path $dllDest -Force | Out-Null
    foreach ($destination in $kernelDestinations) {
        New-Item -ItemType Directory -Path $destination -Force | Out-Null
    }

    Copy-PrimaryBinaries
    # CUDA cubins and the OptiX/compute PTX come from the Windows build, the HIP fatbins from Docker.
    Copy-KernelArtifacts -PurgePatterns @("kernel_sm_*.cubin", "kernel_*.ptx", "kernel_gfx*.fatbin")
    Copy-KernelSources
}

# RH-99525: ccycles.dll without oneAPI loads fine and just never offers an Intel GPU, so check.
function Assert-OneApiCompiledIn {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $text = [System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($Path))
    if (-not $text.Contains("oneAPI device capabilities")) {
        throw "'$Path' was built without oneAPI (Intel GPU) support; not copying it (RH-99525)."
    }
    Write-Log "ccycles.dll has oneAPI support."
}

function Get-NormalizedText {
    param([Parameter(Mandatory = $true)][string]$Path)
    return ([System.IO.File]::ReadAllText($Path) -replace "`r`n", "`n")
}

# Wrapper mode keeps the payload's kernels, so the kernel source must be what they were built from.
function Assert-KernelSourceUnchanged {
    $payloadSourceDir = Join-Path $dllDest "source"
    $payloadFiles = @(Get-ChildItem -LiteralPath $payloadSourceDir -Recurse -File -ErrorAction SilentlyContinue)
    if ($payloadFiles.Count -eq 0) {
        throw "No kernel source at '$payloadSourceDir' to compare with; build release instead."
    }

    $nanovdbDir = Join-Path $libRoot "win64_vc15\openvdb\include\nanovdb"
    $changed = New-Object System.Collections.Generic.List[string]
    foreach ($file in $payloadFiles) {
        $relative = $file.FullName.Substring($payloadSourceDir.Length).TrimStart('\')
        $repoFile = if ($relative -like "nanovdb\*") {
            Join-Path $nanovdbDir $relative.Substring("nanovdb\".Length)
        }
        else {
            Join-Path $scriptRoot "src\$relative"
        }

        if (-not (Test-Path -LiteralPath $repoFile)) {
            [void]$changed.Add("$relative (missing)")
        }
        elseif (-not [string]::Equals((Get-NormalizedText -Path $file.FullName), (Get-NormalizedText -Path $repoFile), [System.StringComparison]::Ordinal)) {
            [void]$changed.Add($relative)
        }
    }

    if ($changed.Count -gt 0) {
        throw ("Kernel source differs from '$payloadSourceDir' in: $($changed -join ', '). " +
               "The payload's kernels would not match ccycles.dll; build release instead.")
    }
    Write-Log "Kernel source matches '$payloadSourceDir' ($($payloadFiles.Count) files)."
}

# source\ lacks the oneAPI device kernel and the kernel CMake, so hold src\kernel to the landing branch too.
function Assert-KernelTreeMatchesLanding {
    $ref = "origin/$kernelLandingBranch"
    $resolved = & git -C $scriptRoot rev-parse --verify --quiet "$ref^{commit}"
    if ($LASTEXITCODE -ne 0 -or -not $resolved) {
        throw "Could not find '$ref' to compare src\kernel with; fetch it, or build release instead."
    }

    $changed = @(& git -C $scriptRoot diff --name-only $ref -- src/kernel)
    if ($LASTEXITCODE -ne 0) {
        throw "git diff against '$ref' failed with code $LASTEXITCODE."
    }
    if ($changed.Count -gt 0) {
        throw ("src\kernel differs from '$ref' in: $($changed -join ', '). " +
               "The payload's kernels would not match ccycles.dll; build release instead.")
    }
    Write-Log "src\kernel matches '$ref'."
}

function Get-PeImportNames {
    param([Parameter(Mandatory = $true)][string]$Path)

    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $peOffset = [BitConverter]::ToInt32($bytes, 0x3C)
    if ([BitConverter]::ToUInt32($bytes, $peOffset) -ne 0x4550) {
        throw "'$Path' is not a PE file."
    }
    $sectionCount = [BitConverter]::ToUInt16($bytes, $peOffset + 6)
    $optionalHeader = $peOffset + 24
    $sectionTable = $optionalHeader + [BitConverter]::ToUInt16($bytes, $peOffset + 20)
    $is64 = ([BitConverter]::ToUInt16($bytes, $optionalHeader) -eq 0x20B)
    $dataDirectories = $optionalHeader + $(if ($is64) { 112 } else { 96 })

    function ConvertTo-FileOffset([uint32]$Rva) {
        for ($i = 0; $i -lt $sectionCount; $i++) {
            $section = $sectionTable + 40 * $i
            $va = [BitConverter]::ToUInt32($bytes, $section + 12)
            $size = [Math]::Max([BitConverter]::ToUInt32($bytes, $section + 8), [BitConverter]::ToUInt32($bytes, $section + 16))
            if ($Rva -ge $va -and $Rva -lt $va + $size) {
                return [int]($Rva - $va + [BitConverter]::ToUInt32($bytes, $section + 20))
            }
        }
        throw "RVA $Rva of '$Path' is outside every section."
    }

    function Read-AsciiZ([int]$Offset) {
        $end = $Offset
        while ($bytes[$end] -ne 0) { $end++ }
        return [System.Text.Encoding]::ASCII.GetString($bytes, $Offset, $end - $Offset)
    }

    $names = New-Object System.Collections.Generic.List[string]
    # Import table (directory 1, 20-byte descriptors, name RVA at +12) and
    # delay-load table (directory 13, 32-byte descriptors, name RVA at +4).
    foreach ($table in @(@(1, 20, 12), @(13, 32, 4))) {
        $rva = [BitConverter]::ToUInt32($bytes, $dataDirectories + 8 * $table[0])
        if ($rva -eq 0) { continue }
        $descriptor = ConvertTo-FileOffset $rva
        while ($true) {
            $nameRva = [BitConverter]::ToUInt32($bytes, $descriptor + $table[2])
            if ($nameRva -eq 0) { break }
            [void]$names.Add((Read-AsciiZ (ConvertTo-FileOffset $nameRva)))
            $descriptor += $table[1]
        }
    }
    return $names
}

# Without OptiX (CFGMGR32) or oneAPI (sycl) ccycles.dll loads fine and silently drops those GPUs.
function Assert-GpuBackendImports {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Expected '$Path' to check its imports."
    }
    $imports = Get-PeImportNames -Path $Path
    $missing = @()
    if (-not ($imports -match '^sycl\d*d?\.dll$')) { $missing += "sycl (oneAPI)" }
    if (-not ($imports -contains "cfgmgr32.dll")) { $missing += "CFGMGR32 (OptiX)" }
    if ($missing.Count -gt 0) {
        throw "'$Path' does not import $($missing -join ' or '); not copying it. Imports: $($imports -join ', ')."
    }
    Write-Log "ccycles.dll imports $(($imports -match '^sycl') -join ', ') and CFGMGR32."
}

function Copy-WrapperOnlyOutputs {
    New-Item -ItemType Directory -Path $dllDest -Force | Out-Null

    $wrapperDllSource = Join-Path $installDir "ccycles.dll"
    if (-not (Test-Path $wrapperDllSource)) {
        throw "Expected wrapper DLL was not found: '$wrapperDllSource'."
    }
    $wrapperDllDest = Join-Path $dllDest "ccycles.dll"
    Copy-Item -LiteralPath $wrapperDllSource -Destination $wrapperDllDest -Force
    $stamp = (Get-Item -LiteralPath $wrapperDllDest).LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss")
    Write-Log "Copied ccycles.dll ($stamp)."

    $wrapperPdbSource = Join-Path $installDir "ccycles.pdb"
    if (Test-Path $wrapperPdbSource) {
        $wrapperPdbDest = Join-Path $dllDest "ccycles.pdb"
        Copy-Item -LiteralPath $wrapperPdbSource -Destination $wrapperPdbDest -Force
        Write-Log "Copied ccycles.pdb."
    }
    else {
        Write-Log "WARNING: Wrapper symbols were not found at '$wrapperPdbSource'."
    }

    Copy-KernelSources -Optional
}

function Promote-DebuggableWrappersToInstall {
    param([Parameter(Mandatory = $true)][string]$WrapperConfig)

    # Wrapper target is ccycles.dll; keep device/kernel binaries from Release install.
    $wrapperDllSource = Join-Path $buildDir "bin\$WrapperConfig\ccycles.dll"
    $wrapperDllDest = Join-Path $installDir "ccycles.dll"
    if (-not (Test-Path $wrapperDllSource)) {
        throw "Expected wrapper DLL was not found: '$wrapperDllSource'."
    }
    Copy-Item -LiteralPath $wrapperDllSource -Destination $wrapperDllDest -Force
    Write-Log "Promoted debuggable wrapper: '$wrapperDllDest' from '$wrapperDllSource'."
}

function Promote-CcyclesPdbToInstall {
    param([Parameter(Mandatory = $true)][string[]]$ConfigCandidates)

    foreach ($config in $ConfigCandidates) {
        if ([string]::IsNullOrWhiteSpace($config)) {
            continue
        }

        $pdbSource = Join-Path $buildDir "bin\$config\ccycles.pdb"
        if (Test-Path $pdbSource) {
            $pdbDest = Join-Path $installDir "ccycles.pdb"
            Copy-Item -LiteralPath $pdbSource -Destination $pdbDest -Force
            Write-Log "Promoted wrapper symbols: '$pdbDest' from '$pdbSource'."
            return
        }
    }

    Write-Log "ccycles.pdb not found in candidate configs ($($ConfigCandidates -join ', '))."
}

function Assert-DockerReady {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        throw "Docker was not found. The AMD (HIP) kernels are built in a Linux container."
    }

    # A stopped daemon writes to stderr, which Stop would turn into an error before the start below.
    $ErrorActionPreference = "Continue"
    & docker version *> $null
    if ($LASTEXITCODE -ne 0) {
        Write-Log "Starting Docker Desktop..."
        & docker desktop start | Out-Host

        $deadline = (Get-Date).AddSeconds(120)
        do {
            Start-Sleep -Seconds 3
            & docker version *> $null
        } while ($LASTEXITCODE -ne 0 -and (Get-Date) -lt $deadline)
        if ($LASTEXITCODE -ne 0) {
            throw "Docker did not become ready within two minutes; the AMD (HIP) kernels need it."
        }
    }
    Write-Log "Docker is ready."
}

# The HIP kernels build in Docker while the Windows build runs.
function Start-DockerHipBuild {
    # Piped: building from this folder would send gigabytes of build output as context.
    Get-Content -LiteralPath (Join-Path $scriptRoot "DockerfileHIP") -Raw | & docker build -t $dockerImage - | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "docker build of the HIP image failed with code $LASTEXITCODE."
    }

    # Also capped by the Docker VM's memory (half the PC's by default): a HIP clang peaks near 1.2 GB.
    $jobs = $hipJobs
    $vmBytes = 0L
    if ([long]::TryParse(((& docker info --format '{{.MemTotal}}' 2>$null) | Select-Object -First 1), [ref]$vmBytes) -and $vmBytes -gt 0) {
        $jobs = [Math]::Max(1, [Math]::Min($jobs, [int][Math]::Floor($vmBytes / 1.5GB)))
    }

    New-Item -ItemType Directory -Path $hipBuildDir -Force | Out-Null
    $runArgs = "run --rm --name $hipContainer -e CYCLES_HIP_BUILD_JOBS=$jobs -v `"$dockerVolume`" $dockerImage"
    $script:hipProcess = Start-Process -FilePath (Get-Command docker).Source -ArgumentList $runArgs -NoNewWindow -PassThru `
        -RedirectStandardOutput $hipLogPath -RedirectStandardError "$hipLogPath.err"
    # Without the handle, ExitCode stays empty after the process ends.
    $null = $script:hipProcess.Handle
    Write-Log "HIP kernels: building in container $hipContainer, $jobs at a time; output in $hipLogPath."
}

function Wait-DockerHipBuild {
    # In slices: one long WaitForExit() holds off Ctrl+C until the container is done.
    while (-not $script:hipProcess.WaitForExit(2000)) { }
    $hipExitCode = $script:hipProcess.ExitCode
    $script:hipProcess = $null
    Get-Content -LiteralPath $hipLogPath, "$hipLogPath.err" -ErrorAction SilentlyContinue | Out-Host
    if ($hipExitCode -ne 0) {
        throw "The HIP kernel build in Docker failed with code $hipExitCode; nothing was copied."
    }
}

function Stop-DockerHipBuild {
    $ErrorActionPreference = "Continue"
    & docker rm -f $hipContainer *> $null
    $null = $script:hipProcess.WaitForExit(30000)
    $script:hipProcess = $null
}

$overallSw = [System.Diagnostics.Stopwatch]::StartNew()
$exitCode = 1

try {
    Write-Log "Log file: $logPath"
    Write-Log "Script root: $scriptRoot"
    Write-Log "Build mode: $buildMode"
    Write-Log "Build config: $buildConfig"
    Write-Log "VS generator: $vsGenerator"
    Write-Log "MSVC redist dir: $msvcRedistDir"
    if ($isWrapperMode) {
        Write-Log "Wrapper mode: wrapper-only build (CUDA/OptiX/HIP/oneAPI enabled with no kernel binaries, no Linux libraries, no Docker stage; version info still applied)."
    }
    if ($wrappersConfig) {
        Write-Log "Wrapper override config: $wrappersConfig"
    }
    Write-Log "Build dir: $buildDir"
    Write-Log "Install dir: $installDir"
    Write-Log "HIP build dir: $hipBuildDir"
    Write-Log "Rhino branch root: $rhinoBranchRoot"
    Write-Log "Rhino branch: $rhinoBranchName (label from $($branchInfo.Source)); major $rhinoMajorVersion from $($branchInfo.MajorSource)"
    Write-Log "Docker volume: $dockerVolume"
    Write-Log "SVN retries after first failure: $script:SvnRetryCount (fixed $script:SvnRetryDelaySeconds second delay)."
    Write-Log "Allowed cleanup paths: $($script:AllowedCleanupPaths -join ', ')"

    if ($guardErrors.Count -gt 0) {
        throw ($guardErrors -join " ")
    }

    # Put back in finally: OPTIX_ROOT_DIR and the vcvars import below change this shell's environment.
    $processEnvBefore = [Environment]::GetEnvironmentVariables('Process')
    # FindOptiX prefers the environment's OPTIX_ROOT_DIR over -DOPTIX_ROOT_DIR.
    $env:OPTIX_ROOT_DIR = $optixRoot
    $cudaRoot = (Resolve-CudaToolkit -Version $requiredCudaVersion -AllowAnyVersion:$isWrapperMode) -replace '\\', '/'
    if (-not $isWrapperMode) {
        # Only kernel builds run nvcc, and only nvcc needs the older host toolset.
        Import-CudaHostToolsetEnv -InstallPath $vsBuildEnv.InstallPath
    }

    Invoke-TimedStage -Name "Ensure SVN Libraries" -Action {
        if (-not (Get-Command svn -ErrorAction SilentlyContinue)) {
            throw "svn was not found on PATH."
        }
        $cyclesLibVersion = Get-CyclesLibrariesVersion
        $svnLibBaseUrl = "https://svn.blender.org/svnroot/bf-blender/tags/blender-$cyclesLibVersion-release/lib"
        if (-not $isWrapperMode) {
            Ensure-SvnLib -LibName "linux_x86_64_glibc_228" -SvnLibBaseUrl $svnLibBaseUrl
        }
        Ensure-SvnLib -LibName "win64_vc15" -SvnLibBaseUrl $svnLibBaseUrl
    }

    if ($isWrapperMode) {
        Invoke-TimedStage -Name "Check Kernel Source" -Action {
            Assert-KernelSourceUnchanged
            Assert-KernelTreeMatchesLanding
        }
    }
    else {
        # Before building: without Docker the payload would keep stale AMD kernels.
        Invoke-TimedStage -Name "Check Docker" -Action { Assert-DockerReady }
    }

    Invoke-TimedStage -Name "Clean Build Folders" -Action {
        Remove-DirectorySafe -Path $buildDir
        Remove-DirectorySafe -Path $installDir
        Remove-DirectorySafe -Path $hipBuildDir
    }

    Invoke-TimedStage -Name "Configure + Build ($buildMode)" -Action {
        $cmakeArgs = @(
            "-S", $scriptRoot,
            "-B", $buildDir,
            "-G", $vsGenerator,
            "-A", "x64",
            # v142 (14.29) toolset: the bundled DPC++ (Clang 16) can't compile the VS2022 14.4x STL
            # (needs Clang 19+). The cycles-only tree has no Rhino >=VS2022 guard. Drop when DPC++ is updated.
            "-T", "v142",
            "-DWITH_CYCLES_ALEMBIC=OFF",
            "-DWITH_CYCLES_USD=OFF",
            "-DWITH_CYCLES_HYDRA_RENDER_DELEGATE=OFF",
            "-DSYCL_ROOT_DIR=$dpcppRoot",
            "-DLEVEL_ZERO_ROOT_DIR=$levelZeroRoot",
            "-DMSVC_REDIST_DIR=$msvcRedistDir",
            "-DWINDOWS_KITS_DIR=$windowsKitsDir"
        )

        # No sm_90/sm_120 here: this Cycles' kernel/device/cuda/config.h only defines launch
        # bounds up to __CUDA_ARCH__ 899 and #errors above that. Blackwell runs the compute_75
        # PTX via JIT until that ladder is extended upstream.
        if ($isWrapperMode) {
            $cmakeArgs += @(
                "-DWITH_CYCLES_DEVICE_CUDA=ON",
                "-DWITH_CYCLES_DEVICE_OPTIX=ON",
                "-DWITH_CYCLES_CUDA_BINARIES=OFF",
                "-DCYCLES_CUDA_BINARIES_ARCH=sm_50;sm_52;sm_60;sm_61;sm_70;sm_75;sm_86;sm_89;compute_75",
                "-DOPTIX_ROOT_DIR=$optixRoot",
                "-DCUDA_TOOLKIT_ROOT_DIR=$cudaRoot",
                "-DCUDA_NVCC_EXECUTABLE=$cudaRoot/bin/nvcc.exe",
                "-DWITH_CYCLES_DEVICE_HIP=ON",
                "-DWITH_CYCLES_HIP_BINARIES=OFF",
                # RH-99525: never OFF - a ccycles.dll without oneAPI silently drops every Intel GPU.
                "-DWITH_CYCLES_DEVICE_ONEAPI=ON",
                "-DWITH_CYCLES_ONEAPI_BINARIES=OFF"
            )
        }
        else {
            $cmakeArgs += @(
                "-DWITH_CYCLES_CUDA_BINARIES=ON",
                "-DWITH_CYCLES_DEVICE_OPTIX=ON",
                "-DCYCLES_CUDA_BINARIES_ARCH=sm_50;sm_52;sm_60;sm_61;sm_70;sm_75;sm_86;sm_89;compute_75",
                "-DOPTIX_ROOT_DIR=$optixRoot",
                "-DCUDA_TOOLKIT_ROOT_DIR=$cudaRoot",
                "-DCUDA_NVCC_EXECUTABLE=$cudaRoot/bin/nvcc.exe",
                "-DWITH_CYCLES_DEVICE_ONEAPI=ON",
                "-DWITH_CYCLES_DEVICE_HIP=ON"
            )
        }

        if (-not $isWrapperMode) {
            Start-DockerHipBuild
        }

        & $cmakeExe @cmakeArgs | Out-Host
        if ($LASTEXITCODE -ne 0) {
            throw "CMake configure failed with code $LASTEXITCODE."
        }

        Push-Location $buildDir
        try {
            $buildTarget = if ($isWrapperMode) { "ccycles" } else { "install" }
            & $cmakeExe --build . --target $buildTarget --config $buildConfig --parallel $msbuildJobs | Out-Host
            $buildExitCode = $LASTEXITCODE
        }
        finally {
            Pop-Location
        }

        if ($buildExitCode -ne 0) {
            if ($isWrapperMode) {
                throw "Wrapper build failed with code $buildExitCode."
            }
            throw "CMake build/install failed with code $buildExitCode."
        }

        if ($isWrapperMode) {
            # Stage the wrapper into the install dir so versioninfo_changer.ps1
            # can stamp version metadata onto ccycles.dll there.
            New-Item -ItemType Directory -Path $installDir -Force | Out-Null
            Promote-DebuggableWrappersToInstall -WrapperConfig $buildConfig
            Promote-CcyclesPdbToInstall -ConfigCandidates @($buildConfig)
            return
        }

        if ($wrappersConfig) {
            Push-Location $buildDir
            try {
                & $cmakeExe --build . --target ccycles --config $wrappersConfig --parallel $msbuildJobs | Out-Host
                $wrapperBuildExitCode = $LASTEXITCODE
            }
            finally {
                Pop-Location
            }

            if ($wrapperBuildExitCode -ne 0) {
                throw "Wrapper build failed with code $wrapperBuildExitCode."
            }

            Promote-DebuggableWrappersToInstall -WrapperConfig $wrappersConfig
        }

        $pdbCandidates = @()
        if ($wrappersConfig) {
            $pdbCandidates += $wrappersConfig
        }
        $pdbCandidates += $buildConfig
        Promote-CcyclesPdbToInstall -ConfigCandidates $pdbCandidates
    }

    if (-not $isWrapperMode) {
        Invoke-TimedStage -Name "Wait for HIP Kernels" -Action { Wait-DockerHipBuild }
    }

    Invoke-TimedStage -Name "Update Version Info" -Action {
        Push-Location ([System.IO.Path]::GetFullPath((Join-Path $scriptRoot "..")))
        try {
            & powershell -NoProfile -ExecutionPolicy Bypass -File ".\versioninfo_changer.ps1" -RhinoBranchName $rhinoBranchName | Out-Host
            # An unstamped or lower-stamped ccycles.dll must not reach big_libs.
            if ($LASTEXITCODE -ne 0) {
                throw "versioninfo_changer.ps1 failed with code $LASTEXITCODE; not copying build outputs."
            }
        }
        finally {
            Pop-Location
        }
    }

    Invoke-TimedStage -Name "Copy Build Outputs" -Action {
        Assert-OneApiCompiledIn -Path (Join-Path $installDir "ccycles.dll")
        Assert-GpuBackendImports -Path (Join-Path $installDir "ccycles.dll")
        if ($isWrapperMode) {
            Copy-WrapperOnlyOutputs
        }
        else {
            Copy-AllOutputs
        }
    }

    $exitCode = 0
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    $exitCode = 1
}
finally {
    if ($script:hipProcess) {
        Stop-DockerHipBuild
    }
    if ($processEnvBefore) {
        Restore-ProcessEnvironment $processEnvBefore
    }
    $overallSw.Stop()

    Write-Log ""
    Write-Log "=== Timing Summary ==="
    foreach ($entry in $script:StageTimings) {
        Write-Log ("{0}: {1:N1}s ({2})" -f $entry.Name, $entry.Seconds, $entry.Status)
    }
    Write-Log ("Total elapsed: {0:N1}s" -f $overallSw.Elapsed.TotalSeconds)

    if ($script:OutputErrors.Count -gt 0) {
        if ($exitCode -eq 0) { $exitCode = 1 }
        Write-Log ""
        Write-Log "########################################################################"
        Write-Log ("###  BUILD OUTPUT ERROR: {0} required file(s) missing  ###" -f $script:OutputErrors.Count)
        foreach ($err in $script:OutputErrors) {
            Write-Log "###    - $err"
        }
        Write-Log "###  (other outputs may have copied fine; the above did NOT)"
        Write-Log "########################################################################"
    }

    Write-Log "Final exit code: $exitCode"

    if ($script:TranscriptStarted) {
        try {
            Stop-Transcript | Out-Null
        }
        catch {
        }
    }
}

exit $exitCode
