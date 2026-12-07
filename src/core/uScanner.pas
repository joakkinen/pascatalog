unit uScanner;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, Classes, BaseUnix, uTypes, uDiskInfo, uDatabase, uHash, uMediaProbe;

type
  TScanPhase = (spDiscovering, spScanning);

  TScanProgressInfo = record
    Phase: TScanPhase;
    ProcessedFiles: Int64;
    TotalFiles: Int64;
    ProcessedBytes: Int64;
    TotalBytes: Int64;
    CurrentFile: string;
  end;

  TScanProgressCallback = procedure(const AInfo: TScanProgressInfo; AUserData: Pointer);

  TScanOptions = record
    RootPath: string;
    LabelOverride: string;
    ComputeHash: Boolean;
    ExtractMeta: Boolean;
    IncludeHidden: Boolean;
    ShowProgress: Boolean;
    OnProgress: TScanProgressCallback;
    ProgressUserData: Pointer;
  end;

  TScanSummary = record
    DiskId: Int64;
    ScanId: Int64;
    DiskUuid: string;
    DiskLabel: string;
    MountPoint: string;
    RootRelPath: string;
    FilesSeen: Int64;
    FilesAdded: Int64;
    FilesUpdated: Int64;
    FilesUnchanged: Int64;
    FilesRestored: Int64;
    FilesDeleted: Int64;
    HashedFiles: Int64;
    MetaExtracted: Int64;
    TotalBytesSeen: Int64;
    ErrorCount: Int64;
  end;

function ClassifyExtension(const AExtNoDot: string): TMediaType;
function ExecuteScan(const ADb: TPasCatalogDb; const AOpts: TScanOptions): TScanSummary;

implementation

const
  BATCH_COMMIT_SIZE = 10000;

type
  TCollectedFile = record
    FullPath: string;
    Filename: string;
    SizeBytes: Int64;
    MtimeUnix: Int64;
  end;

  TCollectedFileArray = array of TCollectedFile;

function ClassifyExtension(const AExtNoDot: string): TMediaType;
var
  E: string;
begin
  E := LowerCase(AExtNoDot);
  if (E = 'jpg') or (E = 'jpeg') or (E = 'png') or (E = 'gif') or (E = 'webp') or
     (E = 'heic') or (E = 'heif') or (E = 'tif') or (E = 'tiff') or (E = 'bmp') or
     (E = 'raw') or (E = 'cr2') or (E = 'cr3') or (E = 'nef') or (E = 'arw') or
     (E = 'dng') or (E = 'orf') or (E = 'rw2') or (E = 'avif') or (E = 'svg') then
    Exit(mtImage);

  if (E = 'mp4') or (E = 'mkv') or (E = 'avi') or (E = 'mov') or (E = 'wmv') or
     (E = 'flv') or (E = 'webm') or (E = 'm4v') or (E = 'mpg') or (E = 'mpeg') or
     (E = 'ts') or (E = 'mts') or (E = 'm2ts') or (E = '3gp') or (E = 'vob') then
    Exit(mtVideo);

  if (E = 'mp3') or (E = 'flac') or (E = 'wav') or (E = 'aac') or (E = 'ogg') or
     (E = 'opus') or (E = 'm4a') or (E = 'wma') or (E = 'alac') or (E = 'aiff') or
     (E = 'ape') then
    Exit(mtAudio);

  Result := mtOther;
end;

function ShouldSkipEntry(const AName: string; const AIncludeHidden: Boolean): Boolean;
begin
  if (AName = '.') or (AName = '..') then
    Exit(True);
  if (AName = '.pascatalog-id') or (AName = '$RECYCLE.BIN') or
     (AName = 'System Volume Information') or (Pos('.Trash', AName) = 1) then
    Exit(True);
  if (not AIncludeHidden) and (Length(AName) > 0) and (AName[1] = '.') then
    Exit(True);
  Result := False;
end;

function ExtractExtNoDot(const AFilename: string): string;
var
  RawExt: string;
begin
  RawExt := ExtractFileExt(AFilename);
  if (Length(RawExt) > 0) and (RawExt[1] = '.') then
    Delete(RawExt, 1, 1);
  Result := LowerCase(RawExt);
