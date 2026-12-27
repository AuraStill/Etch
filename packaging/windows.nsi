Unicode true
!include "MUI2.nsh"
!ifdef DISTRIBUTION
  !ifndef SIGNED
    !error "Distribution requires a signer"
  !endif
  !define PRODUCT "Etch"
  !define BINARY "Etch"
!else
  !define PRODUCT "Etch Preview"
  !define BINARY "EtchPreview"
!endif
!ifdef SIGNED
  !uninstfinalize '"${PWSH}" -NoProfile -NonInteractive -File "${SIGN_SCRIPT}" -Path "%1"' = 0
!endif
Name "${PRODUCT}"
OutFile "${STAGE}\Installer.exe"
RequestExecutionLevel user
InstallDir "$LOCALAPPDATA\Programs\${PRODUCT}"
!define KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\${BINARY}"
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"
Section
  SetOutPath "$INSTDIR"
  File /oname=${BINARY}.exe "${STAGE}\Application.exe"
  File "..\LICENSE"
  File "..\docs\THIRD-PARTY-NOTICES.md"
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  CreateShortcut "$SMPROGRAMS\${PRODUCT}.lnk" "$INSTDIR\${BINARY}.exe"
  WriteRegStr HKCU "${KEY}" "DisplayName" "${PRODUCT}"
  WriteRegStr HKCU "${KEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKCU "${KEY}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
SectionEnd
Section "Uninstall"
  Delete "$SMPROGRAMS\${PRODUCT}.lnk"
  Delete "$INSTDIR\${BINARY}.exe"
  Delete "$INSTDIR\LICENSE"
  Delete "$INSTDIR\THIRD-PARTY-NOTICES.md"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"
  DeleteRegKey HKCU "${KEY}"
SectionEnd
