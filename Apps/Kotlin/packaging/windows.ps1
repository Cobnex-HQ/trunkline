$ErrorActionPreference = "Stop"
$version = '21.0.13.1'
$archive = "OpenJDK21U-jre_x64_windows_hotspot_${version}_2.zip"
$source = "https://github.com/adoptium/temurin21-binaries/releases/download/jdk-${version}%2B2/$archive"
$directory = Join-Path $PSScriptRoot '../desktop/build/windows-runtime'
New-Item -ItemType Directory -Force -Path $directory | Out-Null
$zip = Join-Path $directory $archive
Invoke-WebRequest -Uri $source -OutFile $zip
if ((Get-FileHash -Path $zip -Algorithm SHA256).Hash -ne 'e15ee1e54a5a3b38027a09cedfa87bc3348d7dd3ce50866dd3d9671d7fffc6c1') {
    throw "Temurin runtime checksum mismatch"
}
Expand-Archive $zip -DestinationPath $directory -Force
$jre = (Resolve-Path (Join-Path $directory "jdk-${version}+2-jre")).Path
$compiler = Join-Path ${env:ProgramFiles(x86)} 'NSIS/makensis.exe'
if (!(Test-Path $compiler)) { throw 'Install NSIS first.' }
& $compiler "/DJRE=$jre" (Join-Path $PSScriptRoot 'windows.nsi')
if ($LASTEXITCODE -ne 0) { throw 'Installer build failed.' }
