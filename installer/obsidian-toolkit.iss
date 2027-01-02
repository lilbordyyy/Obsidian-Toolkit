#ifndef MyAppVersion
  #define MyAppVersion "1.1.0"
#endif
#ifndef MyOutputDir
  #define MyOutputDir "..\dist"
#endif
#ifndef MyOutputBaseFilename
  #define MyOutputBaseFilename "Obsidian-Toolkit-v" + MyAppVersion + "-Setup"
#endif

[Setup]
AppId={{7E8C4A62-9B1F-4D3E-8A2C-5F6B1E9D4C3A}
AppName=Obsidian Toolkit
AppVersion={#MyAppVersion}
AppVerName=Obsidian Toolkit {#MyAppVersion}
AppPublisher=lilbordyyy
AppPublisherURL=https://github.com/lilbordyyy/Obsidian-Toolkit
AppSupportURL=https://github.com/lilbordyyy/Obsidian-Toolkit/issues
AppUpdatesURL=https://github.com/lilbordyyy/Obsidian-Toolkit/releases
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
DefaultDirName={localappdata}\Programs\Obsidian-Toolkit
DefaultGroupName=Obsidian Toolkit
DisableProgramGroupPage=yes
LicenseFile=..\LICENSE
OutputDir={#MyOutputDir}
OutputBaseFilename={#MyOutputBaseFilename}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
UninstallDisplayName=Obsidian Toolkit
UninstallDisplayIcon={sys}\WindowsPowerShell\v1.0\powershell.exe

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "..\Start-Setup.cmd"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\setup.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\obsidian-tools.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\README.md"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\docs\manual.html"; DestDir: "{app}\docs"; Flags: ignoreversion
Source: "..\LICENSE"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\lib\*"; DestDir: "{app}\lib"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\markitdown-explorer\*"; DestDir: "{app}\markitdown-explorer"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\obsidian-github-sync\*"; DestDir: "{app}\obsidian-github-sync"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\vault-health-check\*"; DestDir: "{app}\vault-health-check"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{userprograms}\Obsidian Toolkit\Obsidian Toolkit"; Filename: "{app}\Start-Setup.cmd"; WorkingDir: "{app}"; Comment: "Open Obsidian Toolkit setup menu"
Name: "{userprograms}\Obsidian Toolkit\User Manual"; Filename: "{app}\docs\manual.html"; Comment: "Open offline Obsidian Toolkit user manual"
Name: "{userprograms}\Obsidian Toolkit\Uninstall Obsidian Toolkit"; Filename: "{uninstallexe}"
Name: "{userdesktop}\Obsidian Toolkit"; Filename: "{app}\Start-Setup.cmd"; WorkingDir: "{app}"; Comment: "Open Obsidian Toolkit setup menu"; Tasks: desktopicon

[Run]
Filename: "{app}\Start-Setup.cmd"; Description: "Launch Obsidian Toolkit setup menu"; WorkingDir: "{app}"; Flags: nowait postinstall skipifsilent shellexec

[UninstallRun]
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\markitdown-explorer\uninstall-context-menu.ps1"""; RunOnceId: "UninstallMarkItDownContextMenu"; Flags: runhidden
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\obsidian-github-sync\uninstall-hourly-task.ps1"" -MatchingScriptPath ""{app}\obsidian-github-sync\sync-vault-github.ps1"""; RunOnceId: "UninstallObsidianHourlySync"; Flags: runhidden
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\obsidian-tools.ps1"" uninstall-shim"; RunOnceId: "UninstallOtwShim"; Flags: runhidden
