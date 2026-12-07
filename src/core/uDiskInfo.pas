unit uDiskInfo;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, Classes, BaseUnix, Process, fpjson, jsonparser;

type
  TDetectedDisk = record
    Uuid: string;
    LabelName: string;
    FsLabel: string;
    Model: string;
    TotalBytes: Int64;
    HasTotalBytes: Boolean;
    MountPoint: string;
    ScanRootAbs: string;
    RootRelPath: string;
    SourceDevice: string;
  end;

function DetectDiskForPath(const APath: string; const ALabelOverride: string = ''): TDetectedDisk;
function RunProcessCapture(const AExe: string; const AArgs: array of string;
  out AStdout: string; out AExitCode: Integer): Boolean;

implementation

function RunProcessCapture(const AExe: string; const AArgs: array of string;
  out AStdout: string; out AExitCode: Integer): Boolean;
var
  P: TProcess;
  I: Integer;
  OutStream: TMemoryStream;
  Buf: array[0..4095] of Byte;
  BytesRead: LongInt;
begin
  Result := False;
  AStdout := '';
  AExitCode := -1;

  P := TProcess.Create(nil);
  OutStream := TMemoryStream.Create;
  try
    P.Executable := AExe;
    for I := Low(AArgs) to High(AArgs) do
      P.Parameters.Add(AArgs[I]);
    P.Options := [poUsePipes];
    try
      P.Execute;
    except
      Exit(False);
    end;

    while P.Running or (P.Output.NumBytesAvailable > 0) do
    begin
      BytesRead := P.Output.Read(Buf, SizeOf(Buf));
      if BytesRead > 0 then
        OutStream.WriteBuffer(Buf, BytesRead)
      else
        Sleep(5);
    end;

    P.WaitOnExit;
    AExitCode := P.ExitStatus;
    if OutStream.Size > 0 then
    begin
      SetLength(AStdout, OutStream.Size);
      OutStream.Position := 0;
      OutStream.ReadBuffer(AStdout[1], OutStream.Size);
    end;
    Result := True;
  finally
    OutStream.Free;
    P.Free;
  end;
end;

function StripTrailingSlash(const APath: string): string;
begin
  Result := APath;
  while (Length(Result) > 1) and (Result[Length(Result)] = DirectorySeparator) do
    Delete(Result, Length(Result), 1);
end;

function StripBindMountSuffix(const ASource: string): string;
var
  BracketPos: Integer;
begin
  Result := Trim(ASource);
  BracketPos := Pos('[', Result);
  if BracketPos > 1 then
    Result := Copy(Result, 1, BracketPos - 1);
end;

function ReadMarkerUuid(const ADir: string): string;
var
  MarkerPath: string;
  SL: TStringList;
begin
  Result := '';
  MarkerPath := IncludeTrailingPathDelimiter(ADir) + '.pascatalog-id';
  if FileExists(MarkerPath) then
  begin
    SL := TStringList.Create;
    try
      SL.LoadFromFile(MarkerPath);
      if SL.Count > 0 then
        Result := Trim(SL[0]);
    finally
      SL.Free;
    end;
  end;
end;

function FindSymlinkTargetMatch(const ASymlinkDir, ADevBaseName: string): string;
var
  SR: TSearchRec;
  LinkTarget, TargetBase: string;
begin
  Result := '';
  if not DirectoryExists(ASymlinkDir) then
    Exit;
  if FindFirst(IncludeTrailingPathDelimiter(ASymlinkDir) + '*', faAnyFile, SR) = 0 then
  begin
    try
      repeat
        if (SR.Name = '.') or (SR.Name = '..') then
          Continue;
        LinkTarget := fpReadLink(IncludeTrailingPathDelimiter(ASymlinkDir) + SR.Name);
        if LinkTarget <> '' then
        begin
          TargetBase := ExtractFileName(LinkTarget);
          if TargetBase = ADevBaseName then
          begin
            Result := SR.Name;
            Break;
          end;
        end;
      until FindNext(SR) <> 0;
    finally
      FindClose(SR);
    end;
  end;
end;

function ParentBlockDevName(const ADevName: string): string;
var
  I: Integer;
