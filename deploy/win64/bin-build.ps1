# Build the Tess Windows x64 compiler binaries into deploy/win64/output/bin.
#
# Two source trees are compiled and the outputs are kept as four sets:
#   1. rust -> tessrc: the Rust reference compiler and its companion tools,
#      built with cargo (tessrc.exe, tessrc-link.exe, tessrc-res.exe,
#      tessrc-objdump.exe).
#   2. tessrc -> tessc: the self-hosted tessc project compiled by the freshly
#      built Rust tessrc.exe (tessrcc.exe, tessrcc-link.exe, tessrcc-res.exe,
#      tessrcc-objdump.exe). The tessrcc prefix keeps this set apart from the
#      tessc-command build of the same sources.
#   3. tessrcc -> tessc: the self-hosted tessc project compiled again by the
#      tessrcc compiler built in set 2 (tessc.exe, tessc-link.exe,
#      tessc-res.exe, tessc-objdump.exe). The object is produced with
#      `tessrcc build --emit-obj --no-link` and linked by tessrc-link together
#      with a tessrc-res resource object and the runtime archive, because
#      `tessrcc build` has no --link-object and rejects --link-arg.
#   4. tessc -> tessct: the self-hosted tessc project compiled once more by
#      the self-hosted tessc toolchain built in set 3 (tessct.exe,
#      tessct-link.exe, tessct-res.exe, tessct-objdump.exe). The object is
#      produced with `tessc build --emit-obj --no-link`, the resource with
#      tessc-res and the link is done by tessc-link (TESS_LINK points at the
#      set 3 tessc-link.exe), replacing the former `--diag-digest` self-check.
#
# Output: deploy/win64/output/bin/*.exe (overwritten in place).
# The version is read from tessrc/Cargo.toml (single source of truth).
[CmdletBinding()]
param(
    # Cargo profile to build and consume (Release by default).
    [ValidateSet('Release', 'Debug')]
    [string]$Configuration = 'Release',

    # Output directory. Defaults to deploy/win64/output/bin.
    [string]$OutputDir,

    # Keep the intermediate work directory (deploy/win64/packages/bin-build).
    [switch]$KeepWork
)

$ErrorActionPreference = 'Stop'

function Stop-With([int]$Code, [string]$Message) {
    [Console]::Error.WriteLine($Message)
    exit $Code
}

function Assert-File([string]$Path, [string]$What) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Stop-With 2 "$What not found: $Path"
    }
}

# Per-step timing records (name, raw command, elapsed seconds).
$script:Timings = New-Object System.Collections.Generic.List[object]

# Quote an argument for display when it is empty or contains whitespace/quotes.
function Format-Arg([string]$Arg) {
    if ($Arg.Length -eq 0) { return '""' }
    if ($Arg -match '[\s"]') {
        return '"' + ($Arg -replace '"', '\"') + '"'
    }
    return $Arg
}

# Run one external tool invocation: print its raw command line, time it, and
# stop on a non-zero exit code. WorkingDirectory is restored afterwards.
function Invoke-Step {
    param(
        [string]$Name,
        [string]$Exe,
        [string[]]$Arguments,
        [string]$FailureMessage,
        [string]$WorkingDirectory
    )
    $rawArgs = @($Arguments | ForEach-Object { Format-Arg $_ })
    $raw = Format-Arg $Exe
    if ($rawArgs.Count -gt 0) {
        $raw = $raw + ' ' + ($rawArgs -join ' ')
    }
    Write-Host ("==> step: {0}" -f $Name)
    if ($WorkingDirectory) {
        Write-Host ("    cwd: {0}" -f $WorkingDirectory)
    }
    Write-Host ("    raw: {0}" -f $raw)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    if ($WorkingDirectory) {
        Push-Location -LiteralPath $WorkingDirectory
        try {
            & $Exe @Arguments
        } finally {
            Pop-Location
        }
    } else {
        & $Exe @Arguments
    }
    $code = $LASTEXITCODE
    $watch.Stop()
    $seconds = $watch.Elapsed.TotalSeconds
    $script:Timings.Add([PSCustomObject]@{
        Name = $Name
        Seconds = $seconds
        Raw = $raw
    })
    Write-Host ("    time: {0:N2}s (exit {1})" -f $seconds, $code)
    if ($code -ne 0) {
        Stop-With $code ($FailureMessage -f $code)
    }
}

