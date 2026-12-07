unit uDbTests;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, Classes, BaseUnix, fpcunit, testregistry, sqldb,
  uTypes, uSchema, uDatabase, uCli, uScanner, uHash;

type
  TDatabaseTests = class(TTestCase)
  private
    FDbPath: string;
    FDb: TPasCatalogDb;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure TestInitSchemaAndIdempotency;
    procedure TestFts5SyncAndSoftDeleteStats;
    procedure TestFindFilesAndFilters;
    procedure TestFindDuplicatesModesAndCrossDisk;
  end;

  TScannerTests = class(TTestCase)
  private
    FDbPath: string;
    FScanDir: string;
    FDb: TPasCatalogDb;
    procedure WriteTestFile(const ARelPath, AContent: string);
    procedure RemoveDirRecursive(const ADir: string);
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure TestScanIncrementalHashAndSoftDelete;
    procedure TestScanSubfolderScopesMissingFiles;
    procedure TestScanUtf8PathsRescan;
    procedure TestScanProgressCallback;
    procedure TestPartialAndFullHashLargeBuffer;
  end;

  TCliTests = class(TTestCase)
  published
    procedure TestParseCliArgsValid;
    procedure TestParseCliArgsErrors;
  end;

implementation

procedure TDatabaseTests.SetUp;
begin
  FDbPath := GetTempDir(False) + 'pascatalog_test_' + IntToStr(GetProcessID) + '.db';
  if FileExists(FDbPath) then
    DeleteFile(FDbPath);
  FDb := TPasCatalogDb.Create(FDbPath);
  FDb.Open(True);
  FDb.InitSchema;
end;

procedure TDatabaseTests.TearDown;
begin
  FDb.Free;
  if FileExists(FDbPath) then DeleteFile(FDbPath);
  if FileExists(FDbPath + '-wal') then DeleteFile(FDbPath + '-wal');
  if FileExists(FDbPath + '-shm') then DeleteFile(FDbPath + '-shm');
end;

procedure TDatabaseTests.TestInitSchemaAndIdempotency;
begin
  AssertEquals('Schema version should be 1', CURRENT_SCHEMA_VERSION, FDb.GetSchemaVersion);
  FDb.InitSchema;
  AssertEquals('Schema version remains 1', CURRENT_SCHEMA_VERSION, FDb.GetSchemaVersion);
end;

procedure TDatabaseTests.TestFts5SyncAndSoftDeleteStats;
var
  Q: TSQLQuery;
  Disks: TDiskArray;
  Stats: TCatalogStats;
begin
  FDb.Transaction.StartTransaction;
  try
    FDb.Connection.ExecuteDirect(
      'INSERT INTO disks(uuid, label, first_seen_at) ' +
      'VALUES (''uuid-1111'', ''FotosExterno'', ''2026-12-06T22:00:00Z'');'
    );
    FDb.Connection.ExecuteDirect(
      'INSERT INTO files(disk_id, rel_path, dir_path, filename, ext, media_type, size_bytes, mtime_unix, is_present, created_at, updated_at) ' +
      'VALUES (1, ''2025/Viaje/playa_atardecer.jpg'', ''2025/Viaje'', ''playa_atardecer.jpg'', ''jpg'', ''image'', 2048, 1700000000, 1, ''2026-12-06T22:00:00Z'', ''2026-12-06T22:00:00Z'');'
    );
    FDb.Connection.ExecuteDirect(
      'INSERT INTO files(disk_id, rel_path, dir_path, filename, ext, media_type, size_bytes, mtime_unix, is_present, created_at, updated_at) ' +
      'VALUES (1, ''2025/Viaje/video_borrado.mp4'', ''2025/Viaje'', ''video_borrado.mp4'', ''mp4'', ''video'', 4096, 1700000001, 0, ''2026-12-06T22:00:00Z'', ''2026-12-06T22:00:00Z'');'
    );
    FDb.Transaction.Commit;
  except
    FDb.Transaction.Rollback;
    raise;
  end;

  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FDb.Connection;
    Q.Transaction := FDb.Transaction;
    Q.SQL.Text := 'SELECT f.id, f.filename FROM files_fts JOIN files f ON f.id = files_fts.rowid WHERE files_fts MATCH ''atardecer'';';
    Q.Open;
    AssertFalse('FTS5 should match atardecer', Q.EOF);
    AssertEquals('playa_atardecer.jpg', Q.FieldByName('filename').AsString);
    Q.Close;
    if FDb.Transaction.Active then
      FDb.Transaction.Commit;
  finally
    Q.Free;
  end;

  Disks := FDb.ListDisks;
  AssertEquals(1, Length(Disks));
  AssertEquals('FotosExterno', Disks[0].LabelName);
  AssertEquals(1, Disks[0].FileCount);
  AssertEquals(2048, Disks[0].UsedBytes);

  Stats := FDb.GetCatalogStats;
  AssertEquals(1, Stats.DiskCount);
  AssertEquals(1, Stats.PresentFiles);
  AssertEquals(1, Stats.MissingFiles);
  AssertEquals(2048, Stats.TotalBytes);
  AssertEquals(1, Stats.ImageCount);
  AssertEquals(0, Stats.VideoCount);
