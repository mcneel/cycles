[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    # hybrid = what ships (Release kernels + RelWithDebInfo ccycles.dll/pdb).
    # wrapper = ccycles.dll/pdb only, all GPU devices on; kernels and kernel sources untouched.
    [ValidateSet("release", "debug", "release_debuggable", "hybrid", "wrapper")]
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
$optixRoot = "C:\ProgramData\NVIDIA Corporation\OptiX SDK 7.6.0"
# The nested cycles landing branch whose kernels the big_libs payload ships.
$kernelLandingBranch = "rhino8_cycles35"
$dpcppRoot = "..\lib\win64_vc15\dpcpp"
$levelZeroRoot = "..\lib\win64_vc15\level-zero"
$msvcRedistDir = "C:/Program Files (x86)/Microsoft Visual Studio/2019/Professional/VC/Redist/MSVC/14.29.30133"
$windowsKitsDir = "C:/Program Files (x86)/Windows Kits/10"
$rhinoBranchRoot = $branchInfo.BranchRoot
$rhinoBranchName = $branchInfo.BranchName
$rhinoMajorVersion = $branchInfo.MajorVersion
$dockerHostRoot = $rhinoBranchRoot -replace '\\', '/'
$dockerContainerRoot = "/rhino/repo"
$dockerVolume = "${dockerHostRoot}:$dockerContainerRoot"

$buildMode = $BuildType.ToLowerInvariant()

$buildConfig = switch ($buildMode) {
    "debug" { "Debug" }
    "release" { "Release" }
    "release_debuggable" { "RelWithDebInfo" }
    "hybrid" { "Release" }
    "wrapper" { "RelWithDebInfo" }
    default { throw "Unsupported build mode '$BuildType'." }
}

$wrappersConfig = if ($buildMode -eq "hybrid") { "RelWithDebInfo" } else { $null }
$isWrapperMode = ($buildMode -eq "wrapper")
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
            Write-Log "WARNING: Missing '$source'."
        }
    }
}

function Copy-KernelArtifacts {
    $installLibDir = Join-Path $installDir "lib"
    if (-not (Test-Path $installLibDir)) {
        Write-Log "WARNING: Missing '$installLibDir'."
        return
    }

    foreach ($destination in $kernelDestinations) {
        New-Item -ItemType Directory -Path $destination -Force | Out-Null
        Copy-Item -Path (Join-Path $installLibDir "*") -Destination $destination -Force
    }
}

function Copy-AllOutputs {
    New-Item -ItemType Directory -Path $dllDest -Force | Out-Null
    foreach ($destination in $kernelDestinations) {
        New-Item -ItemType Directory -Path $destination -Force | Out-Null
    }

    Copy-PrimaryBinaries
    Copy-KernelArtifacts
    Copy-KernelSources
}

# The payload ships the kernel source for runtime compiles; wrapper mode compares against it.
function Copy-KernelSources {
    $installSourceDir = Join-Path $installDir "source"
    if (-not (Test-Path $installSourceDir)) {
        Write-Log "WARNING: Missing '$installSourceDir'; kernel sources NOT refreshed."
        return
    }

    $sourceDest = Join-Path $dllDest "source"
    robocopy $installSourceDir $sourceDest /MIR /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) {
        throw "robocopy of kernel sources to '$sourceDest' failed ($LASTEXITCODE)."
    }
    Write-Log "Copied kernel source tree to '$sourceDest'."
}

function Copy-WrapperOnlyOutputs {
    New-Item -ItemType Directory -Path $dllDest -Force | Out-Null

    $files = @("ccycles.dll", "ccycles.pdb")
    foreach ($file in $files) {
        if (-not (Test-Path (Join-Path $installDir $file))) {
            throw "Expected wrapper output was not found: '$(Join-Path $installDir $file)'."
        }
    }

    foreach ($file in $files) {
        Copy-Item -LiteralPath (Join-Path $installDir $file) -Destination $dllDest -Force
        $stamp = (Get-Item -LiteralPath (Join-Path $dllDest $file)).LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss")
        Write-Log "Copied $file ($stamp)."
    }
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
        throw "No kernel source at '$payloadSourceDir' to compare with; build hybrid instead."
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
               "The payload's kernels would not match ccycles.dll; build hybrid instead.")
    }
    Write-Log "Kernel source matches '$payloadSourceDir' ($($payloadFiles.Count) files)."
}

