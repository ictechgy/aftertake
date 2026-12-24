; Inno Setup 6 installer script for AfterTake for Windows (x64).
; Invoked by scripts\build-win.ps1 -Installer with /D preprocessor defines.
; Keep this file 7-bit ASCII so ISCC compiles it consistently across code pages.

#ifndef MyAppVersion
  #define MyAppVersion "0.1.0"
#endif
#ifndef MyAppBuild
  #define MyAppBuild "1"
#endif
#ifndef MySourceDir
  #define MySourceDir "..\dist\AfterTake-win-x64"
#endif
#ifndef MyOutputDir
  #define MyOutputDir "..\dist"
#endif
#ifndef MyOutputBaseFilename
  #define MyOutputBaseFilename "AfterTake-" + MyAppVersion + "-win-x64-setup"
#endif

[Setup]
AppId={{7E8E6A52-4D9C-4E8D-9C64-2B8D8F7F3A19}
AppName=AfterTake
AppVersion={#MyAppVersion}
AppVerName=AfterTake {#MyAppVersion}
AppPublisher=justd2veloper
AppPublisherURL=https://justd2veloper.com/aftertake/
AppSupportURL=https://github.com/ictechgy/aftertake/issues
AppUpdatesURL=https://github.com/ictechgy/aftertake/releases
VersionInfoVersion={#MyAppVersion}.{#MyAppBuild}
VersionInfoProductVersion={#MyAppVersion}
VersionInfoCompany=justd2veloper
VersionInfoDescription=AfterTake for Windows installer
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.19041
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
DefaultDirName={autopf}\AfterTake
DefaultGroupName=AfterTake
DisableProgramGroupPage=yes
SetupIconFile={#MySourceDir}\Assets\AppIcon.ico
UninstallDisplayIcon={app}\AfterTake.exe
SolidCompression=yes
Compression=lzma2/normal
WizardStyle=modern
OutputDir={#MyOutputDir}
OutputBaseFilename={#MyOutputBaseFilename}
CloseApplications=yes
RestartApplications=no
AppMutex=Local\AfterTakeRunning
#ifdef MyUseSignTool
SignTool=aftertake
SignedUninstaller=yes
#endif

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"
#if FileExists(AddBackslash(CompilerPath) + "Languages\Korean.isl")
Name: "korean"; MessagesFile: "compiler:Languages\Korean.isl"
#endif
#if FileExists(AddBackslash(CompilerPath) + "Languages\Japanese.isl")
Name: "japanese"; MessagesFile: "compiler:Languages\Japanese.isl"
#endif
#if FileExists(AddBackslash(CompilerPath) + "Languages\ChineseSimplified.isl")
Name: "chinesesimplified"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"
#endif

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[InstallDelete]
; Clear prior runtime packages and generated WinUI resources before extracting so upgrades never mix versions.
Type: filesandordirs; Name: "{app}\engine\python\Lib\site-packages\*"
Type: filesandordirs; Name: "{app}\Strings\*"
Type: filesandordirs; Name: "{app}\Themes\*"
Type: filesandordirs; Name: "{app}\Assets\*"

[UninstallDelete]
; Clean Python bytecode and leftovers inside the install folder only.
; Never touch %USERPROFILE%\AfterTake\Projects, %APPDATA%\AfterTake, or %LOCALAPPDATA%\AfterTake\models.
Type: filesandordirs; Name: "{app}\engine"

[Files]
Source: "{#MySourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
#ifdef MyVcRedistPath
Source: "{#MyVcRedistPath}"; DestDir: "{tmp}"; DestName: "vc_redist.x64.exe"; Flags: deleteafterinstall
#endif

[Icons]
Name: "{autoprograms}\AfterTake"; Filename: "{app}\AfterTake.exe"
Name: "{autodesktop}\AfterTake"; Filename: "{app}\AfterTake.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\AfterTake.exe"; Description: "{cm:LaunchProgram,AfterTake}"; Flags: nowait postinstall skipifsilent
Filename: "{app}\AfterTake.exe"; Flags: nowait runasoriginaluser; Check: ShouldRelaunchAfterUpdate

[Code]
var
  ParentExited, InstallCompleted: Boolean;

function OpenEventW(Access: Cardinal; InheritHandle: Boolean; Name: String): THandle;
  external 'OpenEventW@kernel32.dll stdcall';
function SetEvent(Handle: THandle): Boolean;
  external 'SetEvent@kernel32.dll stdcall';
function OpenProcess(Access: Cardinal; InheritHandle: Boolean; ProcessId: Cardinal): THandle;
  external 'OpenProcess@kernel32.dll stdcall';
function WaitForSingleObject(Handle: THandle; Milliseconds: Cardinal): Cardinal;
  external 'WaitForSingleObject@kernel32.dll stdcall';
function CloseHandle(Handle: THandle): Boolean;
  external 'CloseHandle@kernel32.dll stdcall';

{ Only elevated Setup (or per-user Setup), never SetupLdr, authorizes the handoff. }
function SignalReadyIfRequested(): Boolean;
var
  EventName, Prefix: String;
  I: Integer;
  Ready: THandle;
begin
  EventName := ExpandConstant('{param:AFTERTAKE_READY_EVENT|}');
  Result := EventName = '';
  if Result then Exit;
  Prefix := 'Local\AfterTakeUpdateReady-';
  if (Length(EventName) <> Length(Prefix) + 32) or
     (Copy(EventName, 1, Length(Prefix)) <> Prefix) then Exit;
  for I := Length(Prefix) + 1 to Length(EventName) do
    if Pos(Copy(EventName, I, 1), '0123456789abcdef') = 0 then Exit;
  Ready := OpenEventW($0002, False, EventName); { EVENT_MODIFY_STATE }
  if Ready = 0 then Exit; { e.g. AfterTake timed out waiting for UAC }
  try
    Result := SetEvent(Ready);
  finally
    CloseHandle(Ready);
  end;
end;

{ AfterTake closes on the ready signal, so open its process first: a Setup that
  could not wait for it must leave it open. }
function InitializeSetup(): Boolean;
var
  ParentPid: Integer;
  ParentHandle: THandle;
begin
  Result := False;
  ParentHandle := 0;
  ParentPid := StrToIntDef(ExpandConstant('{param:WAITPID|0}'), 0);
  if ParentPid > 0 then
  begin
    ParentHandle := OpenProcess($00100000, False, ParentPid); { SYNCHRONIZE }
    if ParentHandle = 0 then
      if DLLGetLastError <> 87 then { ERROR_INVALID_PARAMETER: already exited }
      begin
        Log('Could not open AfterTake to wait for it. Stopping the update.');
        Exit;
      end;
  end;
  try
    Result := SignalReadyIfRequested();
    if Result and (ParentHandle <> 0) then
    begin
      Result := WaitForSingleObject(ParentHandle, 60000) = 0;
      if not Result then Log('AfterTake did not exit in time. Stopping the update.');
    end;
  finally
    if ParentHandle <> 0 then CloseHandle(ParentHandle);
  end;
  ParentExited := Result;
end;

function ShouldRelaunchAfterUpdate(): Boolean;
begin
  Result := WizardSilent() and (ExpandConstant('{param:AFTERTAKE_RELAUNCH|0}') = '1');
end;

function NeedsVcRedist(): Boolean;
var
  Installed: Cardinal;
  Major: Cardinal;
  Minor: Cardinal;
  HasReg: Boolean;
begin
  Result := True;
  HasReg :=
    RegQueryDWordValue(HKLM64, 'SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64', 'Installed', Installed) and
    RegQueryDWordValue(HKLM64, 'SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64', 'Major', Major) and
    RegQueryDWordValue(HKLM64, 'SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64', 'Minor', Minor);
  if HasReg and (Installed = 1) and ((Major > 14) or ((Major = 14) and (Minor >= 38))) and
     FileExists(ExpandConstant('{sys}\msvcp140.dll')) and
     FileExists(ExpandConstant('{sys}\msvcp140_1.dll')) then
  begin
    Result := False;
  end;
end;

#ifdef MyVcRedistPath
procedure InstallVcRedistIfNeeded();
var
  ErrorCode: Integer;
  SetupPath: String;
begin
  if not NeedsVcRedist() then
    Exit;
  SetupPath := ExpandConstant('{tmp}\vc_redist.x64.exe');
  if not FileExists(SetupPath) then
    Exit;
  Log('Installing Microsoft Visual C++ 2015-2022 Redistributable (x64)...');
  if not ShellExec('runas', SetupPath, '/install /quiet /norestart', '', SW_HIDE, ewWaitUntilTerminated, ErrorCode) then
  begin
    Log('VC++ Redistributable launch failed with code ' + IntToStr(ErrorCode));
    if not WizardSilent() then
      MsgBox(
        'Microsoft Visual C++ 2015-2022 Redistributable (x64) could not be installed automatically (code ' +
        IntToStr(ErrorCode) + '). Local ONNX stem separation requires it.',
        mbError, MB_OK);
  end
  else
  begin
    Log('VC++ Redistributable exited with code ' + IntToStr(ErrorCode));
    if (ErrorCode <> 0) and (ErrorCode <> 1638) and (ErrorCode <> 3010) and not WizardSilent() then
      MsgBox(
        'Microsoft Visual C++ 2015-2022 Redistributable (x64) returned exit code ' +
        IntToStr(ErrorCode) + '. Local ONNX stem separation may require a manual install.',
        mbError, MB_OK);
  end;
end;
#endif

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssDone then InstallCompleted := True;
#ifdef MyVcRedistPath
  if CurStep = ssPostInstall then
    InstallVcRedistIfNeeded();
#endif
end;

procedure DeinitializeSetup();
var
  Dir, Exe: String;
  ResultCode: Integer;
begin
  if not ParentExited or InstallCompleted or not ShouldRelaunchAfterUpdate() then Exit;
  { Setup may stop at AppMutex, before the install folder constant has a value, and
    expanding it then raises an exception. AfterTake always passes /DIR. }
  Dir := RemoveBackslashUnlessRoot(ExpandConstant('{param:DIR|}'));
  if Dir = '' then Exit;
  Exe := AddBackslash(Dir) + 'AfterTake.exe';
  if FileExists(Exe) then
    if not ExecAsOriginalUser(Exe, '--update-failed', Dir, SW_SHOWNORMAL, ewNoWait, ResultCode) then
      Log('Could not reopen AfterTake after an incomplete update: ' + IntToStr(ResultCode));
end;
