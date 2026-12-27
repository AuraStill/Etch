Unicode true
!include "MUI2.nsh"
Name "Etch Preview"
OutFile "..\target\release\Etch-Preview-3.0.0-rc.4-x64.exe"
RequestExecutionLevel user
InstallDir "$LOCALAPPDATA\Programs\Etch Preview"
!define KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\EtchPreview"
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"
Section
  SetOutPath "$INSTDIR"
  File /oname=EtchPreview.exe "..\target\release\etch-desktop.exe"
  File "..\LICENSE"
  File "..\docs\THIRD-PARTY-NOTICES.md"
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  CreateShortcut "$SMPROGRAMS\Etch Preview.lnk" "$INSTDIR\EtchPreview.exe"
  WriteRegStr HKCU "${KEY}" "DisplayName" "Etch Preview"
  WriteRegStr HKCU "${KEY}" "DisplayVersion" "3.0.0-rc.4"
  WriteRegStr HKCU "${KEY}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
SectionEnd
Section "Uninstall"
  Delete "$SMPROGRAMS\Etch Preview.lnk"
  Delete "$INSTDIR\EtchPreview.exe"
  Delete "$INSTDIR\LICENSE"
  Delete "$INSTDIR\THIRD-PARTY-NOTICES.md"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"
  DeleteRegKey HKCU "${KEY}"
SectionEnd