# source\ lacks the oneAPI device kernel and the kernel CMake, so hold src\kernel to the landing branch too.
function Assert-KernelTreeMatchesLanding {
    $ref = "origin/$kernelLandingBranch"
    $resolved = & git -C $scriptRoot rev-parse --verify --quiet "$ref^{commit}"
    if ($LASTEXITCODE -ne 0 -or -not $resolved) {
        throw "Could not find '$ref' to compare src\kernel with; fetch it, or build hybrid instead."
    }

    $changed = @(& git -C $scriptRoot diff --name-only $ref -- src/kernel)
    if ($LASTEXITCODE -ne 0) {
        throw "git diff against '$ref' failed with code $LASTEXITCODE."
    }
    if ($changed.Count -gt 0) {
        throw ("src\kernel differs from '$ref' in: $($changed -join ', '). " +
               "The payload's kernels would not match ccycles.dll; build hybrid instead.")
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

function Ensure-DockerReady {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        Write-Log "Docker CLI was not found. Skipping Docker HIP step."
        return $false
    }

    & docker version *> $null
    if ($LASTEXITCODE -eq 0) {
        return $true
    }

    Write-Log "Starting Docker Desktop..."
    & docker desktop start | Out-Host

    $deadline = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $deadline) {
        & docker version *> $null
        if ($LASTEXITCODE -eq 0) {
            return $true
        }
        Start-Sleep -Seconds 3
    }

    Write-Log "Docker Desktop did not become ready. Skipping Docker HIP step."
    return $false
}

function Run-DockerHipFlow {
    Push-Location $scriptRoot
    try {
        & docker build -f DockerfileHIP -t ubuntu-cycles-hip-build . | Out-Host
        if ($LASTEXITCODE -ne 0) {
            Write-Log "Docker build failed with error code $LASTEXITCODE."
            return $LASTEXITCODE
        }

        $dockerRunArgs = @("run")
        try {
            if ((-not [Console]::IsInputRedirected) -and (-not [Console]::IsOutputRedirected)) {
                $dockerRunArgs += "-it"
            }
        }
        catch {
        }
        $dockerRunArgs += @("-v", $dockerVolume, "ubuntu-cycles-hip-build")

        & docker @dockerRunArgs | Out-Host
        if ($LASTEXITCODE -ne 0) {
            Write-Log "Docker run failed with error code $LASTEXITCODE."
            return $LASTEXITCODE
        }

        Copy-KernelArtifacts
        return 0
    }
    finally {
        Pop-Location
    }
}

$overallSw = [System.Diagnostics.Stopwatch]::StartNew()
$exitCode = 1

