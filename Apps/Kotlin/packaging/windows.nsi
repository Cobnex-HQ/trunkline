Unicode true
Name "Trunkline"
OutFile "../desktop/build/distributions/Trunkline-Setup-x64.exe"
RequestExecutionLevel user
InstallDir "$LOCALAPPDATA\Programs\Trunkline"
SetCompressor zlib
Page instfiles
UninstPage uninstConfirm
UninstPage instfiles
Section
  SetOutPath "$INSTDIR\lib"
  File /r "..\desktop\build\install\Trunkline\lib\*"
  SetOutPath "$INSTDIR\runtime"
  File /r "${JRE}\*"
  SetOutPath "$INSTDIR"
  CreateShortcut "$SMPROGRAMS\Trunkline.lnk" "$INSTDIR\runtime\bin\javaw.exe" '-cp "$INSTDIR\lib\*" trunkline.DesktopKt'
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Trunkline" "DisplayName" "Trunkline"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Trunkline" "UninstallString" '"$INSTDIR\Uninstall.exe"'
SectionEnd
Section "Uninstall"
  Delete "$SMPROGRAMS\Trunkline.lnk"
  DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\Trunkline"
  RMDir /r "$INSTDIR\lib"
  RMDir /r "$INSTDIR\runtime"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"
SectionEnd
