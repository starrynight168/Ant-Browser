param(
    [ValidateSet('debug', 'release')]
    [string]$Mode = 'release',
    [string]$Version = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$flutterCandidates = @(
    (Join-Path $repoRoot '.tools\flutter\bin\flutter.bat'),
    (Join-Path $repoRoot '..\.toolchains\flutter\flutter\bin\flutter.bat')
)
$goCandidates = @(
    (Join-Path $repoRoot '..\.toolchains\go\bin\go.exe'),
    (Join-Path $repoRoot '.tools\go\bin\go.exe')
)

$flutter = $flutterCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $flutter) {
    $command = Get-Command flutter -ErrorAction SilentlyContinue
    if ($command) { $flutter = $command.Source }
}
if (-not $flutter) { throw '找不到 Flutter SDK。' }

$go = $goCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $go) {
    $command = Get-Command go -ErrorAction SilentlyContinue
    if ($command) { $go = $command.Source }
}
if (-not $go) { throw '找不到 Go SDK。' }

$pubspecPath = Join-Path $repoRoot 'frontend_flutter\pubspec.yaml'
$appVersion = ([string]$Version).Trim()
if (-not $appVersion) {
    $versionLine = Select-String -LiteralPath $pubspecPath -Pattern '^version:\s*(\d+\.\d+\.\d+)' | Select-Object -First 1
    if (-not $versionLine) { throw '无法从 Flutter pubspec.yaml 读取应用版本。' }
    $appVersion = $versionLine.Matches[0].Groups[1].Value
}
if ($appVersion -notmatch '^\d+\.\d+\.\d+$') { throw "无效的应用版本：$appVersion" }

Push-Location (Join-Path $repoRoot 'frontend_flutter')
try {
    & $flutter pub get
    if ($LASTEXITCODE -ne 0) { throw 'Flutter 依赖准备失败。' }

    & $flutter build windows "--$Mode" "--build-name=$appVersion"
    if ($LASTEXITCODE -ne 0) { throw 'Flutter Windows 构建失败。' }
}
finally {
    Pop-Location
}

$configuration = $Mode.Substring(0, 1).ToUpperInvariant() + $Mode.Substring(1)
$releaseDirectory = Get-ChildItem -LiteralPath (Join-Path $repoRoot 'frontend_flutter\build\windows') -Directory |
    ForEach-Object { Join-Path $_.FullName "runner\$configuration" } |
    Where-Object { Test-Path -LiteralPath $_ } |
    Select-Object -First 1
if (-not $releaseDirectory) { throw "找不到 Flutter Windows $configuration 输出目录。" }

$outputDirectory = Join-Path $repoRoot "build\native\$Mode"
$uiOutputDirectory = Join-Path $outputDirectory 'ui'
New-Item -ItemType Directory -Path $outputDirectory -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $repoRoot 'LICENSE') -Destination (Join-Path $outputDirectory 'LICENSE') -Force
if (Test-Path -LiteralPath $uiOutputDirectory) {
    Remove-Item -LiteralPath $uiOutputDirectory -Recurse -Force
}
New-Item -ItemType Directory -Path $uiOutputDirectory -Force | Out-Null
Copy-Item -Path (Join-Path $releaseDirectory '*') -Destination $uiOutputDirectory -Recurse -Force
if (-not (Test-Path -LiteralPath (Join-Path $uiOutputDirectory 'ant-browser-ui.exe') -PathType Leaf)) {
    throw 'Flutter Windows 构建产物缺少 ui\ant-browser-ui.exe。'
}
if (-not (Test-Path -LiteralPath (Join-Path $uiOutputDirectory 'flutter_windows.dll') -PathType Leaf)) {
    throw 'Flutter Windows 构建产物缺少 ui\flutter_windows.dll。'
}
if (-not (Test-Path -LiteralPath (Join-Path $uiOutputDirectory 'data\flutter_assets') -PathType Container)) {
    throw 'Flutter Windows 构建产物缺少 ui\data\flutter_assets。'
}
# 清理旧版残留在根目录的 Flutter 外壳文件，保留用户运行数据（config.yaml / data\app.db 等）
foreach ($legacyFile in @('ant-browser-ui.exe', 'flutter_windows.dll', 'data\app.so', 'data\icudtl.dat')) {
    $legacyPath = Join-Path $outputDirectory $legacyFile
    if (Test-Path -LiteralPath $legacyPath -PathType Leaf) {
        Remove-Item -LiteralPath $legacyPath -Force
    }
}
$legacyAssets = Join-Path $outputDirectory 'data\flutter_assets'
if (Test-Path -LiteralPath $legacyAssets -PathType Container) {
    Remove-Item -LiteralPath $legacyAssets -Recurse -Force
}

Push-Location $repoRoot
$previousPath = $env:PATH
try {
    $env:PATH = (Split-Path -Parent $go) + ';' + $env:PATH
    $linkerFlags = "-X main.appVersion=$appVersion"
    if ($Mode -eq 'release') { $linkerFlags = "-H=windowsgui $linkerFlags" }
    & $go build -ldflags $linkerFlags -o (Join-Path $outputDirectory 'ant-chrome.exe') ./cmd/nativehost
    if ($LASTEXITCODE -ne 0) { throw 'Go 桌面宿主构建失败。' }
}
finally {
    Pop-Location
    $env:PATH = $previousPath
}

$resourceDirectory = Join-Path $repoRoot 'bin'
if (-not (Test-Path -LiteralPath $resourceDirectory -PathType Container)) {
    throw '找不到 Windows 运行时目录 bin。'
}
$runtimeOutputDirectory = Join-Path $outputDirectory 'bin'
New-Item -ItemType Directory -Path $runtimeOutputDirectory -Force | Out-Null
foreach ($runtimeName in @('xray.exe', 'sing-box.exe')) {
    $runtimePath = Join-Path $resourceDirectory $runtimeName
    if (-not (Test-Path -LiteralPath $runtimePath -PathType Leaf)) {
        throw "缺少 Windows 运行时文件 bin\$runtimeName。"
    }
    Copy-Item -LiteralPath $runtimePath -Destination $runtimeOutputDirectory -Force
}

Write-Host "原生 Flutter $Mode 版本已构建：$outputDirectory"