end;

procedure TDatabaseTests.TestFindFilesAndFilters;
var
  F: TFindFilter;
  Res: TFindResultArray;
begin
  FDb.Transaction.StartTransaction;
  try
    FDb.Connection.ExecuteDirect(
      'INSERT INTO disks(uuid, label, first_seen_at) VALUES ' +
      '(''u1'', ''DiscoA'', ''2026-12-06T22:00:00Z''), ' +
      '(''u2'', ''DiscoB'', ''2026-12-06T22:00:00Z'');'
    );
    FDb.Connection.ExecuteDirect(
      'INSERT INTO files(disk_id, rel_path, dir_path, filename, ext, media_type, size_bytes, mtime_unix, is_present, created_at, updated_at) VALUES ' +
      '(1, ''Fotos/2025/IMG_001.jpg'', ''Fotos/2025'', ''IMG_001.jpg'', ''jpg'', ''image'', 1000, 100, 1, ''2026-12-06T22:00:00Z'', ''2026-12-06T22:00:00Z''), ' +
      '(1, ''Videos/2025/viaje_playa.mp4'', ''Videos/2025'', ''viaje_playa.mp4'', ''mp4'', ''video'', 5000, 100, 1, ''2026-12-06T22:00:00Z'', ''2026-12-06T22:00:00Z''), ' +
      '(2, ''Musica/tema.flac'', ''Musica'', ''tema.flac'', ''flac'', ''audio'', 3000, 100, 0, ''2026-12-06T22:00:00Z'', ''2026-12-06T22:00:00Z'');'
    );
    FDb.Transaction.Commit;
  except
    FDb.Transaction.Rollback;
    raise;
  end;

  // FTS search with dot/underscore token
  F := Default(TFindFilter);
  F.QueryText := 'IMG_001.jpg';
  F.Presence := pfPresent;
  Res := FDb.FindFiles(F);
  AssertEquals(1, Length(Res));
  AssertEquals('DiscoA', Res[0].DiskLabel);

  // FTS prefix + type filter
  F := Default(TFindFilter);
  F.QueryText := 'play';
  F.HasMediaType := True;
  F.MediaType := mtVideo;
  F.Presence := pfPresent;
  Res := FDb.FindFiles(F);
  AssertEquals(1, Length(Res));
  AssertEquals('viaje_playa.mp4', Res[0].Filename);

  // Missing files filter
  F := Default(TFindFilter);
  F.Presence := pfMissing;
  F.ExtFilter := '.FLAC';
  Res := FDb.FindFiles(F);
  AssertEquals(1, Length(Res));
  AssertFalse(Res[0].IsPresent);

  // All files on disk 1
  F := Default(TFindFilter);
  F.DiskId := 1;
  F.Presence := pfAll;
  Res := FDb.FindFiles(F);
  AssertEquals(2, Length(Res));
end;

procedure TDatabaseTests.TestFindDuplicatesModesAndCrossDisk;
var
  DF: TDupFilter;
  Rep: TDupReport;