try {
    Write-Log "Log file: $logPath"
    Write-Log "Script root: $scriptRoot"
    Write-Log "Build mode: $buildMode"
    Write-Log "Build config: $buildConfig"
    if ($isWrapperMode) {
        Write-Log "Wrapper mode: ccycles.dll/pdb only (CUDA/OptiX/HIP/oneAPI enabled with no kernel binaries, no Linux libraries, no Docker stage; version info still applied)."
    }
    if ($wrappersConfig) {
        Write-Log "Wrapper override config: $wrappersConfig"
    }
    Write-Log "Build dir: $buildDir"
    Write-Log "Install dir: $installDir"
    Write-Log "HIP build dir: $hipBuildDir"
    Write-Log "Rhino branch root: $rhinoBranchRoot"
    Write-Log "Rhino branch: $rhinoBranchName (major $rhinoMajorVersion, source $($branchInfo.Source))"
    Write-Log "Docker volume: $dockerVolume"
    Write-Log "SVN retries after first failure: $script:SvnRetryCount (fixed $script:SvnRetryDelaySeconds second delay)."
    Write-Log "Allowed cleanup paths: $($script:AllowedCleanupPaths -join ', ')"

    if ($guardErrors.Count -gt 0) {
        throw ($guardErrors -join " ")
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

    Invoke-TimedStage -Name "Clean Build Folders" -Action {
        Remove-DirectorySafe -Path $buildDir
        Remove-DirectorySafe -Path $installDir
        Remove-DirectorySafe -Path $hipBuildDir
    }

    Invoke-TimedStage -Name "Configure + Build ($buildMode)" -Action {
        $cmakeArgs = @(
            "-B", $buildDir,
            "-G", "Visual Studio 16 2019",
            "-A", "x64",
            "-DWITH_CYCLES_ALEMBIC=OFF",
            "-DWITH_CYCLES_USD=OFF",
            "-DWITH_CYCLES_HYDRA_RENDER_DELEGATE=OFF",
            "-DSYCL_ROOT_DIR=$dpcppRoot",
            "-DLEVEL_ZERO_ROOT_DIR=$levelZeroRoot",
            "-DMSVC_REDIST_DIR=$msvcRedistDir",
            "-DWINDOWS_KITS_DIR=$windowsKitsDir"
        )

        if ($isWrapperMode) {
            $cmakeArgs += @(
                "-DWITH_CYCLES_DEVICE_CUDA=ON",
                "-DWITH_CYCLES_DEVICE_OPTIX=ON",
                "-DWITH_CYCLES_CUDA_BINARIES=OFF",
                "-DOPTIX_ROOT_DIR=$optixRoot",
                "-DWITH_CYCLES_DEVICE_HIP=ON",
                "-DWITH_CYCLES_HIP_BINARIES=OFF",
                "-DWITH_CYCLES_DEVICE_ONEAPI=ON",
                "-DWITH_CYCLES_ONEAPI_BINARIES=OFF"
            )
        }
        else {
            $cmakeArgs += @(
                "-DWITH_CYCLES_CUDA_BINARIES=ON",
                "-DWITH_CYCLES_DEVICE_OPTIX=ON",
                "-DCYCLES_CUDA_BINARIES_ARCH=sm_37;sm_50;sm_52;sm_60;sm_61;sm_70;sm_75;sm_86;compute_75",
                "-DOPTIX_ROOT_DIR=$optixRoot",
                "-DWITH_CYCLES_DEVICE_ONEAPI=ON",
                "-DWITH_CYCLES_DEVICE_HIP=ON"
            )
        }

        & $cmakeExe @cmakeArgs | Out-Host
        if ($LASTEXITCODE -ne 0) {
            throw "CMake configure failed with code $LASTEXITCODE."
        }

        Push-Location $buildDir
        try {
            $buildTarget = if ($isWrapperMode) { "ccycles" } else { "install" }
            & $cmakeExe --build . --target $buildTarget --config $buildConfig | Out-Host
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
            # Staged in the install dir so versioninfo_changer.ps1 stamps it there.
            New-Item -ItemType Directory -Path $installDir -Force | Out-Null
            Promote-DebuggableWrappersToInstall -WrapperConfig $buildConfig
            Promote-CcyclesPdbToInstall -ConfigCandidates @($buildConfig)
            return
        }

        if ($wrappersConfig) {
            Push-Location $buildDir
            try {
                & $cmakeExe --build . --target ccycles --config $wrappersConfig | Out-Host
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

    Invoke-TimedStage -Name "Update Version Info" -Action {
        Push-Location ([System.IO.Path]::GetFullPath((Join-Path $scriptRoot "..")))
        try {
            & powershell -NoProfile -ExecutionPolicy Bypass -File ".\versioninfo_changer.ps1" -RhinoBranchName $rhinoBranchName | Out-Host
            if ($LASTEXITCODE -ne 0) {
                Write-Log "WARNING: versioninfo_changer.ps1 failed with code $LASTEXITCODE."
            }
        }
        finally {
            Pop-Location
        }
    }

    Invoke-TimedStage -Name "Copy Build Outputs" -Action {
        Assert-GpuBackendImports -Path (Join-Path $installDir "ccycles.dll")
        if ($isWrapperMode) {
            Copy-WrapperOnlyOutputs
        }
        else {
            Copy-AllOutputs
        }
    }

    Invoke-TimedStage -Name "Docker HIP Build" -Action {
        if ($isWrapperMode) {
            Write-Log "Skipping Docker HIP step in wrapper mode."
            return
        }

        if (Ensure-DockerReady) {
            $dockerExitCode = Run-DockerHipFlow
            if ($dockerExitCode -ne 0) {
                Write-Log "Docker step failed with code $dockerExitCode. Build outputs are already copied."
            }
        }
        else {
            Write-Log "Skipping Docker HIP step."
        }
    }

    $exitCode = 0
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    $exitCode = 1
}
finally {
    $overallSw.Stop()

    Write-Log ""
    Write-Log "=== Timing Summary ==="
    foreach ($entry in $script:StageTimings) {
        Write-Log ("{0}: {1:N1}s ({2})" -f $entry.Name, $entry.Seconds, $entry.Status)
    }
    Write-Log ("Total elapsed: {0:N1}s" -f $overallSw.Elapsed.TotalSeconds)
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
