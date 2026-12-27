; The Windows installer, compiled by scripts/build_windows_installer.ps1, for new installs and for updates. The app
; passes /UPDATE=1 when it restarts to update, which opens it again afterwards, and /UPDATE=quiet when it updates on
; exit, which opens nothing, shows no window and gives up if it cannot install.
;
; Files are swapped in two steps. First the whole new version is unpacked into {app}\.update\new. Then the old files are
; renamed into .update\old and the new ones renamed out, and only after that are the old ones deleted. If unpacking
; fails, the old version is untouched. If the swap fails, it is undone. If the process dies during the swap,
; update-unfinished.txt stays in {app}, and the next run of the installer first undoes the swap, then installs again.
; Windows starts that run at the next login if the power went out.
;
; lightkiln-files.txt lists the installed files, also in the portable package. Updating and uninstalling touch only the
; files in it and leave everything else in the folder alone.
;
; An update from the app registers the folder as usual if it was registered before. Any other folder is a portable copy:
; only its files are replaced, without registration, shortcuts or an uninstaller.

#if !defined(Version) || !defined(Stage) || !defined(StageSize)
  #error Compile with /DVersion=3.0.0 /DStage=<program folder> /DStageSize=<bytes>
#endif
; Windows file versions are numbers only: 3.0.0-rc.1 becomes 3.0.0.
#define Numbers Copy(Version, 1, Pos("-", Version + "-") - 1)
#define StageMB Str(Int(StageSize) / 1048576 + 1)
#define Id "com.lightkiln.lightkiln"
#define Url "https://github.com/yusuaois/lightkiln"