end;

function ComputeRelativePath(const AMountPoint, AAbsPath: string): string;
var
  Prefix: string;
begin
  if AMountPoint = '/' then
  begin
    if (Length(AAbsPath) > 1) and (AAbsPath[1] = '/') then
      Result := Copy(AAbsPath, 2, Length(AAbsPath) - 1)
    else
      Result := AAbsPath;
    Exit;
  end;

  Prefix := IncludeTrailingPathDelimiter(AMountPoint);
  if AAbsPath = AMountPoint then
    Result := ''
  else if Pos(Prefix, AAbsPath) = 1 then
    Result := Copy(AAbsPath, Length(Prefix) + 1, Length(AAbsPath))
  else
    Result := AAbsPath;
end;

procedure CollectFiles(const ARootDir: string; const AIncludeHidden: Boolean;
  const AOnProgress: TScanProgressCallback; AUserData: Pointer;
  out AFiles: TCollectedFileArray; out ATotalBytes, AErrorCount: Int64);
var
  DirQueue: TStringList;
  CurrentDir, FullPath: string;
  SR: TSearchRec;
  St: Stat;
  Count, Capacity: Int64;
  Info: TScanProgressInfo;
begin
  AFiles := nil;
  ATotalBytes := 0;
  AErrorCount := 0;
  Count := 0;
  Capacity := 0;

  DirQueue := TStringList.Create;
  try
    DirQueue.Add(ARootDir);
    while DirQueue.Count > 0 do
    begin
      CurrentDir := DirQueue[DirQueue.Count - 1];
      DirQueue.Delete(DirQueue.Count - 1);

      if FindFirst(IncludeTrailingPathDelimiter(CurrentDir) + '*', faAnyFile, SR) = 0 then
      begin
        try
          repeat
            if ShouldSkipEntry(SR.Name, AIncludeHidden) then
              Continue;

            FullPath := IncludeTrailingPathDelimiter(CurrentDir) + SR.Name;
            if fpLstat(FullPath, St) <> 0 then
            begin
              Inc(AErrorCount);
              Continue;
            end;

            if fpS_ISLNK(St.st_mode) then
              Continue;

            if fpS_ISDIR(St.st_mode) then
            begin
              DirQueue.Add(FullPath);
              Continue;
            end;

            if not fpS_ISREG(St.st_mode) then
              Continue;

            if Count >= Capacity then
            begin
              if Capacity = 0 then
                Capacity := 256
              else
                Capacity := Capacity * 2;
              SetLength(AFiles, Capacity);
            end;

            AFiles[Count].FullPath := FullPath;
            AFiles[Count].Filename := SR.Name;
            AFiles[Count].SizeBytes := St.st_size;
            AFiles[Count].MtimeUnix := St.st_mtime;
            Inc(Count);
            Inc(ATotalBytes, St.st_size);

            if Assigned(AOnProgress) and ((Count mod 64) = 0) then
            begin
              Info.Phase := spDiscovering;
              Info.ProcessedFiles := Count;
              Info.TotalFiles := Count;
              Info.ProcessedBytes := ATotalBytes;
              Info.TotalBytes := ATotalBytes;
              Info.CurrentFile := SR.Name;
              AOnProgress(Info, AUserData);
            end;
          until FindNext(SR) <> 0;
        finally
          FindClose(SR);
        end;
      end;
    end;

    SetLength(AFiles, Count);
    if Assigned(AOnProgress) then
    begin
      Info.Phase := spDiscovering;
      Info.ProcessedFiles := Count;
      Info.TotalFiles := Count;
      Info.ProcessedBytes := ATotalBytes;
      Info.TotalBytes := ATotalBytes;
      Info.CurrentFile := '';
      AOnProgress(Info, AUserData);
    end;
  finally
    DirQueue.Free;
  end;
end;