begin
  Result := ADevName;
  // Handle nvme0n1p1 / mmcblk0p1 -> strip p<digits>
  I := Length(Result);
  while (I > 0) and (Result[I] in ['0'..'9']) do
    Dec(I);
  if (I > 1) and (Result[I] = 'p') and (Result[I - 1] in ['0'..'9']) then
  begin
    Result := Copy(Result, 1, I - 1);
    Exit;
  end;
  // Handle sda1 / sdc1 -> strip trailing digits
  if I < Length(Result) then
    Result := Copy(Result, 1, I);
end;

function JsonGetString(const AObj: TJSONObject; const AKey: string): string;
var
  D: TJSONData;
begin
  Result := '';
  D := AObj.Find(AKey);
  if (D <> nil) and (not D.IsNull) then
    Result := Trim(D.AsString);
end;

function JsonGetInt64(const AObj: TJSONObject; const AKey: string; out AVal: Int64): Boolean;
var
  D: TJSONData;
begin
  Result := False;
  AVal := 0;
  D := AObj.Find(AKey);
  if (D <> nil) and (not D.IsNull) then
  begin
    try
      AVal := D.AsInt64;
      Result := True;
    except
      Result := False;
    end;
  end;
end;

procedure QueryFindmnt(const AScanPath: string; var ADisk: TDetectedDisk);
var
  OutStr, TargetVal, SrcVal, UuidVal, LabelVal: string;
  ExitCode: Integer;
  RootData, FsObj: TJSONData;
  Filesystems: TJSONArray;
begin
  if not RunProcessCapture('findmnt', ['-J', '-T', AScanPath, '-o', 'TARGET,SOURCE,UUID,LABEL'], OutStr, ExitCode) then
    Exit;
  if (ExitCode <> 0) or (Trim(OutStr) = '') then
    Exit;

  try
    RootData := GetJSON(OutStr);
    try
      if not (RootData is TJSONObject) then
        Exit;
      Filesystems := TJSONObject(RootData).Get('filesystems', TJSONArray(nil));
      if (Filesystems = nil) or (Filesystems.Count = 0) then
        Exit;
      FsObj := Filesystems.Items[0];
      if not (FsObj is TJSONObject) then
        Exit;

      TargetVal := JsonGetString(TJSONObject(FsObj), 'target');
      if TargetVal <> '' then
        ADisk.MountPoint := StripTrailingSlash(TargetVal);
      SrcVal := JsonGetString(TJSONObject(FsObj), 'source');
      if SrcVal <> '' then
        ADisk.SourceDevice := StripBindMountSuffix(SrcVal);
      UuidVal := JsonGetString(TJSONObject(FsObj), 'uuid');
      if UuidVal <> '' then
        ADisk.Uuid := UuidVal;
      LabelVal := JsonGetString(TJSONObject(FsObj), 'label');
      if LabelVal <> '' then
        ADisk.FsLabel := LabelVal;
    finally
      RootData.Free;
    end;
  except
    // Ignore malformed JSON from external tool and fall back gracefully
  end;
end;

procedure QueryLsblk(const ASourceDev: string; var ADisk: TDetectedDisk);
var
  OutStr, DevPath, ParentDevPath, ModelVal: string;
  ExitCode, I: Integer;
  SizeVal: Int64;
  RootData: TJSONData;
  Devs: TJSONArray;
  Obj: TJSONObject;
