# Per-user Windows x64/ARM64 upgradeable installation of Pi (managed install,
# supports `pi update`) and Oh My Pi (official signed binary, supports `omp update`).
# No administrator account is required. PowerShell 5.1 or newer.
[CmdletBinding()]
param(
    [string]$BinDir = (Join-Path $HOME '.local\bin'),
    [string]$DataDir = (Join-Path $HOME '.local\share\pi-omp-setup'),
    [string]$PiDir = (Join-Path $HOME '.pi\agent'),
    [string]$OmpDir = (Join-Path $HOME '.omp\agent'),
    [switch]$ConfigureOnly,
    [switch]$Update,
    [switch]$SkipProbe,
    [switch]$Plan,
    [switch]$LoadFunctionsOnly
)
$ErrorActionPreference = 'Stop'
$SetupVersion = 'v0.4.1'
$PiPackage = '@earendil-works/pi-coding-agent'
$PiInstallerApiBase = if ($env:PI_INSTALLER_API_BASE) { $env:PI_INSTALLER_API_BASE.TrimEnd('/') } else { 'https://pi.dev/api/installer/releases' }
$OmpInstallUrl = if ($env:OMP_INSTALL_URL) { $env:OMP_INSTALL_URL } else { 'https://omp.sh/install.ps1' }
$NodeDistBase = if ($env:NODE_DIST_BASE) { $env:NODE_DIST_BASE.TrimEnd('/') } else { 'https://nodejs.org/dist/latest-v22.x' }