function ExecuteScan(const ADb: TPasCatalogDb; const AOpts: TScanOptions): TScanSummary;
var
  Disk: TDetectedDisk;
  NowStr: string;
  ExistingMap: TExistingFilesMap;
  DirQueue: TStringList;
  CurrentDir: string;
  SR: TSearchRec;
  St: Stat;
  Collected: TCollectedFileArray;
  UseProgressPass: Boolean;
  TotalFilesToScan, TotalBytesToScan, DiscoverErrors, I: Int64;
  OpsInTx: Integer;

  procedure ProcessSingleFile(const AFullPath, AFilename: string;
    const ASizeBytes, AMtimeUnix: Int64);
  var
    RelPath, DirPath, ExtStr, PartialH, FullH, HashAlgo: string;
    MediaType: TMediaType;
    Existing: TExistingFileEntry;
    FoundExisting, Changed, NeedHash, NeedMeta: Boolean;
    FileId: Int64;
    Meta: TMediaMetaRecord;
    PInfo: TScanProgressInfo;
  begin
    Inc(Result.FilesSeen);
    Inc(Result.TotalBytesSeen, ASizeBytes);

    RelPath := ComputeRelativePath(Disk.MountPoint, AFullPath);
    DirPath := ExtractFileDir(RelPath);
    ExtStr := ExtractExtNoDot(AFilename);
    MediaType := ClassifyExtension(ExtStr);

    FoundExisting := ExistingMap.TryGetValue(RelPath, Existing);
    Changed := (not FoundExisting) or
               (Existing.SizeBytes <> ASizeBytes) or
               (Existing.MtimeUnix <> AMtimeUnix);

    NeedHash := AOpts.ComputeHash and (Changed or (not Existing.HasHash));
    NeedMeta := AOpts.ExtractMeta and (MediaType <> mtOther) and
                (Changed or (not Existing.HasMeta));

    PartialH := '';
    FullH := '';
    HashAlgo := '';
    if NeedHash then
    begin
      try
        PartialH := ComputePartialSha1(AFullPath, ASizeBytes);
        FullH := ComputeFullSha1(AFullPath);
        HashAlgo := 'sha1';
        Inc(Result.HashedFiles);
      except
        Inc(Result.ErrorCount);
        PartialH := '';
        FullH := '';
        HashAlgo := '';
      end;
    end;

    if not FoundExisting then
    begin
      FileId := ADb.InsertFile(
        Result.DiskId, Result.ScanId,
        RelPath, DirPath, AFilename, ExtStr, MediaType,
        ASizeBytes, AMtimeUnix,
        PartialH, FullH, HashAlgo, NowStr
      );
      Inc(Result.FilesAdded);
    end
    else if Changed or NeedHash then
    begin
      FileId := Existing.Id;
      ADb.UpdateFile(
        FileId, Result.ScanId,
        MediaType, ASizeBytes, AMtimeUnix,
        NeedHash, PartialH, FullH, HashAlgo, NowStr
      );
      if Changed then
        Inc(Result.FilesUpdated)
      else if not Existing.IsPresent then
        Inc(Result.FilesRestored)
      else
        Inc(Result.FilesUnchanged);
    end
    else
    begin
      FileId := Existing.Id;
      ADb.TouchFileScan(FileId, Result.ScanId, not Existing.IsPresent, NowStr);
      if not Existing.IsPresent then
        Inc(Result.FilesRestored)
      else
        Inc(Result.FilesUnchanged);
    end;

    if NeedMeta then
    begin
      if ProbeMediaFile(AFullPath, MediaType, Meta) then
      begin
        ADb.UpsertMediaMeta(FileId, Meta, NowStr);
        Inc(Result.MetaExtracted);
      end;
    end;

    if Assigned(AOpts.OnProgress) then
    begin
      PInfo.Phase := spScanning;
      PInfo.ProcessedFiles := Result.FilesSeen;
      PInfo.TotalFiles := TotalFilesToScan;
      PInfo.ProcessedBytes := Result.TotalBytesSeen;
      PInfo.TotalBytes := TotalBytesToScan;
      PInfo.CurrentFile := AFilename;
      AOpts.OnProgress(PInfo, AOpts.ProgressUserData);
    end;

    Inc(OpsInTx);
    if OpsInTx >= BATCH_COMMIT_SIZE then
    begin
      ADb.Transaction.Commit;
      ADb.Transaction.StartTransaction;
      OpsInTx := 0;
    end;
  end;