[Setup]
AppId={#Id}
AppName=Lightkiln
AppVersion={#Version}
AppVerName=Lightkiln {#Version}
AppPublisher=yusuaois
AppPublisherURL={#Url}
AppSupportURL={#Url}/issues
AppUpdatesURL={#Url}/releases
VersionInfoVersion={#Numbers}
DefaultDirName={autopf}\Lightkiln
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
DisableProgramGroupPage=yes
DisableReadyPage=yes
DisableDirPage=no
DirExistsWarning=no
CloseApplications=no
SetupMutex={#Id}.setup
; In the temporary folder, unless the app passes /LOG=.
SetupLogging=yes
Uninstallable=not IsPortable
UninstallDisplayName=Lightkiln
UninstallDisplayIcon={app}\lightkiln.exe
SetupIconFile=..\runner\resources\app_icon.ico
ShowLanguageDialog=no
WizardStyle=modern dynamic
Compression=lzma2/max
SolidCompression=yes

[Languages]
Name: "en"; MessagesFile: "compiler:Default.isl"
Name: "zh"; MessagesFile: "compiler:Default.isl,zh-CN.isl"

[Messages]
en.SelectDirBrowseLabel=To select a different folder, click Browse.
en.ConfirmUninstall=Uninstall %1?%n%nYour settings, presets and photo edits will be kept.
zh.ConfirmUninstall=是否卸载 %1？%n%n设置、预设和照片的编辑文件将保留。

[CustomMessages]
en.DesktopIcon=Create a desktop shortcut
zh.DesktopIcon=创建桌面快捷方式
en.StillRunning=Lightkiln is running. Close it and try again.
zh.StillRunning=Lightkiln 正在运行。请关闭后重试。
en.DiskFull=Not enough disk space. At least %1 MB is required.
zh.DiskFull=磁盘空间不足，至少需要 %1 MB。
en.CannotReplace=Unable to replace the file:%n%1%n%nInstallation canceled. No changes were made.
zh.CannotReplace=无法替换文件：%n%1%n%n安装已取消，未进行任何更改。
en.CannotRestore=The previous update did not finish and some files are in use. Restart your computer and run this installer again.
zh.CannotRestore=上次更新未完成，且部分文件被占用。请重启电脑后重新运行安装程序。
en.Unfinished=The Lightkiln update did not finish. Run the installer again to repair it. Settings, presets and photo edits are not affected.%nDownload: {#Url}/releases
zh.Unfinished=Lightkiln 更新未完成。请重新运行安装程序进行修复，设置、预设和照片编辑不受影响。%n下载地址：{#Url}/releases

[Files]
Source: "{#Stage}\*"; DestDir: "{app}\.update\new"; Excludes: "\lightkiln-files.txt"; Flags: recursesubdirs ignoreversion uninsneveruninstall
; The list goes last: once it is unpacked, the new version is complete.
Source: "{#Stage}\lightkiln-files.txt"; DestDir: "{app}\.update\new"; Flags: ignoreversion uninsneveruninstall; AfterInstall: SwapIn

[Icons]
Name: "{autoprograms}\Lightkiln"; Filename: "{app}\lightkiln.exe"; Check: not IsUpdate
Name: "{autodesktop}\Lightkiln"; Filename: "{app}\lightkiln.exe"; Check: WantsDesktopIcon

[Run]
Filename: "{app}\lightkiln.exe"; Description: "{cm:LaunchProgram,Lightkiln}"; Flags: nowait postinstall skipifsilent
Filename: "{app}\lightkiln.exe"; Flags: nowait; Check: WantsReopen

[UninstallDelete]
Type: filesandordirs; Name: "{app}\.update"
Type: files; Name: "{app}\update-unfinished.txt"

[Code]
const
  Exe = 'lightkiln.exe';
  ListFile = 'lightkiln-files.txt';
  MarkFile = 'update-unfinished.txt';
  RunOnce = 'Software\Microsoft\Windows\CurrentVersion\RunOnce';

var
  App: String; // Install folder, with a trailing backslash.
  Registered: String; // Folder registered by an earlier install, empty if there is none.
  DesktopIcon: TNewCheckBox;
  Reopen: Boolean;
  Failed: Boolean; // The swap failed and setup is closing.

function IsUpdate: Boolean;
begin
  Result := ExpandConstant('{param:UPDATE|}') <> '';
end;

function IsQuiet: Boolean;
begin
  Result := ExpandConstant('{param:UPDATE|}') = 'quiet';
end;

function WantsReopen: Boolean;
begin
  Result := IsUpdate and not IsQuiet;
end;

function IsPortable: Boolean;
begin
  Result := IsUpdate and not PathSame(Registered, WizardDirValue);
end;

function WantsDesktopIcon: Boolean;
begin
  Result := not IsUpdate and DesktopIcon.Checked;
end;

function ReadList(const FileName: String): TArrayOfString;
begin
  if not LoadStringsFromFile(FileName, Result) then
    SetArrayLength(Result, 0);
end;

procedure SaveList(const FileName: String; const Lines: TArrayOfString);
begin
  if not SaveStringsToUTF8File(FileName, Lines, False) then
    RaiseException(SysErrorMessage(DLLGetLastError) + #13#10 + FileName);
end;

{ Whether a line of the list names a file inside this folder. }
function Inside(const Name: String): Boolean;
begin
  Result := (Name <> '') and (Pos(':', Name) = 0) and (Pos('..', Name) = 0) and (Name[1] <> '\');
end;

{ Renames a file. Antivirus software often holds a new file for a moment, so this tries several times. }
function Move(const Source, Dest: String): Boolean;
var
  I: Integer;
begin
  ForceDirectories(ExtractFileDir(Dest));
  for I := 1 to 30 do begin
    Result := RenameFile(Source, Dest);
    if Result then
      Exit;
    Sleep(100);
  end;
  Log('Cannot move ' + Source);
end;

procedure MoveOrFail(const Source, Dest: String);
begin
  if not Move(Source, Dest) then
    RaiseException(FmtMessage(CustomMessage('CannotReplace'), [Source]));
end;

procedure MoveOut(const Files: TArrayOfString);
var
  I: Integer;
begin
  for I := 0 to GetArrayLength(Files) - 1 do
    if Inside(Files[I]) and FileExists(App + Files[I]) then
      MoveOrFail(App + Files[I], App + '.update\old\' + Files[I]);
end;

function BringBack(const Files: TArrayOfString): Boolean;
var
  I: Integer;
begin
  Result := True;
  for I := 0 to GetArrayLength(Files) - 1 do
    if Inside(Files[I]) and FileExists(App + '.update\old\' + Files[I]) then
      Result := Move(App + '.update\old\' + Files[I], App + Files[I]) and Result;
end;

{ Undoes the swap: the new files go back into new, and once all of them have, the old ones return. Every step is a
  rename, so it can start over from wherever it stopped. }
function PutBack: Boolean;
var
  Files: TArrayOfString;
  I: Integer;
begin
  Result := True;
  Files := ReadList(App + '.update\new.txt');
  for I := 0 to GetArrayLength(Files) - 1 do
    if Inside(Files[I]) and FileExists(App + Files[I]) and not FileExists(App + '.update\new\' + Files[I]) then
      Result := Move(App + Files[I], App + '.update\new\' + Files[I]) and Result;
  { From here on, files that come back are old ones and must not be taken for new ones again. }
  Result := Result and (not FileExists(App + '.update\new.txt') or DeleteFile(App + '.update\new.txt'));
  Result := Result and BringBack(ReadList(App + '.update\old.txt'));
  if Result then begin
    DeleteFile(App + MarkFile);
    RegDeleteValue(HKCU, RunOnce, '{#Id}');
  end;
end;

procedure RemoveEmptyDirs(const Files: TArrayOfString);
var
  I: Integer;
  Dir: String;
begin
  for I := 0 to GetArrayLength(Files) - 1 do
    if Inside(Files[I]) then begin
      Dir := ExtractFileDir(App + Files[I]);
      while (Length(Dir) > Length(App)) and RemoveDir(Dir) do
        Dir := ExtractFileDir(Dir);
    end;
end;

{ Whether the app is open: its exe and DLLs cannot be written then. }
function InUse: Boolean;
var
  Files: TArrayOfString;
  Ext: String;
  I: Integer;
begin
  Result := False;
  Files := ReadList(App + ListFile);
  SetArrayLength(Files, GetArrayLength(Files) + 1);
  Files[GetArrayLength(Files) - 1] := Exe;
  for I := 0 to GetArrayLength(Files) - 1 do begin
    Ext := Lowercase(ExtractFileExt(Files[I]));
    if ((Ext = '.exe') or (Ext = '.dll')) and Inside(Files[I]) and FileExists(App + Files[I]) then
      try
        TFileStream.Create(App + Files[I], fmOpenReadWrite or fmShareDenyNone).Free;
      except
        Log('In use: ' + Files[I]);
        Result := True;
        Exit;
      end;
  end;
end;

{ Swaps in the new version, which is fully unpacked by now. }
procedure Swap;
var
  Old, New, All, Mark: TArrayOfString;
  Command, Error: String;
  I: Integer;
begin
  { The app was opened again while unpacking. }
  if InUse then
    RaiseException(CustomMessage('StillRunning'));
  Old := ReadList(App + ListFile);
  New := ReadList(App + '.update\new\' + ListFile);
  All := New;
  SetArrayLength(All, GetArrayLength(New) + GetArrayLength(Old));
  for I := 0 to GetArrayLength(Old) - 1 do
    All[GetArrayLength(New) + I] := Old[I];
  SaveList(App + '.update\old.txt', All);
  SaveList(App + '.update\new.txt', New);
  Command := AddQuotes(ExpandConstant('{srcexe}')) + ' /LANG=' + ActiveLanguage + ' /DIR=' + AddQuotes(RemoveBackslash(App));
  if IsUpdate then
    Command := Command + ' /VERYSILENT /SUPPRESSMSGBOXES /UPDATE=quiet'
  else
    Command := Command + ' /SILENT';
  RegWriteStringValue(HKCU, RunOnce, '{#Id}', Command);
  SetArrayLength(Mark, 1);
  Mark[0] := CustomMessage('Unfinished');
  SaveList(App + MarkFile, Mark);
  try
    { The program itself leaves first and comes last, so a mix of old and new files can never be started. }
    if FileExists(App + Exe) then
      MoveOrFail(App + Exe, App + '.update\old\' + Exe);
    MoveOut(All);
    for I := 0 to GetArrayLength(New) - 1 do
      if New[I] <> Exe then
        MoveOrFail(App + '.update\new\' + New[I], App + New[I]);
    MoveOrFail(App + '.update\new\' + Exe, App + Exe);
  except
    Error := GetExceptionMessage;
    PutBack;
    RaiseException(Error);
  end;
  DeleteFile(App + MarkFile);
  RegDeleteValue(HKCU, RunOnce, '{#Id}');
  Reopen := False;
  RemoveEmptyDirs(Old);
  DelTree(App + '.update', True, True, True);
end;

{ Setup only shows an exception from AfterInstall and goes on to register the app. Closing the wizard, as Cancel does,
  makes it roll back. A hidden wizard cannot be closed, so a quiet update first shows it off the screen. }
procedure SwapIn;
begin
  try
    Swap;
  except
    SuppressibleMsgBox(GetExceptionMessage, mbError, MB_OK, IDOK);
    Failed := True;
    if not WizardForm.Visible then begin
      WizardForm.Left := -32000;
      WizardForm.Visible := True;
    end;
    WizardForm.Close;
  end;
end;

procedure CancelButtonClick(CurPageID: Integer; var Cancel, Confirm: Boolean);
begin
  Confirm := Confirm and not Failed;
end;

{ Waits until the app is closed. When the app started this installer, it is still exiting, so wait a little first. }
function WaitUntilClosed: Boolean;
var
  I: Integer;
begin
  if not IsUninstaller and IsUpdate then
    for I := 1 to 100 do begin
      if not InUse then
        Break;
      Sleep(200);
    end;
  Result := not InUse;
  while not Result and (SuppressibleMsgBox(CustomMessage('StillRunning'), mbError, MB_RETRYCANCEL, IDCANCEL) = IDRETRY) do
    Result := not InUse;
end;

function InitializeSetup: Boolean;
begin
  RegQueryStringValue(HKCU, 'Software\Microsoft\Windows\CurrentVersion\Uninstall\{#Id}_is1', 'Inno Setup: App Path', Registered);
  Result := True;
end;

procedure InitializeWizard;
begin
  { The only page: the install folder and whether to add a desktop shortcut. }
  DesktopIcon := TNewCheckBox.Create(WizardForm);
  DesktopIcon.Parent := WizardForm.SelectDirPage;
  DesktopIcon.Left := WizardForm.DirEdit.Left;
  DesktopIcon.Top := WizardForm.DirEdit.Top + WizardForm.DirEdit.Height + ScaleY(16);
  DesktopIcon.Width := WizardForm.SelectDirPage.Width - DesktopIcon.Left;
  DesktopIcon.Height := ScaleY(20);
  DesktopIcon.Caption := CustomMessage('DesktopIcon');
  DesktopIcon.Checked := (Registered = '') or FileExists(ExpandConstant('{autodesktop}\Lightkiln.lnk'));
end;

procedure CurPageChanged(CurPageID: Integer);
begin
  if CurPageID = wpSelectDir then
    WizardForm.NextButton.Caption := SetupMessage(msgButtonInstall);
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Free, Total: Int64;
begin
  App := AddBackslash(ExpandConstant('{app}'));
  Reopen := WantsReopen;
  if not WaitUntilClosed then begin
    Reopen := False;
    Result := CustomMessage('StillRunning');
  end else if FileExists(App + MarkFile) and not PutBack then
    Result := CustomMessage('CannotRestore')
  else begin
    DelTree(App + '.update', True, True, True);
    if GetSpaceOnDisk64(ExtractFileDrive(App), Free, Total) and (Free < {#StageSize}) then
      Result := FmtMessage(CustomMessage('DiskFull'), ['{#StageMB}']);
  end;
end;

{ If nothing was installed, cleans up and opens the old version again. While update-unfinished.txt exists, .update is
  still needed. }
procedure DeinitializeSetup;
var
  Code: Integer;
begin
  if (App = '') or FileExists(App + MarkFile) then
    Exit;
  DelTree(App + '.update', True, True, True);
  if Reopen and FileExists(App + Exe) then
    Exec(App + Exe, '', App, SW_SHOWNORMAL, ewNoWait, Code);
end;

function InitializeUninstall: Boolean;
begin
  App := AddBackslash(ExpandConstant('{app}'));
  Result := WaitUntilClosed;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Files: TArrayOfString;
  I: Integer;
begin
  if CurUninstallStep <> usUninstall then
    Exit;
  Files := ReadList(App + ListFile);
  for I := 0 to GetArrayLength(Files) - 1 do
    if Inside(Files[I]) then
      DeleteFile(App + Files[I]);
  RemoveEmptyDirs(Files);
end;