begin
  if Pos('/dev/', ASourceDev) <> 1 then
    Exit;
  if not RunProcessCapture('lsblk', ['-J', '-b', '-o', 'PATH,UUID,LABEL,MODEL,SIZE'], OutStr, ExitCode) then
    Exit;
  if (ExitCode <> 0) or (Trim(OutStr) = '') then
    Exit;

  ParentDevPath := '/dev/' + ParentBlockDevName(ExtractFileName(ASourceDev));
  try
    RootData := GetJSON(OutStr);
    try
      if not (RootData is TJSONObject) then
        Exit;
      Devs := TJSONObject(RootData).Get('blockdevices', TJSONArray(nil));
      if Devs = nil then
        Exit;

      for I := 0 to Devs.Count - 1 do
      begin
        if not (Devs.Items[I] is TJSONObject) then
          Continue;
        Obj := TJSONObject(Devs.Items[I]);
        DevPath := JsonGetString(Obj, 'path');
        if DevPath = ASourceDev then
        begin
          if ADisk.Uuid = '' then
            ADisk.Uuid := JsonGetString(Obj, 'uuid');
          if ADisk.FsLabel = '' then
            ADisk.FsLabel := JsonGetString(Obj, 'label');
          if ADisk.Model = '' then
            ADisk.Model := JsonGetString(Obj, 'model');
          if (not ADisk.HasTotalBytes) and JsonGetInt64(Obj, 'size', SizeVal) and (SizeVal > 0) then
          begin
            ADisk.TotalBytes := SizeVal;
            ADisk.HasTotalBytes := True;
          end;
        end
        else if (DevPath = ParentDevPath) and (ADisk.Model = '') then
        begin
          ModelVal := JsonGetString(Obj, 'model');
          if ModelVal <> '' then
            ADisk.Model := ModelVal;
        end;
      end;
    finally
      RootData.Free;
    end;
  except
    // Ignore malformed JSON
  end;
end;

function DetectDiskForPath(const APath: string; const ALabelOverride: string): TDetectedDisk;
var
  AbsPath, DevBase, MarkerId, RelPart: string;
begin
  Result := Default(TDetectedDisk);
  AbsPath := StripTrailingSlash(ExpandFileName(APath));
  Result.ScanRootAbs := AbsPath;
  Result.MountPoint := AbsPath;
  Result.RootRelPath := '';

  // 1. Check for explicit .pascatalog-id marker in the target directory
  MarkerId := ReadMarkerUuid(AbsPath);

  // 2. Query mount and block device metadata
  QueryFindmnt(AbsPath, Result);
  if Result.SourceDevice <> '' then
    QueryLsblk(Result.SourceDevice, Result);

  // 3. Fallback to /dev/disk/by-uuid and /dev/disk/by-label (works even when lsblk hides UUIDs)
  if Pos('/dev/', Result.SourceDevice) = 1 then
  begin
    DevBase := ExtractFileName(Result.SourceDevice);
    if Result.Uuid = '' then
      Result.Uuid := FindSymlinkTargetMatch('/dev/disk/by-uuid', DevBase);
    if Result.FsLabel = '' then
      Result.FsLabel := FindSymlinkTargetMatch('/dev/disk/by-label', DevBase);
  end;

  // 4. Compute RootRelPath if ScanRootAbs is nested inside MountPoint
  if (Result.MountPoint <> '') and (AbsPath = Result.MountPoint) then
    Result.RootRelPath := ''
  else if (Result.MountPoint = '/') and (Length(AbsPath) > 1) and (AbsPath[1] = '/') then
    Result.RootRelPath := Copy(AbsPath, 2, Length(AbsPath) - 1)
  else if (Result.MountPoint <> '') and
          (Pos(IncludeTrailingPathDelimiter(Result.MountPoint), AbsPath) = 1) then
  begin
    RelPart := Copy(AbsPath, Length(IncludeTrailingPathDelimiter(Result.MountPoint)) + 1, Length(AbsPath));
    Result.RootRelPath := RelPart;
  end
  else
  begin
    // Bind mount or virtual path where findmnt target differs from visible path
    Result.MountPoint := AbsPath;
    Result.RootRelPath := '';
  end;

  // 5. Final UUID precedence: .pascatalog-id marker > filesystem UUID > path fallback
  if MarkerId <> '' then
  begin
    Result.Uuid := MarkerId;
    Result.MountPoint := AbsPath;
    Result.RootRelPath := '';
  end
  else if Result.Uuid = '' then
  begin
    Result.Uuid := 'dir:' + AbsPath;
    Result.MountPoint := AbsPath;
    Result.RootRelPath := '';
  end;

  // 6. Choose user-friendly label
  if Trim(ALabelOverride) <> '' then
    Result.LabelName := Trim(ALabelOverride)
  else if Result.FsLabel <> '' then
    Result.LabelName := Result.FsLabel
  else if ExtractFileName(Result.MountPoint) <> '' then
    Result.LabelName := ExtractFileName(Result.MountPoint)
  else
    Result.LabelName := Result.Uuid;
end;

end.
