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
    & $cargo.Source @cargoArgs
    if ($LASTEXITCODE -ne 0) {
        Stop-With $LASTEXITCODE "cargo build failed (exit $LASTEXITCODE)"
    }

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
    Push-Location -LiteralPath $tesscDir
    try {
        # tessrc-res resolves the ICON path against the current directory, so run
        # from tessc/ where ../design/icon/tess.ico resolves.
        & $tessResExe -o $rccResObj 'resources/tess.rc'
        if ($LASTEXITCODE -ne 0) {
            Stop-With $LASTEXITCODE "tessrc-res failed (exit $LASTEXITCODE)"
        }
    } finally {
        Pop-Location
    }
    Assert-File $rccResObj 'resource compilation output'

    $rccExe = Join-Path $rccDir 'tessrcc.exe'
    & $tessrcExe build -o $rccExe --link-object $rccResObj $tesscEntry
    if ($LASTEXITCODE -ne 0) {
        Stop-With $LASTEXITCODE "tessrc build of tessc failed (exit $LASTEXITCODE)"
    }
    Assert-File $rccExe 'tessrc build output'

    foreach ($tool in @(
        @('tessrcc-objdump', 'src/91_objdump.tess'),
        @('tessrcc-link', 'src/92_link.tess'),
        @('tessrcc-res', 'src/93_res.tess')
    )) {
        $toolOut = Join-Path $rccDir ($tool[0] + '.exe')
        & $tessrcExe build -o $toolOut (Join-Path $tesscDir $tool[1])
        if ($LASTEXITCODE -ne 0) {
            Stop-With $LASTEXITCODE "tessrc build of $($tool[0]) failed (exit $LASTEXITCODE)"
        }
        Assert-File $toolOut "tessrc build of $($tool[0])"
    }

    Write-Host '==> self-checking tessrcc (no diagnostics)'
    & $rccExe --diag-digest $tesscEntry
    if ($LASTEXITCODE -ne 0) {
        Stop-With 2 "tessrcc self-check failed (exit $LASTEXITCODE)"
    }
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
    Push-Location -LiteralPath $tesscDir
    try {
        & $tessResExe -o $cResObj 'resources/tess.rc'
        if ($LASTEXITCODE -ne 0) {
            Stop-With $LASTEXITCODE "tessrc-res failed (exit $LASTEXITCODE)"
        }
    } finally {
        Pop-Location
    }
    Assert-File $cResObj 'resource compilation output'

    $cExe = Join-Path $cDir 'tessc.exe'
    & $rccExe build --emit-obj --no-link -o $cExe $tesscEntry
    if ($LASTEXITCODE -ne 0) {
        Stop-With $LASTEXITCODE "tessrcc build failed (exit $LASTEXITCODE)"
    }
    $cObj = Join-Path $cDir 'tessc.obj'
    Assert-File $cObj 'tessrcc build object'

    $allowImportArgs = @(Get-ExternImportArgs (Join-Path $tesscDir 'src'))
    $linkArgs = @('-o', $cExe, '--target', 'x86_64-pc-windows-msvc') + $allowImportArgs +
        @($cObj, $cResObj, $runtimeArchive)
    & $tessLinkExe @linkArgs
    if ($LASTEXITCODE -ne 0) {
        Stop-With $LASTEXITCODE "tessrc-link failed (exit $LASTEXITCODE)"
    }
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
        & $cExe build -o $toolOut (Join-Path $tesscDir $tool[1])
        if ($LASTEXITCODE -ne 0) {
            Stop-With $LASTEXITCODE "tessc build of $($tool[0]) failed (exit $LASTEXITCODE)"
        }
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
    Push-Location -LiteralPath $tesscDir
    try {
        & $cResExe -o $tResObj 'resources/tess.rc'
        if ($LASTEXITCODE -ne 0) {
            Stop-With $LASTEXITCODE "tessc-res failed (exit $LASTEXITCODE)"
        }
    } finally {
        Pop-Location
    }
    Assert-File $tResObj 'resource compilation output'

    $tExe = Join-Path $tDir 'tessct.exe'
    & $cExe build --emit-obj --no-link -o $tExe $tesscEntry
    if ($LASTEXITCODE -ne 0) {
        Stop-With $LASTEXITCODE "tessc build failed (exit $LASTEXITCODE)"
    }
    $tObj = Join-Path $tDir 'tessct.obj'
    Assert-File $tObj 'tessc build object'

    $tLinkArgs = @('-o', $tExe, '--target', 'x86_64-pc-windows-msvc') + $allowImportArgs +
        @($tObj, $tResObj, $runtimeArchive)
    & $cLinkExe @tLinkArgs
    if ($LASTEXITCODE -ne 0) {
        Stop-With $LASTEXITCODE "tessc-link failed (exit $LASTEXITCODE)"
    }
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
        & $cExe build -o $toolOut (Join-Path $tesscDir $tool[1])
        if ($LASTEXITCODE -ne 0) {
            Stop-With $LASTEXITCODE "tessc build of $($tool[0]) failed (exit $LASTEXITCODE)"
        }
        Assert-File $toolOut "tessc build of $($tool[0])"
    }

    foreach ($name in @('tessct.exe', 'tessct-link.exe', 'tessct-res.exe', 'tessct-objdump.exe')) {
        Copy-Item -LiteralPath (Join-Path $tDir $name) -Destination (Join-Path $binDir $name) -Force
    }

    # ----------------------------------------------------------------
    # Final verification
    # ----------------------------------------------------------------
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