begin
  FDb.Transaction.StartTransaction;
  try
    FDb.Connection.ExecuteDirect(
      'INSERT INTO disks(uuid, label, first_seen_at) VALUES ' +
      '(''u1'', ''DiscoA'', ''2026-12-06T22:00:00Z''), ' +
      '(''u2'', ''DiscoB'', ''2026-12-06T22:00:00Z'');'
    );
    // Exact hash dup across DiscoA and DiscoB (size 1000),
    // same-disk hash dup on DiscoA (size 2000),
    // same-size different-hash file on DiscoB (size 1000),
    // same-name different-size file on DiscoB ('foto.jpg'),
    // and an absent copy (is_present=0) that must be ignored.
    FDb.Connection.ExecuteDirect(
      'INSERT INTO files(disk_id, rel_path, dir_path, filename, ext, media_type, size_bytes, mtime_unix, partial_hash, file_hash, hash_algo, is_present, created_at, updated_at) VALUES ' +
      '(1, ''a/foto.jpg'', ''a'', ''foto.jpg'', ''jpg'', ''image'', 1000, 10, ''p1'', ''h_dup1'', ''sha1'', 1, ''2026-12-06T22:00:00Z'', ''2026-12-06T22:00:00Z''), ' +
      '(2, ''b/copia.jpg'', ''b'', ''copia.jpg'', ''jpg'', ''image'', 1000, 10, ''p1'', ''h_dup1'', ''sha1'', 1, ''2026-12-06T22:00:00Z'', ''2026-12-06T22:00:00Z''), ' +
      '(1, ''c/clip1.mp4'', ''c'', ''clip1.mp4'', ''mp4'', ''video'', 2000, 10, ''p2'', ''h_dup2'', ''sha1'', 1, ''2026-12-06T22:00:00Z'', ''2026-12-06T22:00:00Z''), ' +
      '(1, ''d/clip2.mp4'', ''d'', ''clip2.mp4'', ''mp4'', ''video'', 2000, 10, ''p2'', ''h_dup2'', ''sha1'', 1, ''2026-12-06T22:00:00Z'', ''2026-12-06T22:00:00Z''), ' +
      '(2, ''e/otra.jpg'', ''e'', ''otra.jpg'', ''jpg'', ''image'', 1000, 10, ''p3'', ''h_diff'', ''sha1'', 1, ''2026-12-06T22:00:00Z'', ''2026-12-06T22:00:00Z''), ' +
      '(2, ''f/foto.jpg'', ''f'', ''foto.jpg'', ''jpg'', ''image'', 1500, 10, ''p4'', ''h_name'', ''sha1'', 1, ''2026-12-06T22:00:00Z'', ''2026-12-06T22:00:00Z''), ' +
      '(2, ''g/borrada.jpg'', ''g'', ''borrada.jpg'', ''jpg'', ''image'', 1000, 10, ''p1'', ''h_dup1'', ''sha1'', 0, ''2026-12-06T22:00:00Z'', ''2026-12-06T22:00:00Z'');'
    );
    FDb.Transaction.Commit;
  except
    FDb.Transaction.Rollback;
    raise;
  end;

  // 1. By hash (all disks) -> 2 groups (h_dup2 wasted 2000, h_dup1 wasted 1000)
  DF := Default(TDupFilter);
  DF.Mode := dmHash;
  Rep := FDb.FindDuplicates(DF);
  AssertEquals(2, Rep.GroupCount);
  AssertEquals(2, Rep.ExtraFileCount);
  AssertEquals(3000, Rep.TotalWastedBytes);
  AssertEquals('h_dup2', Rep.Groups[0].GroupKey);
  AssertEquals(2, Length(Rep.Groups[0].Files));

  // 2. Cross-disk only -> only h_dup1
  DF := Default(TDupFilter);
  DF.Mode := dmHash;
  DF.CrossDiskOnly := True;
  Rep := FDb.FindDuplicates(DF);
  AssertEquals(1, Rep.GroupCount);
  AssertEquals('h_dup1', Rep.Groups[0].GroupKey);

  // 3. Filtered by DiskId=1 and MediaType=video (tests repeated named params in CTE)
  DF := Default(TDupFilter);
  DF.Mode := dmPartial;
  DF.DiskId := 1;
  DF.HasMediaType := True;
  DF.MediaType := mtVideo;
  Rep := FDb.FindDuplicates(DF);
  AssertEquals(1, Rep.GroupCount);
  AssertEquals(2000, Rep.TotalWastedBytes);

  // 4. By size -> 1000 has 3 copies (a/foto.jpg, b/copia.jpg, e/otra.jpg) + 2000 has 2 copies
  DF := Default(TDupFilter);
  DF.Mode := dmSize;
  Rep := FDb.FindDuplicates(DF);
  AssertEquals(2, Rep.GroupCount);
  AssertEquals(3, Rep.ExtraFileCount);
  AssertEquals(4000, Rep.TotalWastedBytes);

  // 5. By name -> 'foto.jpg' (1000 + 1500 -> wasted 1000)
  DF := Default(TDupFilter);
  DF.Mode := dmName;
  Rep := FDb.FindDuplicates(DF);
  AssertEquals(1, Rep.GroupCount);
  AssertEquals('foto.jpg', Rep.Groups[0].GroupKey);
  AssertEquals(1000, Rep.TotalWastedBytes);
