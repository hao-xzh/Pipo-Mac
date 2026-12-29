#Requires -Version 5.1
[CmdletBinding()]
param([switch]$Bootstrap)

$ErrorActionPreference = 'Stop'
$Root = (Resolve-Path -LiteralPath "$PSScriptRoot\..\..").Path
Set-Location -LiteralPath $Root
. "$PSScriptRoot\toolchain.ps1"

Write-Host '[1/4] 准备 Windows x64 编译工具'
Initialize-Compiler
Initialize-Sdk
$env:CARGO_TARGET_DIR = "$Root\build\pipo_native\cargo"
$Native = "$Root\build\pipo_native\windows"
[void][IO.Directory]::CreateDirectory($Native)
Write-Host '[2/4] 解析锁定依赖并编译音频引擎'
& flutter.bat pub get --enforce-lockfile
if ($LASTEXITCODE -ne 0) {
    # Flutter creates symlinks for plugins. Without Developer Mode, make
    # directory junctions only for the plugins resolved by this project.
    $pluginsFile = "$Root\.flutter-plugins-dependencies"
    if (-not (Test-Path -LiteralPath $pluginsFile)) { throw '无法获取 Flutter 依赖。请检查网络后重试。' }
    $plugins = (Get-Content -LiteralPath $pluginsFile -Raw -Encoding UTF8 | ConvertFrom-Json).plugins.windows
    $links = "$Root\windows\flutter\ephemeral\.plugin_symlinks"
    [void][IO.Directory]::CreateDirectory($links)
    foreach ($plugin in $plugins) {
        if ($plugin.name -notmatch '^[a-z][a-z0-9_]*$') { throw '无效的插件目录名。' }
        $link = Join-Path $links $plugin.name
        if (-not (Test-Path -LiteralPath $link)) {
            [void](New-Item -Path $link -ItemType Junction -Target $plugin.path)
        }
    }
    Invoke-Checked 'flutter.bat' @('pub', 'get', '--enforce-lockfile')
}
Invoke-Checked 'cargo.exe' @('rustc', '--manifest-path', 'native/Cargo.toml', '--lib', '--locked', '--release', '--target', $Target, '--crate-type', 'cdylib')
$bridge = 'pipo_apple_bridge.dll'
Copy-Item -LiteralPath "$env:CARGO_TARGET_DIR\$Target\release\$bridge" -Destination $Native -Force
$exports = & dumpbin.exe /nologo /exports "$Native\$bridge"
foreach ($symbol in @('pipo_apple_bridge_invoke', 'pipo_apple_bridge_free')) {
    if (-not ($exports -match "\b$symbol\b")) { throw "音频引擎缺少 $symbol" }
}
Write-Host '[3/4] 构建 Pipo Release'
$buildArgs = @('build', 'windows', '--release', '--no-pub')
if ($env:PIPO_WECHAT_APP_ID) {
    if ($env:PIPO_WECHAT_APP_ID -cnotmatch '^wx[0-9a-fA-F]{16}$') {
        throw 'PIPO_WECHAT_APP_ID 格式不正确，请只填写微信网站应用的公开 AppID。'
    }
    $buildArgs += "--dart-define=PIPO_WECHAT_APP_ID=$env:PIPO_WECHAT_APP_ID"
}
Invoke-Checked 'flutter.bat' $buildArgs
Write-Host '[4/4] 检查运行库并创建安装程序'
& "$PSScriptRoot\package.ps1"