begin
  Result := Default(TScanSummary);

  if not DirectoryExists(AOpts.RootPath) then
    raise Exception.CreateFmt('La ruta "%s" no existe o no es un directorio.', [AOpts.RootPath]);

  NowStr := UtcNowIso8601;
  Disk := DetectDiskForPath(AOpts.RootPath, AOpts.LabelOverride);

  Result.DiskUuid := Disk.Uuid;
  Result.DiskLabel := Disk.LabelName;
  Result.MountPoint := Disk.MountPoint;
  Result.RootRelPath := Disk.RootRelPath;

  Result.DiskId := ADb.UpsertDisk(Disk, Trim(AOpts.LabelOverride) <> '', NowStr);
  Result.ScanId := ADb.StartScan(Result.DiskId, Disk.RootRelPath, NowStr);

  UseProgressPass := AOpts.ShowProgress or Assigned(AOpts.OnProgress);
  Collected := nil;
  TotalFilesToScan := 0;
  TotalBytesToScan := 0;

  if UseProgressPass then
  begin
    CollectFiles(
      Disk.ScanRootAbs, AOpts.IncludeHidden,
      AOpts.OnProgress, AOpts.ProgressUserData,
      Collected, TotalBytesToScan, DiscoverErrors
    );
    TotalFilesToScan := Length(Collected);
    Result.ErrorCount := DiscoverErrors;
  end;

  ExistingMap := ADb.LoadExistingFilesMap(Result.DiskId, Disk.RootRelPath);
  DirQueue := TStringList.Create;
  try
    OpsInTx := 0;
    ADb.Transaction.StartTransaction;
    try
      if UseProgressPass then
      begin
        for I := 0 to High(Collected) do
          ProcessSingleFile(
            Collected[I].FullPath, Collected[I].Filename,
            Collected[I].SizeBytes, Collected[I].MtimeUnix
          );
      end
      else
      begin
        DirQueue.Add(Disk.ScanRootAbs);
        while DirQueue.Count > 0 do
        begin
          CurrentDir := DirQueue[DirQueue.Count - 1];
          DirQueue.Delete(DirQueue.Count - 1);

          if FindFirst(IncludeTrailingPathDelimiter(CurrentDir) + '*', faAnyFile, SR) = 0 then
          begin
            try
              repeat
                if ShouldSkipEntry(SR.Name, AOpts.IncludeHidden) then
                  Continue;

                if fpLstat(IncludeTrailingPathDelimiter(CurrentDir) + SR.Name, St) <> 0 then
                begin
                  Inc(Result.ErrorCount);
                  Continue;
                end;

                if fpS_ISLNK(St.st_mode) then
                  Continue;

                if fpS_ISDIR(St.st_mode) then
                begin
                  DirQueue.Add(IncludeTrailingPathDelimiter(CurrentDir) + SR.Name);
                  Continue;
                end;

                if not fpS_ISREG(St.st_mode) then
                  Continue;

                ProcessSingleFile(
                  IncludeTrailingPathDelimiter(CurrentDir) + SR.Name,
                  SR.Name, St.st_size, St.st_mtime
                );
              until FindNext(SR) <> 0;
            finally
              FindClose(SR);
            end;
          end;
        end;
      end;

      Result.FilesDeleted := ADb.MarkMissingFiles(
        Result.DiskId, Result.ScanId, Disk.RootRelPath, NowStr
      );
      ADb.FinishScan(
        Result.ScanId, Result.DiskId,
        Result.FilesSeen, Result.FilesAdded, Result.FilesUpdated, Result.FilesDeleted,
        'completed', UtcNowIso8601
      );
      ADb.Transaction.Commit;
    except
      if ADb.Transaction.Active then
        ADb.Transaction.Rollback;
      ADb.FinishScan(
        Result.ScanId, Result.DiskId,
        Result.FilesSeen, Result.FilesAdded, Result.FilesUpdated, 0,
        'aborted', UtcNowIso8601
      );
      raise;
    end;
  finally
    DirQueue.Free;
    ExistingMap.Free;
  end;
end;

end.