function Write-TimingSummary {
    Write-Host '==> step timings'
    $sum = 0.0
    foreach ($item in $script:Timings) {
        $sum += $item.Seconds
        Write-Host ("  {0,-34} {1,8:N2}s" -f $item.Name, $item.Seconds)
    }
    Write-Host ("  {0,-34} {1,8:N2}s" -f 'TOTAL (steps)', $sum)
}

# Mirror tessc::extern_imports_from_program: collect top-level
# `extern ["library"] fn name(...)` declarations from the tessc module graph
# and turn them into tessrc-link --allow-import / --allow-import-from arguments.
# Symbols are reduced to the last `::` segment like lower::extern_symbol_name.
function Get-ExternImportArgs([string]$srcDir) {
    $seen = @{}
    $result = New-Object System.Collections.Generic.List[string]
    $pattern = '(?m)^[ \t]*(?:pub[ \t]+)?extern[ \t]+(?:"(?<lib>[^"]+)"[ \t]+)?fn[ \t]+(?<name>[A-Za-z_][A-Za-z0-9_:]*)'
    $files = Get-ChildItem -LiteralPath $srcDir -Filter '*.tess' -File | Sort-Object Name
    foreach ($file in $files) {
        $text = [IO.File]::ReadAllText($file.FullName)
        foreach ($m in [regex]::Matches($text, $pattern)) {
            $lib = $m.Groups['lib'].Value
            $name = $m.Groups['name'].Value
            $idx = $name.LastIndexOf('::')
            if ($idx -ge 0) { $name = $name.Substring($idx + 2) }
            $key = $lib + ':' + $name
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            if ($lib.Length -gt 0) {
                $result.Add('--allow-import-from')
                $result.Add($lib + ':' + $name)
            } else {
                $result.Add('--allow-import')
                $result.Add($name)
            }
        }
    }
    return $result.ToArray()
}

$here = $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $here)

if (-not [Environment]::Is64BitOperatingSystem) {
    Stop-With 2 'tess bin build supports Windows x64 only'
}
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64' -and $env:PROCESSOR_ARCHITEW6432 -ne 'AMD64') {
    Stop-With 2 ("tess bin build supports Windows x64 only (found {0})" -f $env:PROCESSOR_ARCHITECTURE)
}

$cargoToml = Join-Path $root 'tessrc/Cargo.toml'
Assert-File $cargoToml 'Cargo.toml'
$cargoText = [IO.File]::ReadAllText($cargoToml)
$versionMatch = [regex]::Match($cargoText, '(?m)^version\s*=\s*"([^"]+)"')
if (-not $versionMatch.Success) {
    Stop-With 2 "cannot find version in $cargoToml"
}
$version = $versionMatch.Groups[1].Value

if (-not $OutputDir) {
    $OutputDir = Join-Path $here 'output/bin'
}
$binDir = [IO.Path]::GetFullPath($OutputDir)
$packagesDir = Join-Path $here 'packages'
$workDir = Join-Path $packagesDir 'bin-build'

$runtimeDir = Join-Path $root 'runtime'
$runtimeArchive = Join-Path $runtimeDir 'prebuilt/x86_64-pc-windows-msvc/tessrt.lib'
Assert-File $runtimeArchive 'runtime archive'

$tesscDir = Join-Path $root 'tessc'
$tesscEntry = Join-Path $tesscDir 'src/90_main.tess'
$tesscRc = Join-Path $tesscDir 'resources/tess.rc'
$tessIcon = Join-Path $root 'design/icon/tess.ico'
Assert-File $tesscEntry 'tessc entry'
Assert-File $tesscRc 'resource script'
Assert-File $tessIcon 'icon'

$profileLower = $Configuration.ToLowerInvariant()
$targetDir = Join-Path $root ("tessrc/target/$profileLower")
$cargoProfileArgs = @()
if ($Configuration -eq 'Release') { $cargoProfileArgs = @('--release') }

