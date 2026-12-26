[CmdletBinding()]
param(
    [string]$OutDir = (Join-Path ([IO.Path]::GetTempPath()) ('Jianxiang-' + [Guid]::NewGuid().ToString('N'))),
    [switch]$Test
)
$ErrorActionPreference = 'Stop'
$compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (!(Test-Path -LiteralPath $compiler -PathType Leaf)) { throw 'Requires 64-bit Windows and .NET Framework 4.8 or newer.' }
$out = [IO.Path]::GetFullPath($OutDir)
if (Test-Path -LiteralPath $out) { throw 'Use a new output directory.' }
[void][IO.Directory]::CreateDirectory($out)
$exe = Join-Path $out 'Jianxiang.exe'
$flags = @('/nologo','/noconfig','/codepage:65001','/platform:x64','/optimize+','/warnaserror+',
    '/r:System.dll','/r:System.Core.dll','/r:System.Xml.dll','/r:System.Xml.Linq.dll',
    '/r:System.Drawing.dll','/r:System.Windows.Forms.dll')
& $compiler @flags /target:winexe "/out:$exe" (Join-Path $PSScriptRoot 'Notebook.cs') (Join-Path $PSScriptRoot 'Jianxiang.cs')
if ($LASTEXITCODE -ne 0) { throw 'Build failed.' }
Write-Output "Built $exe"
if ($Test) {
    $probe = Join-Path $out 'Jianxiang.Tests.exe'
    & $compiler @flags /target:exe "/reference:$exe" "/out:$probe" (Join-Path $PSScriptRoot 'Tests.cs')
    if ($LASTEXITCODE -ne 0) { throw 'Test build failed.' }
    $fixture = Join-Path $out ('fixture-' + [Guid]::NewGuid().ToString('N'))
    foreach ($phase in @('seed','restart','again','recall')) {
        & $probe $phase $fixture
        if ($LASTEXITCODE -ne 0) { throw "Failed during $phase." }
    }
}