function Invoke-Native {
    param([Parameter(Mandatory = $true)][scriptblock]$Command)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $Command } finally { $ErrorActionPreference = $prev }
}
function Get-SetupArchitecture {
    # PROCESSOR_ARCHITEW6432 identifies the host when running an emulated shell.
    $native = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    switch ($native) { 'AMD64' { return 'x64' } 'ARM64' { return 'arm64' } default { throw "Unsupported Windows architecture: $native" } }
}
function Test-NodeVersionGe2219([string]$VersionText) {
    if (-not $VersionText) { return $false }
    $clean = $VersionText.Trim().TrimStart('v')
    if ($clean -notmatch '^(\d+)\.(\d+)(?:\.(\d+))?') { return $false }
    $major = [int]$Matches[1]
    $minor = [int]$Matches[2]
    return ($major -gt 22) -or ($major -eq 22 -and $minor -ge 19)
}
function Get-Download([string]$Url, [string]$Path) {
    Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $Path
}
function Assert-Checksum([string]$Path, [string]$Manifest, [string]$Name) {
    $matches = @(Get-Content -LiteralPath $Manifest | Where-Object { $_ -match ('^[a-fA-F0-9]{64}\s+\*?' + [regex]::Escape($Name) + '$') })
    if ($matches.Count -ne 1) { throw "Missing/invalid checksum: $Name" }
    $expected = ($matches[0] -split '\s+')[0]
    if ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ne $expected) { throw "Checksum mismatch: $Name" }
}
function Write-Utf8NoBom([string]$Path, [string]$Content) {
    $tmp = "$Path.tmp.$PID"
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [IO.File]::WriteAllText($tmp, $Content, $utf8)
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}
function Add-UserPath([string]$Directory, [switch]$Prepend) {
    $current = [string][Environment]::GetEnvironmentVariable('Path', 'User')
    $parts = @($current -split ';' | Where-Object { $_ })
    if ($parts -notcontains $Directory) {
        $next = if ($Prepend) { @($Directory) + $parts } else { $parts + @($Directory) }
        [Environment]::SetEnvironmentVariable('Path', ($next -join ';'), 'User')
    }
    if (@($env:Path -split ';') -notcontains $Directory) { $env:Path = "$Directory;$env:Path" }
}
function Assert-Exit([string]$Name) { if ($LASTEXITCODE -ne 0) { throw "$Name exited with code $LASTEXITCODE" } }
function Find-Bash {
    $candidates = @((Join-Path $DataDir 'git\bin\bash.exe'))
    if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles 'Git\bin\bash.exe') }
    if (${env:ProgramFiles(x86)}) { $candidates += (Join-Path ${env:ProgramFiles(x86)} 'Git\bin\bash.exe') }
    $git = Get-Command git.exe -ErrorAction SilentlyContinue
    if ($git) { $candidates += (Join-Path (Split-Path (Split-Path $git.Source)) 'bin\bash.exe') }
    return $candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -First 1
}
function Install-Bash([string]$Arch, [string]$Scratch) {
    $bashPath = Find-Bash
    if (-not $bashPath) {
        Write-Host 'Installing portable Git for Windows to supply Bash required by Pi.'
        $flavor = if ($Arch -eq 'arm64') { 'arm64' } else { '64-bit' }
        $expected = if ($Arch -eq 'arm64') { '49d1dd3158017fa9805d07268433dbab7021b2ec1c1cc3fbabaf8b8255764dd0' } else { '5aa8a20f6e9abb2c755f0e73c91c687701a46b309ad84a0ca6509380fa4ae290' }
        $archive = Join-Path $Scratch 'portable-git.exe'
        Get-Download "https://github.com/git-for-windows/git/releases/download/v2.55.0.windows.5/PortableGit-2.55.0.5-$flavor.7z.exe" $archive
        if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ne $expected) { throw 'Portable Git checksum mismatch' }
        $gitDir = Join-Path $DataDir 'git'
        $process = Start-Process -FilePath $archive -ArgumentList @('-y', ('-o"' + $gitDir + '"')) -Wait -PassThru
        if ($process.ExitCode -ne 0) { throw "Portable Git extraction failed: $($process.ExitCode)" }
        $bashPath = Join-Path $gitDir 'bin\bash.exe'
        if (-not (Test-Path -LiteralPath $bashPath)) { throw 'Portable Git did not provide Bash' }
        Add-UserPath (Join-Path $gitDir 'cmd')
    }
    # The WSL stub in System32 precedes user PATH entries, so the path is
    # also written to each client's shellPath setting by the configure step.
    Add-UserPath (Split-Path $bashPath)
    return $bashPath
}
function Ensure-NodeForPi([string]$Arch, [string]$Scratch) {
    $standaloneDir = Join-Path $env:LOCALAPPDATA 'pi-node\current'
    $standaloneNode = Join-Path $standaloneDir 'node.exe'
    $standaloneNpm = Join-Path $standaloneDir 'npm.cmd'
    if ((Test-Path -LiteralPath $standaloneNode -PathType Leaf) -and (Test-Path -LiteralPath $standaloneNpm -PathType Leaf)) {
        $ver = Invoke-Native { & $standaloneNode -v 2>$null }
        if (Test-NodeVersionGe2219 ("$ver")) {
            if (@($env:Path -split ';') -notcontains $standaloneDir) { $env:Path = "$standaloneDir;$env:Path" }
            return @{ Node = $standaloneNode; Npm = $standaloneNpm; Standalone = $true }
        }
    }
    $nodeCmd = Get-Command node.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    $npmCmd = Get-Command npm.cmd -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($nodeCmd -and $npmCmd) {
        $ver = Invoke-Native { & $nodeCmd.Source -v 2>$null }
        if (Test-NodeVersionGe2219 ("$ver")) {
            return @{ Node = $nodeCmd.Source; Npm = $npmCmd.Source; Standalone = $false }
        }
    }
    Write-Host "Installing standalone Node.js 22 for Pi's managed install (no admin required)..."
    $shasums = Join-Path $Scratch 'node-SHASUMS256.txt'
    Get-Download "$NodeDistBase/SHASUMS256.txt" $shasums
    $nodeFile = Get-Content -LiteralPath $shasums | ForEach-Object {
        if ($_ -match "\s+(node-v.+-win-$Arch\.zip)$") { $Matches[1] }
    } | Select-Object -First 1
    if (-not $nodeFile) { throw "No standalone Node.js archive found for win-$Arch." }
    $zipPath = Join-Path $Scratch $nodeFile
    Get-Download "$NodeDistBase/$nodeFile" $zipPath
    Assert-Checksum $zipPath $shasums $nodeFile
    $nodeExtract = Join-Path $Scratch 'node-extract'
    New-Item -ItemType Directory -Path $nodeExtract -Force | Out-Null
    $systemTar = Join-Path $env:SystemRoot 'System32\tar.exe'
    if (Test-Path -LiteralPath $systemTar -PathType Leaf) {
        Invoke-Native { & $systemTar -xf $zipPath -C $nodeExtract }
        Assert-Exit 'Node.js extraction'
    } else {
        Expand-Archive -LiteralPath $zipPath -DestinationPath $nodeExtract -Force
    }
    $extracted = Join-Path $nodeExtract ($nodeFile -replace '\.zip$', '')
    $nodeBase = Join-Path $env:LOCALAPPDATA 'pi-node'
    New-Item -ItemType Directory -Path $nodeBase -Force | Out-Null
    if (Test-Path -LiteralPath $standaloneDir) { Remove-Item -LiteralPath $standaloneDir -Recurse -Force }
    Move-Item -LiteralPath $extracted -Destination $standaloneDir -Force
    if (-not (Test-Path -LiteralPath $standaloneNode -PathType Leaf)) { throw 'Standalone Node.js extraction missing node.exe' }
    Add-UserPath $standaloneDir -Prepend
    return @{ Node = $standaloneNode; Npm = $standaloneNpm; Standalone = $true }
}
function Remove-ManagedFile([string]$Path, [string]$Marker) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item -or $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
    $first = Get-Content -LiteralPath $Path -TotalCount 1
    # A prefix matches the full managed header, including DCG's longer generated line.
    if ($first -clike ($Marker + '*')) { Remove-Item -LiteralPath $Path -Force; Write-Host "Removed $Path" }
    else { Write-Warning "Left custom file in place: $Path" }
}
# Remove files left by earlier installers (standalone Pi binary, private Node, DCG, bang-guard).
# Session data and managed Pi releases under PiDir\install are never deleted.
function Remove-LegacyInstall([string]$AgentDir) {
    foreach ($name in 'omp.exe','dcg.exe','pi.cmd','pi.exe') {
        $path = Join-Path $BinDir $name
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force; Write-Host "Removed $path" }
    }
    $legacyPi = Join-Path $DataDir 'pi'
    if (Test-Path -LiteralPath $legacyPi) { Remove-Item -LiteralPath $legacyPi -Recurse -Force; Write-Host "Removed $legacyPi" }
    Get-ChildItem -LiteralPath $DataDir -Directory -Filter 'pi-v*' -ErrorAction SilentlyContinue | ForEach-Object {
        Remove-Item -LiteralPath $_.FullName -Recurse -Force; Write-Host "Removed $($_.FullName)"
    }
    foreach ($name in 'node','npm') {
        $path = Join-Path $DataDir $name
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force; Write-Host "Removed $path" }
    }
    Remove-ManagedFile (Join-Path $PiDir 'extensions\dcg-pi.ts') '// pi-omp-setup: managed dcg extension'
    Remove-ManagedFile (Join-Path $AgentDir 'extensions\dcg-guard.ts') '// dcg-omp-extension:'
    Remove-ManagedFile (Join-Path $PiDir 'extensions\bang-guard.ts') '// bang-guard: managed extension'
    Remove-ManagedFile (Join-Path $AgentDir 'extensions\bang-guard.ts') '// bang-guard: managed extension'
}
function Remove-BlockedPiPowerShellShim([string]$PiBinDir) {
    $policy = Get-ExecutionPolicy
    if ($policy -notin @('Restricted', 'AllSigned')) { return }
    $cmdShim = Join-Path $PiBinDir 'pi.cmd'
    $psShim = Join-Path $PiBinDir 'pi.ps1'
    if ((Test-Path -LiteralPath $cmdShim -PathType Leaf) -and (Test-Path -LiteralPath $psShim -PathType Leaf)) {
        Remove-Item -LiteralPath $psShim -Force
    }
}
function Write-PiManagedLaunchers([string]$ManagedAgentDir, [bool]$UseStandaloneNode) {
    $managedBinDir = Join-Path $ManagedAgentDir 'bin'
    New-Item -ItemType Directory -Path $managedBinDir -Force | Out-Null

    $launcherJs = @'
const fs = require("node:fs");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const packageName = __PI_PACKAGE__;
const commandName = "pi";
const agentDir = path.dirname(__dirname);
const installRoot = path.join(agentDir, "install");
const currentFile = path.join(installRoot, "current-version");
const currentVersion = fs.readFileSync(currentFile, "utf8").trim();
if (!currentVersion || currentVersion === "." || currentVersion === ".." || !/^[0-9A-Za-z._+-]+$/.test(currentVersion)) {
	throw new Error(`Managed Pi version file is invalid: ${currentFile}`);
}

const releaseDir = path.join(installRoot, "releases", currentVersion);
const packageDir = path.join(releaseDir, "node_modules", ...packageName.split("/"));
const packageJson = JSON.parse(fs.readFileSync(path.join(packageDir, "package.json"), "utf8"));
const binPath = typeof packageJson.bin === "string" ? packageJson.bin : packageJson.bin?.[commandName];
if (!binPath) {
	throw new Error(`${packageName} does not declare a ${commandName} bin`);
}
const cliPath = path.resolve(packageDir, binPath);
const cliRelative = path.relative(packageDir, cliPath);
if (cliRelative.startsWith("..") || path.isAbsolute(cliRelative) || !fs.statSync(cliPath).isFile()) {
	throw new Error(`Managed Pi executable is invalid: ${cliPath}`);
}

const nodeDir = path.dirname(process.execPath);
const pathKey = Object.keys(process.env).find((k) => k.toLowerCase() === "path") ?? "PATH";
const currentPath = process.env[pathKey] ?? "";
const env = {
	...process.env,
	[pathKey]: [nodeDir, currentPath].filter(Boolean).join(path.delimiter),
	PI_MANAGED_INSTALL_ROOT: installRoot,
};

const result = spawnSync(process.execPath, [cliPath, ...process.argv.slice(2)], {
	stdio: "inherit",
	env,
});
if (result.error) throw result.error;
process.exit(result.status ?? 1);
'@
    $launcherJs = $launcherJs.Replace('__PI_PACKAGE__', ($PiPackage | ConvertTo-Json -Compress))

    $shellNodeSetup = 'node=node'
    $cmdNodeSetup = 'SET "node=node"'
    $psNodeSetup = '$node="node"'
    if ($UseStandaloneNode) {
        $standalonePosix = (Join-Path $env:LOCALAPPDATA 'pi-node\current\node.exe').Replace('\', '/').Replace("'", "'\''")
        $shellNodeSetup = "node='$standalonePosix'`nif [ ! -f `"`$node`" ]; then`n  node=node`nfi"
        $cmdNodeSetup = "SET `"node=node`"`r`nIF EXIST `"%LOCALAPPDATA%\pi-node\current\node.exe`" SET `"node=%LOCALAPPDATA%\pi-node\current\node.exe`""
        $psNodeSetup = "`$node=`"node`"`r`n`$standaloneNode=Join-Path `$env:LOCALAPPDATA `"pi-node/current/node.exe`"`r`nif (Test-Path `$standaloneNode -PathType Leaf) {`r`n  `$node=`$standaloneNode`r`n}"
    }

    $shellLauncher = @'
#!/bin/sh
basedir=$(dirname "$(echo "$0" | sed -e 's,\\,/,g')")
__PI_NODE_SETUP__
trap 'status=$?
if [ "$status" -eq 127 ]; then
  printf "%s\n" "Pi could not find Node.js. Install Node.js 22.19.0 or newer, or rerun the installer at https://pi.dev." >&2
fi
exit "$status"' 0
exec "$node" "$basedir/pi-launcher.js" "$@"
'@
    $shellLauncher = $shellLauncher.Replace('__PI_NODE_SETUP__', $shellNodeSetup)

    $cmdLauncher = @'
@ECHO off
SETLOCAL
__PI_NODE_SETUP__
"%node%" "%~dp0pi-launcher.js" %*
SET "pi_exit_code=%ERRORLEVEL%"
IF "%pi_exit_code%"=="9009" (
  IF "%node%"=="node" (
    "%SystemRoot%\System32\where.exe" /Q node
    IF ERRORLEVEL 1 GOTO node_missing
  ) ELSE IF NOT EXIST "%node%" GOTO node_missing
)
EXIT /B %pi_exit_code%
:node_missing
ECHO Pi could not find Node.js. Install Node.js 22.19.0 or newer, or rerun the installer at https://pi.dev. 1>&2
EXIT /B %pi_exit_code%
'@
    $cmdLauncher = $cmdLauncher.Replace('__PI_NODE_SETUP__', $cmdNodeSetup)

    $psLauncher = @'
#!/usr/bin/env pwsh
$basedir=Split-Path $MyInvocation.MyCommand.Definition -Parent
$launcher=Join-Path $basedir "pi-launcher.js"
__PI_NODE_SETUP__
try {
  if ($MyInvocation.ExpectingInput) {
    $input | & $node $launcher $args
  } else {
    & $node $launcher $args
  }
} catch [System.Management.Automation.CommandNotFoundException] {
  [Console]::Error.WriteLine("Pi could not find Node.js. Install Node.js 22.19.0 or newer, or rerun the installer at https://pi.dev.")
  exit 127
}
exit $LASTEXITCODE
'@
    $psLauncher = $psLauncher.Replace('__PI_NODE_SETUP__', $psNodeSetup)

    Write-Utf8NoBom (Join-Path $managedBinDir 'pi-launcher.js') ($launcherJs + "`r`n")
    Write-Utf8NoBom (Join-Path $managedBinDir 'pi') ($shellLauncher + "`n")
    Write-Utf8NoBom (Join-Path $managedBinDir 'pi.cmd') ($cmdLauncher + "`r`n")
    Write-Utf8NoBom (Join-Path $managedBinDir 'pi.ps1') ($psLauncher + "`r`n")
    Remove-BlockedPiPowerShellShim $managedBinDir
}
function Test-ManagedPiArtifacts([string]$NodeExe, [string]$PkgPath, [string]$LockPath, [string]$Version) {
    $validator = @'
const fs = require("node:fs");
const [, , pkgPath, lockPath, piPackage, version] = process.argv;
const pkg = JSON.parse(fs.readFileSync(pkgPath, "utf8"));
const lock = JSON.parse(fs.readFileSync(lockPath, "utf8"));
const root = lock.packages?.[""];
const entry = lock.packages?.[`node_modules/${piPackage}`];
if (pkg.version !== version || pkg.dependencies?.[piPackage] !== version) {
  throw new Error(`managed installer package.json must describe ${piPackage}@${version}`);
}
if (lock.lockfileVersion !== 3) {
  throw new Error("managed installer package-lock.json must use lockfileVersion 3");
}
if (lock.version !== version || root?.version !== version || root?.dependencies?.[piPackage] !== version) {
  throw new Error(`managed installer package-lock.json root must describe ${piPackage}@${version}`);
}
if (entry?.version !== version) {
  throw new Error(`managed installer package-lock.json does not include ${piPackage}@${version}`);
}
'@
    Invoke-Native { $validator | & $NodeExe - $PkgPath $LockPath $PiPackage $Version }
    Assert-Exit 'Managed Pi lockfile validation'
}
function Install-PiManaged([string]$Arch, [string]$Scratch) {
    $nodeInfo = Ensure-NodeForPi $Arch $Scratch
    $managedRoot = Join-Path $PiDir 'install'
    $stagingRoot = Join-Path $managedRoot 'staging'
    $releasesRoot = Join-Path $managedRoot 'releases'
    $managedBinDir = Join-Path $PiDir 'bin'
    New-Item -ItemType Directory -Path $stagingRoot, $releasesRoot, $managedBinDir -Force | Out-Null

    $stageDir = Join-Path $stagingRoot ("install-$PID-" + [DateTime]::UtcNow.Ticks)
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
    try {
        Write-Host 'Downloading Pi managed release metadata...'
        $metaPath = Join-Path $stageDir 'metadata.json'
        Get-Download "$PiInstallerApiBase/latest" $metaPath
        $meta = Get-Content -Raw -LiteralPath $metaPath | ConvertFrom-Json
        $version = [string]$meta.version
        if ($version -cnotmatch '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$') {
            throw "Invalid managed Pi release version: $version"
        }
        Write-Host "Installing Pi $version (managed, upgradeable via ``pi update``)..."
        $pkgPath = Join-Path $stageDir 'package.json'
        $lockPath = Join-Path $stageDir 'package-lock.json'
        Get-Download "$PiInstallerApiBase/$version/package.json" $pkgPath
        Get-Download "$PiInstallerApiBase/$version/package-lock.json" $lockPath
        Test-ManagedPiArtifacts $nodeInfo.Node $pkgPath $lockPath $version

        Push-Location $stageDir
        try {
            Invoke-Native { & $nodeInfo.Npm ci --ignore-scripts --min-release-age=0 --omit=dev --include=optional --no-fund --no-audit --loglevel=error --progress=false }
            Assert-Exit 'npm ci (managed Pi)'
        } finally { Pop-Location }

        $stagedBin = Join-Path $stageDir 'node_modules\.bin\pi.cmd'
        if (-not (Test-Path -LiteralPath $stagedBin -PathType Leaf)) { throw 'Managed Pi executable was not created by npm ci.' }
        $reported = (Invoke-Native { & $stagedBin --version })
        Assert-Exit 'Managed Pi smoke test'
        if (("$reported").Trim() -ne $version) { throw "Managed Pi smoke test returned $reported; expected $version." }

        $releaseDir = Join-Path $releasesRoot $version
        if (Test-Path -LiteralPath $releaseDir -PathType Container) {
            Remove-Item -LiteralPath $stageDir -Recurse -Force
        } else {
            Move-Item -LiteralPath $stageDir -Destination $releaseDir
        }

        $marker = [ordered]@{
            kind = 'pi-managed-install'
            schemaVersion = 1
            layout = 'releases-v1'
            entrypoint = [ordered]@{
                type = 'script'
                path = Join-Path $managedBinDir 'pi.cmd'
            }
        }
        Write-Utf8NoBom (Join-Path $managedRoot 'managed-install.json') (($marker | ConvertTo-Json -Depth 5) + "`r`n")
        Write-PiManagedLaunchers $PiDir ([bool]$nodeInfo.Standalone)
        Write-Utf8NoBom (Join-Path $managedRoot 'current-version') "$version`r`n"

        # Prune older unused managed releases.
        Get-ChildItem -LiteralPath $releasesRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne $version } | ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }

        # Remove legacy standalone Pi shims from BinDir/DataDir so PiDir\bin wins on PATH.
        foreach ($legacy in @((Join-Path $BinDir 'pi.cmd'), (Join-Path $BinDir 'pi.exe'))) {
            if (Test-Path -LiteralPath $legacy) { Remove-Item -LiteralPath $legacy -Force }
        }
        $legacyDir = Join-Path $DataDir 'pi'
        if (Test-Path -LiteralPath $legacyDir) { Remove-Item -LiteralPath $legacyDir -Recurse -Force }

        Add-UserPath $managedBinDir -Prepend
    } finally {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
function Install-OmpOfficial([string]$Scratch) {
    Write-Host 'Installing Oh My Pi (official signed binary, upgradeable via `omp update`)...'
    $ompInstaller = Join-Path $Scratch 'omp-install.ps1'
    Get-Download $OmpInstallUrl $ompInstaller
    $prevInstallDir = $env:PI_INSTALL_DIR
    try {
        $env:PI_INSTALL_DIR = $BinDir
        & $ompInstaller -Binary
    } finally {
        if ($null -eq $prevInstallDir) { Remove-Item Env:PI_INSTALL_DIR -ErrorAction SilentlyContinue }
        else { $env:PI_INSTALL_DIR = $prevInstallDir }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $BinDir 'omp.exe') -PathType Leaf)) {
        throw "Oh My Pi installer did not produce $(Join-Path $BinDir 'omp.exe')."
    }
}
function Update-Clients([string]$Arch, [string]$Scratch) {
    $legacyDir = Join-Path $DataDir 'pi'
    if (Test-Path -LiteralPath $legacyDir) { Remove-Item -LiteralPath $legacyDir -Recurse -Force; Write-Host "Removed legacy $legacyDir" }
    $marker = Join-Path $PiDir 'install\managed-install.json'
    $piCmd = Join-Path $PiDir 'bin\pi.cmd'
    if ((Test-Path -LiteralPath $marker -PathType Leaf) -and (Test-Path -LiteralPath $piCmd -PathType Leaf)) {
        Write-Host 'Updating Pi via `pi update`...'
        Invoke-Native { & $piCmd update }
        Assert-Exit 'pi update'
    } else {
        Write-Host 'Migrating Pi to a managed install so `pi update` works natively...'
        Install-PiManaged $Arch $Scratch
    }
    $ompExe = Join-Path $BinDir 'omp.exe'
    if (Test-Path -LiteralPath $ompExe -PathType Leaf) {
        Write-Host 'Updating Oh My Pi via `omp update`...'
        Invoke-Native { & $ompExe update }
        if ($LASTEXITCODE -ne 0) {
            Write-Warning 'Self-update failed; reinstalling Oh My Pi from the official installer...'
            Install-OmpOfficial $Scratch
        }
    } else {
        Install-OmpOfficial $Scratch
    }
}
function Install-Updater {
    $url = "https://raw.githubusercontent.com/hotschmoe/pi-omp-setup/$SetupVersion/install.ps1"
    function Quote-Ps([string]$Value) { return "'" + $Value.Replace("'", "''") + "'" }
    $markerPath = Join-Path $PiDir 'install\managed-install.json'
    $piCmdPath = Join-Path $PiDir 'bin\pi.cmd'
    $ompExePath = Join-Path $BinDir 'omp.exe'
    $script = @"
`$ErrorActionPreference = 'Stop'
if ((`$args.Count -eq 0) -and (Test-Path -LiteralPath $(Quote-Ps $markerPath) -PathType Leaf) -and (Test-Path -LiteralPath $(Quote-Ps $piCmdPath) -PathType Leaf) -and (Test-Path -LiteralPath $(Quote-Ps $ompExePath) -PathType Leaf)) {
    `$ErrorActionPreference = 'Continue'
    & $(Quote-Ps $piCmdPath) update
    if (`$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }
    & $(Quote-Ps $ompExePath) update
    exit `$LASTEXITCODE
}
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
`$url = $(Quote-Ps $url)
`$body = (New-Object Net.WebClient).DownloadString(`$url)
& ([scriptblock]::Create(`$body)) -Update -BinDir $(Quote-Ps $BinDir) -DataDir $(Quote-Ps $DataDir) -PiDir $(Quote-Ps $PiDir) -OmpDir $(Quote-Ps $OmpDir) @args
"@
    $path = Join-Path $BinDir 'pi-omp-update.ps1'
    Write-Utf8NoBom $path ($script + "`r`n")
    $cmd = '@echo off' + "`r`n" + 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "' + $path + '" %*' + "`r`n"
    Write-Utf8NoBom (Join-Path $BinDir 'pi-omp-update.cmd') $cmd
}
function Invoke-ModelProbe([string]$Name, [string]$FilePath, [string]$Arguments, [hashtable]$EnvOverrides = @{}) {
    $dir = Join-Path ([IO.Path]::GetTempPath()) ('pi-omp-probe-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $FilePath
        $psi.Arguments = $Arguments
        $psi.WorkingDirectory = $dir
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        foreach ($k in $EnvOverrides.Keys) { $psi.EnvironmentVariables[$k] = [string]$EnvOverrides[$k] }
        $process = New-Object System.Diagnostics.Process
        $process.StartInfo = $psi
        [void]$process.Start()
        $process.StandardInput.Close()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(180000)) {
            try { $process.Kill() } catch {}
            throw "$Name probe timed out"
        }
        $stdout = $stdoutTask.Result
        $stderr = $stderrTask.Result
        if ($process.ExitCode -ne 0) { throw "$Name probe failed: $stderr" }
        if ([string]::IsNullOrWhiteSpace($stdout)) { throw "$Name returned an empty response: $stderr" }
        Write-Host ("$Name responded: " + $stdout.Trim())
    } finally {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
function Invoke-ConfiguredProbe {
    $settings = Join-Path $PiDir 'settings.json'
    if (-not (Test-Path -LiteralPath $settings)) { throw 'Model settings are missing; cannot probe.' }
    $parsed = Get-Content -Raw -LiteralPath $settings | ConvertFrom-Json
    $provider = [string]$parsed.defaultProvider
    $model = [string]$parsed.defaultModel
    if (-not $provider -or -not $model) { throw 'Model settings are missing; cannot probe.' }
    $pi = Join-Path $PiDir 'bin\pi.cmd'
    $omp = Join-Path $BinDir 'omp.exe'
    if (-not (Test-Path -LiteralPath $pi) -or -not (Test-Path -LiteralPath $omp)) { throw 'pi and omp must be installed before the probe.' }
    $prompt = 'Reply with the single word OK.'
    $cmdExe = Join-Path $env:SystemRoot 'System32\cmd.exe'
    Invoke-ModelProbe 'pi' $cmdExe "/d /c `"`"$pi`" --no-extensions --no-skills --no-tools --no-session --no-approve --provider $provider --model $model -p `"$prompt`"`"" @{ PI_CODING_AGENT_DIR = $PiDir }
    Invoke-ModelProbe 'omp' $omp "--no-extensions --no-skills --no-tools --no-session --model $provider/$model -p `"$prompt`""
}
function Invoke-Setup {
    if ($ConfigureOnly -and $Update) { throw 'Use either -ConfigureOnly or -Update.' }
    $arch = Get-SetupArchitecture
    $helperAsset = "pi-omp-setup-windows-$arch.exe"
    if ($Plan) { Write-Output "pi-managed:$PiPackage",'omp-official:omp.sh',$helperAsset; return }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $scratch = Join-Path ([IO.Path]::GetTempPath()) ('pi-omp-setup-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $scratch,$BinDir,$DataDir -Force | Out-Null
    try {
        if (-not $ConfigureOnly) {
            if ($Update) {
                Update-Clients $arch $scratch
            } else {
                Remove-LegacyInstall $OmpDir
                $null = Install-Bash $arch $scratch
                Install-PiManaged $arch $scratch
                Install-OmpOfficial $scratch
            }
            Install-Updater
        }
        if (-not $Update) {
            $base = "https://github.com/hotschmoe/pi-omp-setup/releases/download/$SetupVersion"
            Get-Download "$base/$helperAsset" (Join-Path $scratch $helperAsset)
            Get-Download "$base/config.enc.json" (Join-Path $scratch 'config.enc.json')
            Get-Download "$base/SHA256SUMS" (Join-Path $scratch 'setup.sha256')
            Assert-Checksum (Join-Path $scratch $helperAsset) (Join-Path $scratch 'setup.sha256') $helperAsset
            Assert-Checksum (Join-Path $scratch 'config.enc.json') (Join-Path $scratch 'setup.sha256') 'config.enc.json'
            $helper = Join-Path $BinDir 'pi-omp-setup.exe'
            Copy-Item -LiteralPath (Join-Path $scratch $helperAsset) -Destination $helper -Force
            $configureArgs = @('configure', '--bundle', (Join-Path $scratch 'config.enc.json'), '--pi-dir', $PiDir, '--omp-dir', $OmpDir)
            $bash = Find-Bash
            if ($bash) { $configureArgs += @('--shell-path', $bash) }
            & $helper @configureArgs
            Assert-Exit 'Private configuration'
            Add-UserPath $BinDir
        }
        $probeError = $null
        if (-not $SkipProbe) { try { Invoke-ConfiguredProbe } catch { $probeError = $_.Exception.Message } }
        if ($Update) { Write-Host 'Updated. You can also update individually anytime with: pi update / omp update' }
        else { Write-Host 'Installed. Open a new terminal and run pi or omp. Update anytime with: pi update, omp update, or pi-omp-update' }
        if ($probeError) { Write-Warning "Installed, but the model probe failed. Rerun with -ConfigureOnly after fixing:`r`n$probeError" }
    } finally { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue }
}
if (-not $LoadFunctionsOnly) { Invoke-Setup }