end;

procedure TScannerTests.WriteTestFile(const ARelPath, AContent: string);
var
  FullPath, Dir: string;
  FS: TFileStream;
begin
  FullPath := IncludeTrailingPathDelimiter(FScanDir) + ARelPath;
  Dir := ExtractFileDir(FullPath);
  if (Dir <> '') and (not DirectoryExists(Dir)) then
    ForceDirectories(Dir);
  FS := TFileStream.Create(FullPath, fmCreate);
  try
    if Length(AContent) > 0 then
      FS.WriteBuffer(AContent[1], Length(AContent));
  finally
    FS.Free;
  end;
end;

procedure TScannerTests.RemoveDirRecursive(const ADir: string);
var
  SR: TSearchRec;
  FullPath: string;
begin
  if not DirectoryExists(ADir) then
    Exit;
  if FindFirst(IncludeTrailingPathDelimiter(ADir) + '*', faAnyFile, SR) = 0 then
  begin
    try
      repeat
        if (SR.Name = '.') or (SR.Name = '..') then
          Continue;
        FullPath := IncludeTrailingPathDelimiter(ADir) + SR.Name;
        if (SR.Attr and faDirectory) <> 0 then
          RemoveDirRecursive(FullPath)
        else
          DeleteFile(FullPath);
      until FindNext(SR) <> 0;
    finally
      FindClose(SR);
    end;
  end;
  RemoveDir(ADir);
end;

procedure TScannerTests.SetUp;
begin
  FDbPath := GetTempDir(False) + 'pascatalog_scan_test_' + IntToStr(GetProcessID) + '.db';
  FScanDir := GetTempDir(False) + 'pascatalog_scan_dir_' + IntToStr(GetProcessID);
  if FileExists(FDbPath) then DeleteFile(FDbPath);
  RemoveDirRecursive(FScanDir);
  ForceDirectories(FScanDir);
  FDb := TPasCatalogDb.Create(FDbPath);
  FDb.Open(True);
  FDb.InitSchema;
end;

procedure TScannerTests.TearDown;
begin
  FDb.Free;
  RemoveDirRecursive(FScanDir);
  if FileExists(FDbPath) then DeleteFile(FDbPath);
  if FileExists(FDbPath + '-wal') then DeleteFile(FDbPath + '-wal');
  if FileExists(FDbPath + '-shm') then DeleteFile(FDbPath + '-shm');
end;

procedure TScannerTests.TestScanIncrementalHashAndSoftDelete;
var
  Opts: TScanOptions;
  Res: TScanSummary;
  Stats: TCatalogStats;
  Q: TSQLQuery;
  OldHash, NewHash: string;
