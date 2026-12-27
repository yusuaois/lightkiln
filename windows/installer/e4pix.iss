; e4pix 的 Windows 安装包，scripts/build_windows_installer.ps1 编译。新装和更新都用它：应用里点了重启更新时带
; /UPDATE=1，装完重新打开应用；退出应用时顺便装的带 /UPDATE=quiet，不打开、不出窗口，装不了就不装。
;
; 换文件分两步：先把新版全部解到 {app}\.update\new；再把旧文件改名挪进 .update\old、新文件改名挪出来，挪完才删旧的。
; 解压时出错，旧版没有动过；挪的时候出错，挪回去。挪到一半进程没了：{app} 里留着 update-unfinished.txt，
; 再运行一次安装包（断电的，下次登录时自己运行）先挪回去，再重新装。
;
; 装了哪些文件记在 e4pix-files.txt 里（便携包里也有）：更新、卸载只动里面列的，文件夹里别的东西不碰。
;
; 应用里更新时，文件夹是登记过的就照常登记；没有登记过的是便携版，只换文件，不登记、不建快捷方式、不写卸载程序

#if !defined(Version) || !defined(Stage) || !defined(StageSize)
  #error 要用 /DVersion=3.0.0 /DStage=<程序文件夹> /DStageSize=<字节数> 编译
#endif
; Windows 的文件版本只收数字：3.0.0-rc.1 → 3.0.0
#define Numbers Copy(Version, 1, Pos("-", Version + "-") - 1)
#define StageMB Str(Int(StageSize) / 1048576 + 1)
#define Id "com.yusuaois.e4pix"
#define Url "https://github.com/yusuaois/e4pix"

[Setup]
AppId={#Id}
AppName=e4pix
AppVersion={#Version}
AppVerName=e4pix {#Version}
AppPublisher=yusuaois
AppPublisherURL={#Url}
AppSupportURL={#Url}/issues
AppUpdatesURL={#Url}/releases
VersionInfoVersion={#Numbers}
DefaultDirName={autopf}\e4pix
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
Uninstallable=not IsPortable
UninstallDisplayName=e4pix
UninstallDisplayIcon={app}\e4pix.exe
SetupIconFile=..\runner\resources\app_icon.ico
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
en.StillRunning=e4pix is running. Close it and try again.
zh.StillRunning=e4pix 正在运行。请关闭后重试。
en.DiskFull=Not enough disk space. At least %1 MB is required.
zh.DiskFull=磁盘空间不足，至少需要 %1 MB。
en.CannotReplace=Unable to replace the file:%n%1%n%nInstallation canceled. No changes were made.
zh.CannotReplace=无法替换文件：%n%1%n%n安装已取消，未进行任何更改。
en.CannotRestore=The previous update did not finish and some files are in use. Restart your computer and run this installer again.
zh.CannotRestore=上次更新未完成，且部分文件被占用。请重启电脑后重新运行安装程序。
en.Unfinished=The e4pix update did not finish. Run the installer again to repair it. Settings, presets and photo edits are not affected.%nDownload: {#Url}/releases
zh.Unfinished=e4pix 更新未完成。请重新运行安装程序进行修复，设置、预设和照片编辑不受影响。%n下载地址：{#Url}/releases

[Files]
Source: "{#Stage}\*"; DestDir: "{app}\.update\new"; Excludes: "\e4pix-files.txt"; Flags: recursesubdirs ignoreversion uninsneveruninstall
; 清单放在最后：它解好了，新版就全了
Source: "{#Stage}\e4pix-files.txt"; DestDir: "{app}\.update\new"; Flags: ignoreversion uninsneveruninstall; AfterInstall: SwapIn

[Icons]
Name: "{autoprograms}\e4pix"; Filename: "{app}\e4pix.exe"; Check: not IsUpdate
Name: "{autodesktop}\e4pix"; Filename: "{app}\e4pix.exe"; Check: WantsDesktopIcon

[Run]
Filename: "{app}\e4pix.exe"; Description: "{cm:LaunchProgram,e4pix}"; Flags: nowait postinstall skipifsilent
Filename: "{app}\e4pix.exe"; Flags: nowait; Check: WantsReopen

[UninstallDelete]
Type: filesandordirs; Name: "{app}\.update"
Type: files; Name: "{app}\update-unfinished.txt"

[Code]
const
  Exe = 'e4pix.exe';
  ListFile = 'e4pix-files.txt';
  MarkFile = 'update-unfinished.txt';
  RunOnce = 'Software\Microsoft\Windows\CurrentVersion\RunOnce';

var
  App: String; // 装到的文件夹，带末尾的反斜杠
  Registered: String; // 登记过的文件夹，没有装过时为空
  DesktopIcon: TNewCheckBox;
  Reopen: Boolean;
  Failed: Boolean; // 没换成，正在退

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

{ 清单里的一行指到这个文件夹里的一个文件 }
function Inside(const Name: String): Boolean;
begin
  Result := (Name <> '') and (Pos(':', Name) = 0) and (Pos('..', Name) = 0) and (Name[1] <> '\');
end;

{ 改名。刚写好的文件常被杀毒软件占着一小会儿，多试几次 }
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

{ 挪回去：新的先回 new，全回去了再放回旧的。每一步都是改名，停在哪里都能再来一遍 }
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
  { 从这里起，放回来的都是旧的，不能再当成新的挪走 }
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

{ 程序开着时，它的 exe、DLL 写不了 }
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

{ 新版解全了：换上去 }
procedure Swap;
var
  Old, New, All, Mark: TArrayOfString;
  Command, Error: String;
  I: Integer;
begin
  { 解压的这一会儿里又打开了 }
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
    { 程序最先挪走、最后放回来：换到一半时打不开一个新旧混着的 }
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

{ AfterInstall 里抛出去的错误只会提示一下，照样往下登记；当成点了取消，才会撤销 }
procedure SwapIn;
begin
  try
    Swap;
  except
    SuppressibleMsgBox(GetExceptionMessage, mbError, MB_OK, IDOK);
    Failed := True;
    WizardForm.Close;
  end;
end;

procedure CancelButtonClick(CurPageID: Integer; var Cancel, Confirm: Boolean);
begin
  Confirm := Confirm and not Failed;
end;

{ 等程序关掉。从应用里来的先等一会儿：它正在退 }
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
  { 只有一页：装在哪里、要不要桌面快捷方式 }
  DesktopIcon := TNewCheckBox.Create(WizardForm);
  DesktopIcon.Parent := WizardForm.SelectDirPage;
  DesktopIcon.Left := WizardForm.DirEdit.Left;
  DesktopIcon.Top := WizardForm.DirEdit.Top + WizardForm.DirEdit.Height + ScaleY(16);
  DesktopIcon.Width := WizardForm.SelectDirPage.Width - DesktopIcon.Left;
  DesktopIcon.Height := ScaleY(20);
  DesktopIcon.Caption := CustomMessage('DesktopIcon');
  DesktopIcon.Checked := (Registered = '') or FileExists(ExpandConstant('{autodesktop}\e4pix.lnk'));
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

{ 没有装上：收拾干净，把旧版重新打开。有 update-unfinished.txt 时 .update 里的还要用 }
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