$tessrcExe = Join-Path $targetDir 'tessrc.exe'
$tessLinkExe = Join-Path $targetDir 'tessrc-link.exe'
$tessResExe = Join-Path $targetDir 'tessrc-res.exe'
$tessObjdumpExe = Join-Path $targetDir 'tessrc-objdump.exe'

$cleanup = -not $KeepWork

if (Test-Path -LiteralPath $workDir) {
    Remove-Item -LiteralPath $workDir -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $workDir | Out-Null
New-Item -ItemType Directory -Force -Path $binDir | Out-Null

# Pin the runtime and built tools to this repository so no installed (possibly
# older) Tess environment variables leak into any of the builds below.
$env:TESS_RUNTIME_DIR = $runtimeDir
$env:TESS_RUNTIME_ARCHIVE = $runtimeArchive
$scriptWatch = [System.Diagnostics.Stopwatch]::StartNew()

try {
    # ----------------------------------------------------------------
    # Set 1: rust -> tessrc (cargo release build)
    # ----------------------------------------------------------------
    $cargo = Get-Command cargo -ErrorAction SilentlyContinue
    if ($null -eq $cargo) {
        Stop-With 2 'cargo not found on PATH'
    }

    Write-Host "==> building tessrc (cargo, $Configuration, tessrc $version)"
    $cargoArgs = @('build', '--manifest-path', $cargoToml, '--locked') + $cargoProfileArgs +
        @('--bin', 'tessrc', '--bin', 'tessrc-link', '--bin', 'tessrc-res', '--bin', 'tessrc-objdump')
    Invoke-Step -Name 'cargo build tessrc*' -Exe $cargo.Source -Arguments $cargoArgs `
        -FailureMessage 'cargo build failed (exit {0})'

    foreach ($bin in @($tessrcExe, $tessLinkExe, $tessResExe, $tessObjdumpExe)) {
        Assert-File $bin 'cargo build output'
        Copy-Item -LiteralPath $bin -Destination (Join-Path $binDir (Split-Path -Leaf $bin)) -Force
    }
    $env:TESS_LINK = Join-Path $binDir 'tessrc-link.exe'

    # ----------------------------------------------------------------
    # Set 2: tessrc -> tessc (the Rust tessrc compiles the tessc project)
    # ----------------------------------------------------------------
    Write-Host '==> building tessc project with tessrc (tessrcc*.exe)'
    $rccDir = Join-Path $workDir 'tessrcc'
    New-Item -ItemType Directory -Force -Path $rccDir | Out-Null
    $rccResObj = Join-Path $rccDir 'tessrcc-res.obj'
    # tessrc-res resolves the ICON path against the current directory, so run
    # from tessc/ where ../design/icon/tess.ico resolves.
    Invoke-Step -Name 'tessrcc resource (tessrc-res)' -Exe $tessResExe `
        -Arguments @('-o', $rccResObj, 'resources/tess.rc') `
        -WorkingDirectory $tesscDir -FailureMessage 'tessrc-res failed (exit {0})'
    Assert-File $rccResObj 'resource compilation output'

    $rccExe = Join-Path $rccDir 'tessrcc.exe'
    Invoke-Step -Name 'tessrcc.exe (tessrc build)' -Exe $tessrcExe `
        -Arguments @('build', '-o', $rccExe, '--link-object', $rccResObj, $tesscEntry) `
        -FailureMessage 'tessrc build of tessc failed (exit {0})'
    Assert-File $rccExe 'tessrc build output'

    foreach ($tool in @(
        @('tessrcc-objdump', 'src/91_objdump.tess'),
        @('tessrcc-link', 'src/92_link.tess'),
        @('tessrcc-res', 'src/93_res.tess')
    )) {
        $toolOut = Join-Path $rccDir ($tool[0] + '.exe')
        Invoke-Step -Name ($tool[0] + '.exe (tessrc build)') -Exe $tessrcExe `
            -Arguments @('build', '-o', $toolOut, (Join-Path $tesscDir $tool[1])) `
            -FailureMessage ("tessrc build of {0} failed (exit {{0}})" -f $tool[0])
        Assert-File $toolOut "tessrc build of $($tool[0])"
    }

    Write-Host '==> self-checking tessrcc (no diagnostics)'
    Invoke-Step -Name 'tessrcc self-check (--diag-digest)' -Exe $rccExe `
        -Arguments @('--diag-digest', $tesscEntry) `
        -FailureMessage 'tessrcc self-check failed (exit {0})'
    Write-Host 'self-check: no diagnostics'

    foreach ($name in @('tessrcc.exe', 'tessrcc-link.exe', 'tessrcc-res.exe', 'tessrcc-objdump.exe')) {
        Copy-Item -LiteralPath (Join-Path $rccDir $name) -Destination (Join-Path $binDir $name) -Force
    }

    # ----------------------------------------------------------------
    # Set 3: tessrcc -> tessc (the tessrcc compiler built in set 2
    # compiles the tessc project again). The object is linked by
    # tessrc-link with a tessrc-res resource object and the runtime
    # archive, because tessrcc build has no --link-object and
    # tessrcc-link crashes linking this program.
    # ----------------------------------------------------------------
    Write-Host '==> building tessc project with tessrcc (tessc*.exe)'
    $cDir = Join-Path $workDir 'tessc'
    New-Item -ItemType Directory -Force -Path $cDir | Out-Null
    $cResObj = Join-Path $cDir 'tessc-res.obj'
    Invoke-Step -Name 'tessc resource (tessrc-res)' -Exe $tessResExe `
        -Arguments @('-o', $cResObj, 'resources/tess.rc') `
        -WorkingDirectory $tesscDir -FailureMessage 'tessrc-res failed (exit {0})'
    Assert-File $cResObj 'resource compilation output'

    $cExe = Join-Path $cDir 'tessc.exe'
    Invoke-Step -Name 'tessc.exe (tessrcc build)' -Exe $rccExe `
        -Arguments @('build', '--emit-obj', '--no-link', '-o', $cExe, $tesscEntry) `
        -FailureMessage 'tessrcc build failed (exit {0})'
    $cObj = Join-Path $cDir 'tessc.obj'
    Assert-File $cObj 'tessrcc build object'

    $allowImportArgs = @(Get-ExternImportArgs (Join-Path $tesscDir 'src'))
    $linkArgs = @('-o', $cExe, '--target', 'x86_64-pc-windows-msvc') + $allowImportArgs +
        @($cObj, $cResObj, $runtimeArchive)
    Invoke-Step -Name 'tessc.exe link (tessrc-link)' -Exe $tessLinkExe `
        -Arguments $linkArgs -FailureMessage 'tessrc-link failed (exit {0})'
    if (Test-Path -LiteralPath $cObj -PathType Leaf) {
        Remove-Item -LiteralPath $cObj -Force
    }
    Assert-File $cExe 'tessc link output'

    foreach ($tool in @(
        @('tessc-objdump', 'src/91_objdump.tess'),
        @('tessc-link', 'src/92_link.tess'),
        @('tessc-res', 'src/93_res.tess')
    )) {
        $toolOut = Join-Path $cDir ($tool[0] + '.exe')
        Invoke-Step -Name ($tool[0] + '.exe (tessc build)') -Exe $cExe `
            -Arguments @('build', '-o', $toolOut, (Join-Path $tesscDir $tool[1])) `
            -FailureMessage ("tessc build of {0} failed (exit {{0}})" -f $tool[0])
        Assert-File $toolOut "tessc build of $($tool[0])"
    }

    foreach ($name in @('tessc.exe', 'tessc-link.exe', 'tessc-res.exe', 'tessc-objdump.exe')) {
        Copy-Item -LiteralPath (Join-Path $cDir $name) -Destination (Join-Path $binDir $name) -Force
    }

    # ----------------------------------------------------------------
    # Set 4: tessc -> tessct (the tessc toolchain built in set 3
    # compiles the tessc project once more). Same two-stage flow as set 3,
    # but the resource compiler and the linker are the set 3 tessc tools.
    # ----------------------------------------------------------------
    Write-Host '==> building tessc project with tessc (tessct*.exe)'
    $cResExe = Join-Path $cDir 'tessc-res.exe'
    $cLinkExe = Join-Path $cDir 'tessc-link.exe'
    Assert-File $cResExe 'tessc resource tool'
    Assert-File $cLinkExe 'tessc linker'
    $env:TESS_LINK = $cLinkExe

    $tDir = Join-Path $workDir 'tessct'
    New-Item -ItemType Directory -Force -Path $tDir | Out-Null
    $tResObj = Join-Path $tDir 'tessct-res.obj'
    Invoke-Step -Name 'tessct resource (tessc-res)' -Exe $cResExe `
        -Arguments @('-o', $tResObj, 'resources/tess.rc') `
        -WorkingDirectory $tesscDir -FailureMessage 'tessc-res failed (exit {0})'
    Assert-File $tResObj 'resource compilation output'

    $tExe = Join-Path $tDir 'tessct.exe'
    Invoke-Step -Name 'tessct.exe (tessc build)' -Exe $cExe `
        -Arguments @('build', '--emit-obj', '--no-link', '-o', $tExe, $tesscEntry) `
        -FailureMessage 'tessc build failed (exit {0})'
    $tObj = Join-Path $tDir 'tessct.obj'
    Assert-File $tObj 'tessc build object'

    $tLinkArgs = @('-o', $tExe, '--target', 'x86_64-pc-windows-msvc') + $allowImportArgs +
        @($tObj, $tResObj, $runtimeArchive)
    Invoke-Step -Name 'tessct.exe link (tessc-link)' -Exe $cLinkExe `
        -Arguments $tLinkArgs -FailureMessage 'tessc-link failed (exit {0})'
    if (Test-Path -LiteralPath $tObj -PathType Leaf) {
        Remove-Item -LiteralPath $tObj -Force
    }
    Assert-File $tExe 'tessct link output'

    foreach ($tool in @(
        @('tessct-objdump', 'src/91_objdump.tess'),
        @('tessct-link', 'src/92_link.tess'),
        @('tessct-res', 'src/93_res.tess')
    )) {
        $toolOut = Join-Path $tDir ($tool[0] + '.exe')
        Invoke-Step -Name ($tool[0] + '.exe (tessc build)') -Exe $cExe `
            -Arguments @('build', '-o', $toolOut, (Join-Path $tesscDir $tool[1])) `
            -FailureMessage ("tessc build of {0} failed (exit {{0}})" -f $tool[0])
        Assert-File $toolOut "tessc build of $($tool[0])"
    }

    foreach ($name in @('tessct.exe', 'tessct-link.exe', 'tessct-res.exe', 'tessct-objdump.exe')) {
        Copy-Item -LiteralPath (Join-Path $tDir $name) -Destination (Join-Path $binDir $name) -Force
    }

    # ----------------------------------------------------------------
    # Final verification
    # ----------------------------------------------------------------
    $scriptWatch.Stop()
    Write-TimingSummary
    Write-Host ("==> total wall time: {0:N2}s" -f $scriptWatch.Elapsed.TotalSeconds)

    $expected = @(
        'tessrc.exe', 'tessrc-link.exe', 'tessrc-res.exe', 'tessrc-objdump.exe',
        'tessrcc.exe', 'tessrcc-link.exe', 'tessrcc-res.exe', 'tessrcc-objdump.exe',
        'tessc.exe', 'tessc-link.exe', 'tessc-res.exe', 'tessc-objdump.exe',
        'tessct.exe', 'tessct-link.exe', 'tessct-res.exe', 'tessct-objdump.exe'
    )
    foreach ($name in $expected) {
        Assert-File (Join-Path $binDir $name) 'build artifact'
    }

    Write-Host "==> built $($expected.Count) binaries in $binDir"
    foreach ($name in $expected) {
        $item = Get-Item -LiteralPath (Join-Path $binDir $name)
        Write-Host ("  {0} ({1} bytes)" -f $name, $item.Length)
    }
} finally {
    if ($cleanup -and (Test-Path -LiteralPath $workDir)) {
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
        if ((Test-Path -LiteralPath $packagesDir) -and ((Get-ChildItem -LiteralPath $packagesDir -Force | Measure-Object).Count -eq 0)) {
            Remove-Item -LiteralPath $packagesDir -Force -ErrorAction SilentlyContinue
        }
    }
}