begin
  // Use explicit .pascatalog-id marker to simulate a disk UUID
  WriteTestFile('.pascatalog-id', 'test-disk-uuid-001' + LineEnding);
  WriteTestFile('Fotos/2025/foto1.jpg', 'jpeg-content-1');
  WriteTestFile('Videos/clip.mkv', 'mkv-content-abc');
  WriteTestFile('Musica/tema.flac', 'flac-audio-data');
  WriteTestFile('Notas/readme.txt', 'plain text');
  WriteTestFile('.oculto.jpg', 'hidden file');

  Opts := Default(TScanOptions);
  Opts.RootPath := FScanDir;
  Opts.LabelOverride := 'DiscoPruebas';
  Opts.ComputeHash := True;
  Opts.ExtractMeta := False;
  Opts.IncludeHidden := False;

  // 1. Initial scan
  Res := ExecuteScan(FDb, Opts);
  AssertEquals('test-disk-uuid-001', Res.DiskUuid);
  AssertEquals('DiscoPruebas', Res.DiskLabel);
  AssertEquals(4, Res.FilesSeen);
  AssertEquals(4, Res.FilesAdded);
  AssertEquals(0, Res.FilesUpdated);
  AssertEquals(0, Res.FilesDeleted);
  AssertEquals(4, Res.HashedFiles);

  // 2. Unchanged re-scan should skip hashing and mark 4 unchanged
  Res := ExecuteScan(FDb, Opts);
  AssertEquals(4, Res.FilesSeen);
  AssertEquals(0, Res.FilesAdded);
  AssertEquals(0, Res.FilesUpdated);
  AssertEquals(4, Res.FilesUnchanged);
  AssertEquals(0, Res.FilesDeleted);
  AssertEquals(0, Res.HashedFiles);

  // 3. Delete one file and modify another (ensure size changes)
  DeleteFile(IncludeTrailingPathDelimiter(FScanDir) + 'Notas/readme.txt');
  WriteTestFile('Fotos/2025/foto1.jpg', 'jpeg-content-modified-longer');

  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FDb.Connection;
    Q.Transaction := FDb.Transaction;
    Q.SQL.Text := 'SELECT file_hash FROM files WHERE rel_path = ''Fotos/2025/foto1.jpg'';';
    Q.Open;
    OldHash := Q.Fields[0].AsString;
    Q.Close;
    if FDb.Transaction.Active then
      FDb.Transaction.Commit;
  finally
    Q.Free;
  end;

  Res := ExecuteScan(FDb, Opts);
  AssertEquals(3, Res.FilesSeen);
  AssertEquals(0, Res.FilesAdded);
  AssertEquals(1, Res.FilesUpdated);
  AssertEquals(2, Res.FilesUnchanged);
  AssertEquals(1, Res.FilesDeleted);
  AssertEquals(1, Res.HashedFiles);

  Stats := FDb.GetCatalogStats;
  AssertEquals(3, Stats.PresentFiles);
  AssertEquals(1, Stats.MissingFiles);

  // Verify hash actually changed and readme.txt still exists with is_present = 0
  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FDb.Connection;
    Q.Transaction := FDb.Transaction;
    Q.SQL.Text := 'SELECT file_hash FROM files WHERE rel_path = ''Fotos/2025/foto1.jpg'';';
    Q.Open;
    NewHash := Q.Fields[0].AsString;
    Q.Close;
    AssertTrue('Hash must change on modified file', (NewHash <> '') and (NewHash <> OldHash));

    Q.SQL.Text := 'SELECT is_present FROM files WHERE rel_path = ''Notas/readme.txt'';';
    Q.Open;
    AssertFalse('Deleted file must remain in DB', Q.EOF);
    AssertEquals(0, Q.Fields[0].AsInteger);
    Q.Close;
    if FDb.Transaction.Active then
      FDb.Transaction.Commit;
  finally
    Q.Free;
  end;

  // 4. Restore previously deleted file (with updated content)
  WriteTestFile('Notas/readme.txt', 'plain text v2');
  Res := ExecuteScan(FDb, Opts);
  AssertEquals(4, Res.FilesSeen);
  AssertEquals(1, Res.FilesUpdated);
  AssertEquals(0, Res.FilesDeleted);
  Stats := FDb.GetCatalogStats;
  AssertEquals(4, Stats.PresentFiles);
  AssertEquals(0, Stats.MissingFiles);
end;

procedure TScannerTests.TestScanSubfolderScopesMissingFiles;
var
  Opts: TScanOptions;
  Res: TScanSummary;
  Stats: TCatalogStats;
begin
  // Scan a subdirectory inside FScanDir (without .pascatalog-id) so RootRelPath is non-empty on tmpfs
  WriteTestFile('sub_a/pic1.jpg', 'img1');
  WriteTestFile('sub_b/pic2.jpg', 'img2');

  Opts := Default(TScanOptions);
  Opts.RootPath := IncludeTrailingPathDelimiter(FScanDir) + 'sub_a';
  Opts.LabelOverride := 'TmpFsTest';
  Res := ExecuteScan(FDb, Opts);
  AssertEquals(1, Res.FilesSeen);
  AssertEquals(1, Res.FilesAdded);
  AssertEquals(0, Res.FilesDeleted);

  Opts.RootPath := IncludeTrailingPathDelimiter(FScanDir) + 'sub_b';
  Res := ExecuteScan(FDb, Opts);
  AssertEquals(1, Res.FilesSeen);
  AssertEquals(1, Res.FilesAdded);
  AssertEquals(0, Res.FilesDeleted);

  // Deleting sub_a/pic1.jpg and rescanning sub_a must NOT mark sub_b/pic2.jpg as missing
  DeleteFile(IncludeTrailingPathDelimiter(FScanDir) + 'sub_a/pic1.jpg');
  Opts.RootPath := IncludeTrailingPathDelimiter(FScanDir) + 'sub_a';
  Res := ExecuteScan(FDb, Opts);
  AssertEquals(0, Res.FilesSeen);
  AssertEquals(1, Res.FilesDeleted);

  Stats := FDb.GetCatalogStats;
  AssertEquals(1, Stats.PresentFiles);
  AssertEquals(1, Stats.MissingFiles);
end;

procedure TScannerTests.TestScanUtf8PathsRescan;
var
  Opts: TScanOptions;
  Res: TScanSummary;
begin
  WriteTestFile('.pascatalog-id', 'uuid-utf8-test' + LineEnding);
  WriteTestFile('M' + #$C3#$BA + 'sica/Espa' + #$C3#$B1 + 'ol/canci' + #$C3#$B3 + 'n.mp3', 'mp3-data');
  WriteTestFile('Fotos/A' + #$C3#$B1 + 'o_2025/ni' + #$C3#$B1 + 'o.jpg', 'jpg-data');

  Opts := Default(TScanOptions);
  Opts.RootPath := FScanDir;
  Opts.LabelOverride := 'DiscoUtf8';

  Res := ExecuteScan(FDb, Opts);
  AssertEquals(2, Res.FilesSeen);
  AssertEquals(2, Res.FilesAdded);

  // Second scan on the same path with UTF-8 filenames must succeed and find 2 unchanged
  Res := ExecuteScan(FDb, Opts);
  AssertEquals(2, Res.FilesSeen);
  AssertEquals(0, Res.FilesAdded);
  AssertEquals(2, Res.FilesUnchanged);
  AssertEquals(0, Res.FilesDeleted);
end;

type
  TTestProgCapture = record
    DiscoverCalls: Integer;
    ScanCalls: Integer;
    LastProcessed: Int64;
    LastTotal: Int64;
    LastBytes: Int64;
    LastTotalBytes: Int64;
  end;
  PTestProgCapture = ^TTestProgCapture;

procedure CaptureScanProgress(const AInfo: TScanProgressInfo; AUserData: Pointer);
var
  Cap: PTestProgCapture;
begin
  Cap := PTestProgCapture(AUserData);
  if AInfo.Phase = spDiscovering then
    Inc(Cap^.DiscoverCalls)
  else
  begin
    Inc(Cap^.ScanCalls);
    Cap^.LastProcessed := AInfo.ProcessedFiles;
    Cap^.LastTotal := AInfo.TotalFiles;
    Cap^.LastBytes := AInfo.ProcessedBytes;
    Cap^.LastTotalBytes := AInfo.TotalBytes;
  end;
end;

procedure TScannerTests.TestScanProgressCallback;
var
  Opts: TScanOptions;
  Res: TScanSummary;
  Cap: TTestProgCapture;
begin
  WriteTestFile('.pascatalog-id', 'uuid-prog-test' + LineEnding);
  WriteTestFile('a.jpg', '12345');
  WriteTestFile('b.mp4', '1234567890');
  WriteTestFile('sub/c.mp3', '123');

  Cap := Default(TTestProgCapture);
  Opts := Default(TScanOptions);
  Opts.RootPath := FScanDir;
  Opts.LabelOverride := 'ProgDisk';
  Opts.ShowProgress := True;
  Opts.OnProgress := @CaptureScanProgress;
  Opts.ProgressUserData := @Cap;

  Res := ExecuteScan(FDb, Opts);
  AssertEquals(3, Res.FilesSeen);
  AssertTrue('Discover phase must fire', Cap.DiscoverCalls >= 1);
  AssertEquals(3, Cap.ScanCalls);
  AssertEquals(3, Cap.LastProcessed);
  AssertEquals(3, Cap.LastTotal);
  AssertEquals(18, Cap.LastBytes);
  AssertEquals(18, Cap.LastTotalBytes);
end;

procedure TScannerTests.TestPartialAndFullHashLargeBuffer;
var
  BigPath, H1, H2, Full1: string;
  FS: TFileStream;
  Buf: array[0..199999] of Byte;
begin
  BigPath := IncludeTrailingPathDelimiter(FScanDir) + 'big.bin';
  FillChar(Buf, SizeOf(Buf), $41);
  FS := TFileStream.Create(BigPath, fmCreate);
  try
    FS.WriteBuffer(Buf, SizeOf(Buf));
  finally
    FS.Free;
  end;

  H1 := ComputePartialSha1(BigPath, SizeOf(Buf));
  Full1 := ComputeFullSha1(BigPath);
  AssertTrue(H1 <> '');
  AssertTrue(Full1 <> '');
  AssertTrue('Partial hash differs from full hash for >128KiB file', H1 <> Full1);

  // Modify a byte in the tail (last 64 KiB) and verify partial hash changes
  FS := TFileStream.Create(BigPath, fmOpenReadWrite);
  try
    FS.Seek(SizeOf(Buf) - 10, soBeginning);
    Buf[0] := $42;
    FS.WriteBuffer(Buf[0], 1);
  finally
    FS.Free;
  end;
  H2 := ComputePartialSha1(BigPath, SizeOf(Buf));
  AssertTrue('Partial hash detects tail change', H1 <> H2);
end;

procedure TCliTests.TestParseCliArgsValid;
var
  Opts: TCliOptions;
  Err: string;
begin
  AssertTrue(ParseCliArgs(['--db', '/tmp/test.db', '--json', 'stats', '--disk', '3'], Opts, Err));
  AssertEquals('/tmp/test.db', Opts.DbPath);
  AssertTrue(Opts.JsonOutput);
  AssertEquals('stats', Opts.Command);
  AssertEquals(3, Opts.DiskIdFilter);

  AssertTrue(ParseCliArgs(['scan', '/mnt/disco', '--label', 'Fotos 2025', '--hash', '--meta', '--progress'], Opts, Err));
  AssertEquals('scan', Opts.Command);
  AssertEquals(1, Length(Opts.Args));
  AssertEquals('/mnt/disco', Opts.Args[0]);
  AssertEquals('Fotos 2025', Opts.LabelOverride);
  AssertTrue(Opts.ComputeHash);
  AssertTrue(Opts.ExtractMeta);
  AssertTrue(Opts.ShowProgress);

  AssertTrue(ParseCliArgs(['scan', '/mnt/disco', '-p'], Opts, Err));
  AssertTrue(Opts.ShowProgress);

  AssertTrue(ParseCliArgs(['find', 'vacaciones', '--type', 'image', '--ext', 'jpg', '--missing', '--limit=25'], Opts, Err));
  AssertEquals('find', Opts.Command);
  AssertEquals(1, Length(Opts.Args));
  AssertEquals('vacaciones', Opts.Args[0]);
  AssertTrue(Opts.HasMediaType);
  AssertTrue(Opts.MediaType = mtImage);
  AssertEquals('jpg', Opts.ExtFilter);
  AssertTrue(Opts.Presence = pfMissing);
  AssertTrue(Opts.HasLimit);
  AssertEquals(25, Opts.Limit);

  AssertTrue(ParseCliArgs(['duplicates', '--by', 'size', '--cross-disk', '--limit', '0'], Opts, Err));
  AssertEquals('duplicates', Opts.Command);
  AssertTrue(Opts.DupMode = dmSize);
  AssertTrue(Opts.CrossDiskOnly);
  AssertTrue(Opts.HasLimit);
  AssertEquals(0, Opts.Limit);
end;

procedure TCliTests.TestParseCliArgsErrors;
var
  Opts: TCliOptions;
  Err: string;
begin
  AssertFalse(ParseCliArgs(['--unknown'], Opts, Err));
  AssertTrue(Err <> '');

  AssertFalse(ParseCliArgs(['scan', '/tmp', '--unknown-after'], Opts, Err));
  AssertTrue(Err <> '');

  AssertFalse(ParseCliArgs(['--db'], Opts, Err));
  AssertTrue(Err <> '');

  AssertFalse(ParseCliArgs(['stats', '--disk', 'abc'], Opts, Err));
  AssertTrue(Err <> '');

  AssertFalse(ParseCliArgs(['find', '--type', 'pdf'], Opts, Err));
  AssertTrue(Err <> '');

  AssertFalse(ParseCliArgs(['duplicates', '--by', 'magic'], Opts, Err));
  AssertTrue(Err <> '');

  AssertFalse(ParseCliArgs(['find', '--limit', '-1'], Opts, Err));
  AssertTrue(Err <> '');
end;

initialization
  RegisterTest(TDatabaseTests);
  RegisterTest(TScannerTests);
  RegisterTest(TCliTests);

end.
