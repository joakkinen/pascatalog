unit uDatabase;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, Classes, sqldb, sqlite3conn, Generics.Collections,
  uTypes, uSchema, uDiskInfo, uMediaProbe;

type
  EDatabaseError = class(Exception);

  TExistingFileEntry = record
    Id: Int64;
    SizeBytes: Int64;
    MtimeUnix: Int64;
    IsPresent: Boolean;
    HasHash: Boolean;
    HasMeta: Boolean;
  end;

  TExistingFilesMap = specialize TDictionary<string, TExistingFileEntry>;

  TPasCatalogDb = class
  private
    FConn: TSQLite3Connection;
    FTrans: TSQLTransaction;
    FDbPath: string;
    FIsOpen: Boolean;
    procedure EnsureOpen;
    procedure ApplyPragmas;
  public
    constructor Create(const ADbPath: string);
    destructor Destroy; override;

    procedure Open(const ACreateIfMissing: Boolean = False);
    procedure Close;
    procedure InitSchema;
    function GetSchemaVersion: Integer;

    function UpsertDisk(const ADisk: TDetectedDisk; const AHasLabelOverride: Boolean;
      const ANow: string): Int64;
    function StartScan(const ADiskId: Int64; const ARootRelPath, ANow: string): Int64;
    procedure FinishScan(const AScanId, ADiskId: Int64;
      const ASeen, AAdded, AUpdated, ADeleted: Int64;
      const AStatus, ANow: string);

    function LoadExistingFilesMap(const ADiskId: Int64; const ARootRelPath: string): TExistingFilesMap;
    function InsertFile(const ADiskId, AScanId: Int64;
      const ARelPath, ADirPath, AFilename, AExt: string;
      const AMediaType: TMediaType; const ASizeBytes, AMtimeUnix: Int64;
      const APartialHash, AFileHash, AHashAlgo, ANow: string): Int64;
    procedure UpdateFile(const AFileId, AScanId: Int64;
      const AMediaType: TMediaType; const ASizeBytes, AMtimeUnix: Int64;
      const AUpdateHashes: Boolean;
      const APartialHash, AFileHash, AHashAlgo, ANow: string);
    procedure TouchFileScan(const AFileId, AScanId: Int64;
      const AWasAbsent: Boolean; const ANow: string);
    function MarkMissingFiles(const ADiskId, AScanId: Int64;
      const ARootRelPath, ANow: string): Int64;
    procedure UpsertMediaMeta(const AFileId: Int64; const AMeta: TMediaMetaRecord;
      const ANow: string);

    function ListDisks: TDiskArray;
    function GetCatalogStats(const ADiskId: Int64 = 0): TCatalogStats;
    function FindFiles(const AFilter: TFindFilter): TFindResultArray;
    function FindDuplicates(const AFilter: TDupFilter): TDupReport;

    property DbPath: string read FDbPath;
    property IsOpen: Boolean read FIsOpen;
    property Connection: TSQLite3Connection read FConn;
    property Transaction: TSQLTransaction read FTrans;
  end;

implementation

uses
  sqlite3dyn;

function EscapeLike(const AStr: string): string;
var
  I: Integer;
begin
  Result := '';
  for I := 1 to Length(AStr) do
  begin
    if AStr[I] in ['!', '%', '_'] then
      Result := Result + '!' + AStr[I]
    else
      Result := Result + AStr[I];
  end;
end;

function BuildFtsQuery(const AInput: string): string;
var
  I, Len: Integer;
  Token, Escaped: string;

  procedure FlushToken;
  var
    J: Integer;
  begin
    if Token = '' then
      Exit;
    Escaped := '';
    for J := 1 to Length(Token) do
    begin
      if Token[J] = '"' then
        Escaped := Escaped + '""'
      else
        Escaped := Escaped + Token[J];
    end;
    if Result <> '' then
      Result := Result + ' ';
    Result := Result + '"' + Escaped + '"*';
    Token := '';
  end;

begin
  Result := '';
  Token := '';
  Len := Length(AInput);
  for I := 1 to Len do
  begin
    if AInput[I] in [' ', #9, #10, #13] then
      FlushToken
    else
      Token := Token + AInput[I];
  end;
  FlushToken;
end;

constructor TPasCatalogDb.Create(const ADbPath: string);
begin
  inherited Create;
  FDbPath := ADbPath;
  FIsOpen := False;

  FConn := TSQLite3Connection.Create(nil);
  FTrans := TSQLTransaction.Create(nil);
  FConn.Transaction := FTrans;
  FTrans.Database := FConn;
  FTrans.Action := caCommit;
end;

destructor TPasCatalogDb.Destroy;
begin
  Close;
  FTrans.Free;
  FConn.Free;
  inherited Destroy;
end;

procedure TPasCatalogDb.EnsureOpen;
begin
  if not FIsOpen then
    raise EDatabaseError.Create('La base de datos no está abierta.');
end;

procedure TPasCatalogDb.ApplyPragmas;
var
  I: Integer;
  PrevOpts: TSQLTransactionOptions;
begin
  PrevOpts := FTrans.Options;
  FTrans.Options := [stoUseImplicit];
  try
    for I := Low(PRAGMA_STATEMENTS) to High(PRAGMA_STATEMENTS) do
    begin
      if (FDbPath = ':memory:') and (Pos('journal_mode', PRAGMA_STATEMENTS[I]) > 0) then
        Continue;
      FConn.ExecuteDirect(PRAGMA_STATEMENTS[I]);
    end;
  finally
    if FTrans.Active then
      FTrans.Commit;
    FTrans.Options := PrevOpts;
  end;
end;

procedure TPasCatalogDb.Open(const ACreateIfMissing: Boolean);
var
  ParentDir: string;
begin
  if FIsOpen then
    Exit;

  if (FDbPath <> ':memory:') and (not FileExists(FDbPath)) then
  begin
    if not ACreateIfMissing then
      raise EDatabaseError.CreateFmt(
        'No existe la base de datos "%s". Ejecuta "pascatalog init" primero.',
        [FDbPath]
      );
    ParentDir := ExtractFileDir(ExpandFileName(FDbPath));
    if (ParentDir <> '') and (not DirectoryExists(ParentDir)) then
    begin
      if not ForceDirectories(ParentDir) then
        raise EDatabaseError.CreateFmt('No se pudo crear el directorio "%s".', [ParentDir]);
    end;
  end;

  SQLiteDefaultLibrary := 'libsqlite3.so.0';
  FConn.DatabaseName := FDbPath;
  FConn.CharSet := 'UTF8';
  FConn.Open;
  FIsOpen := True;
  ApplyPragmas;
end;

procedure TPasCatalogDb.Close;
begin
  if FIsOpen then
  begin
    if FTrans.Active then
      FTrans.Rollback;
    FConn.Close;
    FIsOpen := False;
  end;
end;

procedure TPasCatalogDb.InitSchema;
var
  I: Integer;
  Version: Integer;
begin
  EnsureOpen;
  Version := GetSchemaVersion;
  if Version > CURRENT_SCHEMA_VERSION then
    raise EDatabaseError.CreateFmt(
      'Versión de esquema (%d) más reciente que la soportada (%d).',
      [Version, CURRENT_SCHEMA_VERSION]
    );

  if Version = CURRENT_SCHEMA_VERSION then
    Exit;

  FTrans.StartTransaction;
  try
    for I := Low(SCHEMA_V1_STATEMENTS) to High(SCHEMA_V1_STATEMENTS) do
      FConn.ExecuteDirect(SCHEMA_V1_STATEMENTS[I]);
    FTrans.Commit;
  except
    if FTrans.Active then
      FTrans.Rollback;
    raise;
  end;
end;

function TPasCatalogDb.GetSchemaVersion: Integer;
var
  Q: TSQLQuery;
begin
  EnsureOpen;
  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.Transaction := FTrans;
    Q.SQL.Text := 'PRAGMA user_version;';
    Q.Open;
    Result := Q.Fields[0].AsInteger;
    Q.Close;
    if FTrans.Active then
      FTrans.Commit;
  finally
    Q.Free;
  end;
end;

function TPasCatalogDb.UpsertDisk(const ADisk: TDetectedDisk;
  const AHasLabelOverride: Boolean; const ANow: string): Int64;
var
  Q: TSQLQuery;
  ExistingLabel: string;
begin
  EnsureOpen;
  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.Transaction := FTrans;
    FTrans.StartTransaction;
    try
      Q.SQL.Text := 'SELECT id, label FROM disks WHERE uuid = :uuid;';
      Q.ParamByName('uuid').AsString := ADisk.Uuid;
      Q.Open;
      if not Q.EOF then
      begin
        Result := Q.FieldByName('id').AsLargeInt;
        ExistingLabel := Q.FieldByName('label').AsString;
        Q.Close;

        Q.SQL.Text :=
          'UPDATE disks SET ' +
          '  label = :label, ' +
          '  fs_label = :fs_label, ' +
          '  model = :model, ' +
          '  total_bytes = :total_bytes, ' +
          '  last_mount_point = :mount ' +
          'WHERE id = :id;';
        if AHasLabelOverride or (ExistingLabel = '') then
          Q.ParamByName('label').AsString := ADisk.LabelName
        else
          Q.ParamByName('label').AsString := ExistingLabel;
        if ADisk.FsLabel <> '' then
          Q.ParamByName('fs_label').AsString := ADisk.FsLabel
        else
          Q.ParamByName('fs_label').Clear;
        if ADisk.Model <> '' then
          Q.ParamByName('model').AsString := ADisk.Model
        else
          Q.ParamByName('model').Clear;
        if ADisk.HasTotalBytes then
          Q.ParamByName('total_bytes').AsLargeInt := ADisk.TotalBytes
        else
          Q.ParamByName('total_bytes').Clear;
        Q.ParamByName('mount').AsString := ADisk.MountPoint;
        Q.ParamByName('id').AsLargeInt := Result;
        Q.ExecSQL;
      end
      else
      begin
        Q.Close;
        Q.SQL.Text :=
          'INSERT INTO disks(uuid, label, fs_label, model, total_bytes, last_mount_point, first_seen_at) ' +
          'VALUES (:uuid, :label, :fs_label, :model, :total_bytes, :mount, :first_seen);';
        Q.ParamByName('uuid').AsString := ADisk.Uuid;
        Q.ParamByName('label').AsString := ADisk.LabelName;
        if ADisk.FsLabel <> '' then
          Q.ParamByName('fs_label').AsString := ADisk.FsLabel
        else
          Q.ParamByName('fs_label').Clear;
        if ADisk.Model <> '' then
          Q.ParamByName('model').AsString := ADisk.Model
        else
          Q.ParamByName('model').Clear;
        if ADisk.HasTotalBytes then
          Q.ParamByName('total_bytes').AsLargeInt := ADisk.TotalBytes
        else
          Q.ParamByName('total_bytes').Clear;
        Q.ParamByName('mount').AsString := ADisk.MountPoint;
        Q.ParamByName('first_seen').AsString := ANow;
        Q.ExecSQL;

        Q.SQL.Text := 'SELECT last_insert_rowid();';
        Q.Open;
        Result := Q.Fields[0].AsLargeInt;
        Q.Close;
      end;
      FTrans.Commit;
    except
      if FTrans.Active then
        FTrans.Rollback;
      raise;
    end;
  finally
    Q.Free;
  end;
end;

function TPasCatalogDb.StartScan(const ADiskId: Int64;
  const ARootRelPath, ANow: string): Int64;
var
  Q: TSQLQuery;
begin
  EnsureOpen;
  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.Transaction := FTrans;
    FTrans.StartTransaction;
    try
      Q.SQL.Text :=
        'INSERT INTO scans(disk_id, root_rel_path, started_at, status) ' +
        'VALUES (:disk_id, :root_rel, :started_at, ''running'');';
      Q.ParamByName('disk_id').AsLargeInt := ADiskId;
      Q.ParamByName('root_rel').AsString := ARootRelPath;
      Q.ParamByName('started_at').AsString := ANow;
      Q.ExecSQL;

      Q.SQL.Text := 'SELECT last_insert_rowid();';
      Q.Open;
      Result := Q.Fields[0].AsLargeInt;
      Q.Close;
      FTrans.Commit;
    except
      if FTrans.Active then
        FTrans.Rollback;
      raise;
    end;
  finally
    Q.Free;
  end;
end;

procedure TPasCatalogDb.FinishScan(const AScanId, ADiskId: Int64;
  const ASeen, AAdded, AUpdated, ADeleted: Int64;
  const AStatus, ANow: string);
var
  Q: TSQLQuery;
  OwnsTx: Boolean;
begin
  EnsureOpen;
  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.Transaction := FTrans;
    OwnsTx := not FTrans.Active;
    if OwnsTx then
      FTrans.StartTransaction;
    try
      Q.SQL.Text :=
        'UPDATE scans SET ' +
        '  finished_at = :finished_at, ' +
        '  files_seen = :seen, ' +
        '  files_added = :added, ' +
        '  files_updated = :updated, ' +
        '  files_deleted = :deleted, ' +
        '  status = :status ' +
        'WHERE id = :scan_id;';
      Q.ParamByName('finished_at').AsString := ANow;
      Q.ParamByName('seen').AsLargeInt := ASeen;
      Q.ParamByName('added').AsLargeInt := AAdded;
      Q.ParamByName('updated').AsLargeInt := AUpdated;
      Q.ParamByName('deleted').AsLargeInt := ADeleted;
      Q.ParamByName('status').AsString := AStatus;
      Q.ParamByName('scan_id').AsLargeInt := AScanId;
      Q.ExecSQL;

      if AStatus = 'completed' then
      begin
        Q.SQL.Text := 'UPDATE disks SET last_scanned_at = :now WHERE id = :disk_id;';
        Q.ParamByName('now').AsString := ANow;
        Q.ParamByName('disk_id').AsLargeInt := ADiskId;
        Q.ExecSQL;
      end;

      if OwnsTx then
        FTrans.Commit;
    except
      if OwnsTx and FTrans.Active then
        FTrans.Rollback;
      raise;
    end;
  finally
    Q.Free;
  end;
end;

function TPasCatalogDb.LoadExistingFilesMap(const ADiskId: Int64;
  const ARootRelPath: string): TExistingFilesMap;
var
  Q: TSQLQuery;
  Entry: TExistingFileEntry;
  PrefixLike: string;
begin
  EnsureOpen;
  Result := TExistingFilesMap.Create;
  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.Transaction := FTrans;
    if ARootRelPath = '' then
    begin
      Q.SQL.Text :=
        'SELECT f.id, f.rel_path, f.size_bytes, f.mtime_unix, f.is_present, ' +
        '       (f.file_hash IS NOT NULL) AS has_hash, ' +
        '       EXISTS(SELECT 1 FROM media_meta m WHERE m.file_id = f.id) AS has_meta ' +
        'FROM files f WHERE f.disk_id = :disk_id;';
      Q.ParamByName('disk_id').AsLargeInt := ADiskId;
    end
    else
    begin
      PrefixLike := EscapeLike(ARootRelPath) + '/%';
      Q.SQL.Text :=
        'SELECT f.id, f.rel_path, f.size_bytes, f.mtime_unix, f.is_present, ' +
        '       (f.file_hash IS NOT NULL) AS has_hash, ' +
        '       EXISTS(SELECT 1 FROM media_meta m WHERE m.file_id = f.id) AS has_meta ' +
        'FROM files f ' +
        'WHERE f.disk_id = :disk_id ' +
        '  AND (f.rel_path = :exact OR f.rel_path LIKE :prefix ESCAPE ''!'');';
      Q.ParamByName('disk_id').AsLargeInt := ADiskId;
      Q.ParamByName('exact').AsString := ARootRelPath;
      Q.ParamByName('prefix').AsString := PrefixLike;
    end;

    Q.Open;
    while not Q.EOF do
    begin
      Entry.Id := Q.FieldByName('id').AsLargeInt;
      Entry.SizeBytes := Q.FieldByName('size_bytes').AsLargeInt;
      Entry.MtimeUnix := Q.FieldByName('mtime_unix').AsLargeInt;
      Entry.IsPresent := Q.FieldByName('is_present').AsInteger = 1;
      Entry.HasHash := Q.FieldByName('has_hash').AsInteger = 1;
      Entry.HasMeta := Q.FieldByName('has_meta').AsInteger = 1;
      Result.AddOrSetValue(Q.FieldByName('rel_path').AsString, Entry);
      Q.Next;
    end;
    Q.Close;
    if FTrans.Active then
      FTrans.Commit;
  except
    Result.Free;
    Q.Free;
    raise;
  end;
  Q.Free;
end;

function TPasCatalogDb.InsertFile(const ADiskId, AScanId: Int64;
  const ARelPath, ADirPath, AFilename, AExt: string;
  const AMediaType: TMediaType; const ASizeBytes, AMtimeUnix: Int64;
  const APartialHash, AFileHash, AHashAlgo, ANow: string): Int64;
var
  Q: TSQLQuery;
begin
  EnsureOpen;
  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.Transaction := FTrans;
    Q.SQL.Text :=
      'INSERT INTO files(' +
      '  disk_id, rel_path, dir_path, filename, ext, media_type, ' +
      '  size_bytes, mtime_unix, partial_hash, file_hash, hash_algo, ' +
      '  is_present, last_scan_id, created_at, updated_at' +
      ') VALUES (' +
      '  :disk_id, :rel_path, :dir_path, :filename, :ext, :media_type, ' +
      '  :size_bytes, :mtime_unix, :partial_hash, :file_hash, :hash_algo, ' +
      '  1, :scan_id, :now, :now' +
      ');';
    Q.ParamByName('disk_id').AsLargeInt := ADiskId;
    Q.ParamByName('rel_path').AsString := ARelPath;
    Q.ParamByName('dir_path').AsString := ADirPath;
    Q.ParamByName('filename').AsString := AFilename;
    Q.ParamByName('ext').AsString := AExt;
    Q.ParamByName('media_type').AsString := MediaTypeToStr(AMediaType);
    Q.ParamByName('size_bytes').AsLargeInt := ASizeBytes;
    Q.ParamByName('mtime_unix').AsLargeInt := AMtimeUnix;
    if APartialHash <> '' then
      Q.ParamByName('partial_hash').AsString := APartialHash
    else
      Q.ParamByName('partial_hash').Clear;
    if AFileHash <> '' then
      Q.ParamByName('file_hash').AsString := AFileHash
    else
      Q.ParamByName('file_hash').Clear;
    if AHashAlgo <> '' then
      Q.ParamByName('hash_algo').AsString := AHashAlgo
    else
      Q.ParamByName('hash_algo').Clear;
    Q.ParamByName('scan_id').AsLargeInt := AScanId;
    Q.ParamByName('now').AsString := ANow;
    Q.ExecSQL;

    Q.SQL.Text := 'SELECT last_insert_rowid();';
    Q.Open;
    Result := Q.Fields[0].AsLargeInt;
    Q.Close;
  finally
    Q.Free;
  end;
end;

procedure TPasCatalogDb.UpdateFile(const AFileId, AScanId: Int64;
  const AMediaType: TMediaType; const ASizeBytes, AMtimeUnix: Int64;
  const AUpdateHashes: Boolean;
  const APartialHash, AFileHash, AHashAlgo, ANow: string);
var
  Q: TSQLQuery;
begin
  EnsureOpen;
  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.Transaction := FTrans;
    if AUpdateHashes then
      Q.SQL.Text :=
        'UPDATE files SET ' +
        '  media_type = :media_type, size_bytes = :size_bytes, mtime_unix = :mtime_unix, ' +
        '  partial_hash = :partial_hash, file_hash = :file_hash, hash_algo = :hash_algo, ' +
        '  is_present = 1, last_scan_id = :scan_id, updated_at = :now ' +
        'WHERE id = :id;'
    else
      Q.SQL.Text :=
        'UPDATE files SET ' +
        '  media_type = :media_type, size_bytes = :size_bytes, mtime_unix = :mtime_unix, ' +
        '  partial_hash = NULL, file_hash = NULL, hash_algo = NULL, ' +
        '  is_present = 1, last_scan_id = :scan_id, updated_at = :now ' +
        'WHERE id = :id;';

    Q.ParamByName('media_type').AsString := MediaTypeToStr(AMediaType);
    Q.ParamByName('size_bytes').AsLargeInt := ASizeBytes;
    Q.ParamByName('mtime_unix').AsLargeInt := AMtimeUnix;
    if AUpdateHashes then
    begin
      if APartialHash <> '' then
        Q.ParamByName('partial_hash').AsString := APartialHash
      else
        Q.ParamByName('partial_hash').Clear;
      if AFileHash <> '' then
        Q.ParamByName('file_hash').AsString := AFileHash
      else
        Q.ParamByName('file_hash').Clear;
      if AHashAlgo <> '' then
        Q.ParamByName('hash_algo').AsString := AHashAlgo
      else
        Q.ParamByName('hash_algo').Clear;
    end;
    Q.ParamByName('scan_id').AsLargeInt := AScanId;
    Q.ParamByName('now').AsString := ANow;
    Q.ParamByName('id').AsLargeInt := AFileId;
    Q.ExecSQL;
  finally
    Q.Free;
  end;
end;

procedure TPasCatalogDb.TouchFileScan(const AFileId, AScanId: Int64;
  const AWasAbsent: Boolean; const ANow: string);
var
  Q: TSQLQuery;
begin
  EnsureOpen;
  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.Transaction := FTrans;
    if AWasAbsent then
    begin
      Q.SQL.Text :=
        'UPDATE files SET is_present = 1, last_scan_id = :scan_id, updated_at = :now ' +
        'WHERE id = :id;';
      Q.ParamByName('now').AsString := ANow;
    end
    else
      Q.SQL.Text := 'UPDATE files SET last_scan_id = :scan_id WHERE id = :id;';
    Q.ParamByName('scan_id').AsLargeInt := AScanId;
    Q.ParamByName('id').AsLargeInt := AFileId;
    Q.ExecSQL;
  finally
    Q.Free;
  end;
end;

function TPasCatalogDb.MarkMissingFiles(const ADiskId, AScanId: Int64;
  const ARootRelPath, ANow: string): Int64;
var
  Q: TSQLQuery;
  PrefixLike: string;
begin
  EnsureOpen;
  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.Transaction := FTrans;
    if ARootRelPath = '' then
    begin
      Q.SQL.Text :=
        'UPDATE files SET is_present = 0, updated_at = :now ' +
        'WHERE disk_id = :disk_id AND is_present = 1 ' +
        '  AND (last_scan_id IS NULL OR last_scan_id <> :scan_id);';
      Q.ParamByName('now').AsString := ANow;
      Q.ParamByName('disk_id').AsLargeInt := ADiskId;
      Q.ParamByName('scan_id').AsLargeInt := AScanId;
    end
    else
    begin
      PrefixLike := EscapeLike(ARootRelPath) + '/%';
      Q.SQL.Text :=
        'UPDATE files SET is_present = 0, updated_at = :now ' +
        'WHERE disk_id = :disk_id AND is_present = 1 ' +
        '  AND (rel_path = :exact OR rel_path LIKE :prefix ESCAPE ''!'') ' +
        '  AND (last_scan_id IS NULL OR last_scan_id <> :scan_id);';
      Q.ParamByName('now').AsString := ANow;
      Q.ParamByName('disk_id').AsLargeInt := ADiskId;
      Q.ParamByName('exact').AsString := ARootRelPath;
      Q.ParamByName('prefix').AsString := PrefixLike;
      Q.ParamByName('scan_id').AsLargeInt := AScanId;
    end;
    Q.ExecSQL;

    Q.SQL.Text := 'SELECT changes();';
    Q.Open;
    Result := Q.Fields[0].AsLargeInt;
    Q.Close;
  finally
    Q.Free;
  end;
end;

procedure TPasCatalogDb.UpsertMediaMeta(const AFileId: Int64;
  const AMeta: TMediaMetaRecord; const ANow: string);
var
  Q: TSQLQuery;
begin
  EnsureOpen;
  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.Transaction := FTrans;
    Q.SQL.Text :=
      'INSERT OR REPLACE INTO media_meta(' +
      '  file_id, width, height, duration_ms, video_codec, audio_codec, ' +
      '  bitrate_bps, fps, taken_at, camera_make, camera_model, ' +
      '  artist, album, title, track_number, gps_lat, gps_lon, meta_source, extracted_at' +
      ') VALUES (' +
      '  :file_id, :width, :height, :duration_ms, :video_codec, :audio_codec, ' +
      '  :bitrate_bps, :fps, :taken_at, :camera_make, :camera_model, ' +
      '  :artist, :album, :title, :track_number, :gps_lat, :gps_lon, :meta_source, :extracted_at' +
      ');';
    Q.ParamByName('file_id').AsLargeInt := AFileId;
    if AMeta.HasWidth then Q.ParamByName('width').AsInteger := AMeta.Width else Q.ParamByName('width').Clear;
    if AMeta.HasHeight then Q.ParamByName('height').AsInteger := AMeta.Height else Q.ParamByName('height').Clear;
    if AMeta.HasDurationMs then Q.ParamByName('duration_ms').AsLargeInt := AMeta.DurationMs else Q.ParamByName('duration_ms').Clear;
    if AMeta.VideoCodec <> '' then Q.ParamByName('video_codec').AsString := AMeta.VideoCodec else Q.ParamByName('video_codec').Clear;
    if AMeta.AudioCodec <> '' then Q.ParamByName('audio_codec').AsString := AMeta.AudioCodec else Q.ParamByName('audio_codec').Clear;
    if AMeta.HasBitrateBps then Q.ParamByName('bitrate_bps').AsLargeInt := AMeta.BitrateBps else Q.ParamByName('bitrate_bps').Clear;
    if AMeta.HasFps then Q.ParamByName('fps').AsFloat := AMeta.Fps else Q.ParamByName('fps').Clear;
    if AMeta.TakenAt <> '' then Q.ParamByName('taken_at').AsString := AMeta.TakenAt else Q.ParamByName('taken_at').Clear;
    if AMeta.CameraMake <> '' then Q.ParamByName('camera_make').AsString := AMeta.CameraMake else Q.ParamByName('camera_make').Clear;
    if AMeta.CameraModel <> '' then Q.ParamByName('camera_model').AsString := AMeta.CameraModel else Q.ParamByName('camera_model').Clear;
    if AMeta.Artist <> '' then Q.ParamByName('artist').AsString := AMeta.Artist else Q.ParamByName('artist').Clear;
    if AMeta.Album <> '' then Q.ParamByName('album').AsString := AMeta.Album else Q.ParamByName('album').Clear;
    if AMeta.Title <> '' then Q.ParamByName('title').AsString := AMeta.Title else Q.ParamByName('title').Clear;
    if AMeta.HasTrackNumber then Q.ParamByName('track_number').AsInteger := AMeta.TrackNumber else Q.ParamByName('track_number').Clear;
    if AMeta.HasGps then
    begin
      Q.ParamByName('gps_lat').AsFloat := AMeta.GpsLat;
      Q.ParamByName('gps_lon').AsFloat := AMeta.GpsLon;
    end
    else
    begin
      Q.ParamByName('gps_lat').Clear;
      Q.ParamByName('gps_lon').Clear;
    end;
    if AMeta.MetaSource <> '' then Q.ParamByName('meta_source').AsString := AMeta.MetaSource else Q.ParamByName('meta_source').Clear;
    Q.ParamByName('extracted_at').AsString := ANow;
    Q.ExecSQL;
  finally
    Q.Free;
  end;
end;

function TPasCatalogDb.ListDisks: TDiskArray;
var
  Q: TSQLQuery;
  Count: Integer;
  Rec: TDiskRecord;
begin
  EnsureOpen;
  Result := nil;
  Count := 0;

  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.Transaction := FTrans;
    Q.SQL.Text :=
      'SELECT d.id, d.uuid, d.label, d.fs_label, d.model, d.total_bytes, ' +
      '       d.last_mount_point, d.first_seen_at, d.last_scanned_at, d.notes, ' +
      '       COUNT(CASE WHEN f.is_present = 1 THEN 1 END) AS file_count, ' +
      '       COALESCE(SUM(CASE WHEN f.is_present = 1 THEN f.size_bytes ELSE 0 END), 0) AS used_bytes ' +
      'FROM disks d ' +
      'LEFT JOIN files f ON f.disk_id = d.id ' +
      'GROUP BY d.id ' +
      'ORDER BY d.label COLLATE NOCASE, d.id;';
    Q.Open;
    while not Q.EOF do
    begin
      Rec.Id := Q.FieldByName('id').AsLargeInt;
      Rec.Uuid := Q.FieldByName('uuid').AsString;
      Rec.LabelName := Q.FieldByName('label').AsString;
      Rec.FsLabel := Q.FieldByName('fs_label').AsString;
      Rec.Model := Q.FieldByName('model').AsString;
      Rec.HasTotalBytes := not Q.FieldByName('total_bytes').IsNull;
      if Rec.HasTotalBytes then
        Rec.TotalBytes := Q.FieldByName('total_bytes').AsLargeInt
      else
        Rec.TotalBytes := 0;
      Rec.LastMountPoint := Q.FieldByName('last_mount_point').AsString;
      Rec.FirstSeenAt := Q.FieldByName('first_seen_at').AsString;
      Rec.LastScannedAt := Q.FieldByName('last_scanned_at').AsString;
      Rec.Notes := Q.FieldByName('notes').AsString;
      Rec.FileCount := Q.FieldByName('file_count').AsLargeInt;
      Rec.UsedBytes := Q.FieldByName('used_bytes').AsLargeInt;

      Inc(Count);
      SetLength(Result, Count);
      Result[Count - 1] := Rec;
      Q.Next;
    end;
    Q.Close;
    if FTrans.Active then
      FTrans.Commit;
  finally
    Q.Free;
  end;
end;

function TPasCatalogDb.GetCatalogStats(const ADiskId: Int64): TCatalogStats;
var
  Q: TSQLQuery;
  WhereDisk: string;
  Count: Integer;
begin
  EnsureOpen;
  Result := Default(TCatalogStats);

  if ADiskId > 0 then
    WhereDisk := ' WHERE disk_id = :disk_id'
  else
    WhereDisk := '';

  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.Transaction := FTrans;

    if ADiskId > 0 then
    begin
      Q.SQL.Text := 'SELECT COUNT(*) FROM disks WHERE id = :disk_id;';
      Q.ParamByName('disk_id').AsLargeInt := ADiskId;
    end
    else
      Q.SQL.Text := 'SELECT COUNT(*) FROM disks;';
    Q.Open;
    Result.DiskCount := Q.Fields[0].AsLargeInt;
    Q.Close;

    Q.SQL.Text :=
      'SELECT ' +
      '  COALESCE(SUM(CASE WHEN is_present = 1 THEN 1 ELSE 0 END), 0) AS present_files, ' +
      '  COALESCE(SUM(CASE WHEN is_present = 0 THEN 1 ELSE 0 END), 0) AS missing_files, ' +
      '  COALESCE(SUM(CASE WHEN is_present = 1 THEN size_bytes ELSE 0 END), 0) AS total_bytes, ' +
      '  COALESCE(SUM(CASE WHEN is_present = 1 AND media_type = ''image'' THEN 1 ELSE 0 END), 0) AS img_cnt, ' +
      '  COALESCE(SUM(CASE WHEN is_present = 1 AND media_type = ''video'' THEN 1 ELSE 0 END), 0) AS vid_cnt, ' +
      '  COALESCE(SUM(CASE WHEN is_present = 1 AND media_type = ''audio'' THEN 1 ELSE 0 END), 0) AS aud_cnt, ' +
      '  COALESCE(SUM(CASE WHEN is_present = 1 AND media_type = ''other'' THEN 1 ELSE 0 END), 0) AS oth_cnt ' +
      'FROM files' + WhereDisk + ';';
    if ADiskId > 0 then
      Q.ParamByName('disk_id').AsLargeInt := ADiskId;
    Q.Open;
    Result.PresentFiles := Q.FieldByName('present_files').AsLargeInt;
    Result.MissingFiles := Q.FieldByName('missing_files').AsLargeInt;
    Result.TotalBytes := Q.FieldByName('total_bytes').AsLargeInt;
    Result.ImageCount := Q.FieldByName('img_cnt').AsLargeInt;
    Result.VideoCount := Q.FieldByName('vid_cnt').AsLargeInt;
    Result.AudioCount := Q.FieldByName('aud_cnt').AsLargeInt;
    Result.OtherCount := Q.FieldByName('oth_cnt').AsLargeInt;
    Q.Close;

    if ADiskId > 0 then
      Q.SQL.Text :=
        'SELECT ext, media_type, COUNT(*) AS cnt, COALESCE(SUM(size_bytes), 0) AS sz ' +
        'FROM files WHERE is_present = 1 AND disk_id = :disk_id ' +
        'GROUP BY ext, media_type ORDER BY sz DESC, cnt DESC LIMIT 10;'
    else
      Q.SQL.Text :=
        'SELECT ext, media_type, COUNT(*) AS cnt, COALESCE(SUM(size_bytes), 0) AS sz ' +
        'FROM files WHERE is_present = 1 ' +
        'GROUP BY ext, media_type ORDER BY sz DESC, cnt DESC LIMIT 10;';
    if ADiskId > 0 then
      Q.ParamByName('disk_id').AsLargeInt := ADiskId;
    Q.Open;
    Count := 0;
    while not Q.EOF do
    begin
      Inc(Count);
      SetLength(Result.TopExtensions, Count);
      Result.TopExtensions[Count - 1].Ext := Q.FieldByName('ext').AsString;
      Result.TopExtensions[Count - 1].MediaType := Q.FieldByName('media_type').AsString;
      Result.TopExtensions[Count - 1].FileCount := Q.FieldByName('cnt').AsLargeInt;
      Result.TopExtensions[Count - 1].TotalBytes := Q.FieldByName('sz').AsLargeInt;
      Q.Next;
    end;
    Q.Close;

    if FTrans.Active then
      FTrans.Commit;
  finally
    Q.Free;
  end;
end;

function TPasCatalogDb.FindFiles(const AFilter: TFindFilter): TFindResultArray;
var
  Q: TSQLQuery;
  FtsQuery, SqlText, WhereClause, ExtNorm: string;
  Count: Integer;
  Rec: TFindResultRecord;
begin
  EnsureOpen;
  Result := nil;
  Count := 0;
  FtsQuery := BuildFtsQuery(AFilter.QueryText);

  ExtNorm := LowerCase(Trim(AFilter.ExtFilter));
  if (Length(ExtNorm) > 0) and (ExtNorm[1] = '.') then
    Delete(ExtNorm, 1, 1);

  SqlText :=
    'SELECT f.id, f.disk_id, d.label AS disk_label, f.rel_path, f.filename, f.ext, ' +
    '       f.media_type, f.size_bytes, f.mtime_unix, f.is_present, ' +
    '       COALESCE(f.file_hash, '''') AS file_hash, ' +
    '       COALESCE(m.width, 0) AS width, COALESCE(m.height, 0) AS height, ' +
    '       COALESCE(m.duration_ms, 0) AS duration_ms, ' +
    '       COALESCE(m.taken_at, '''') AS taken_at ' +
    'FROM files f ' +
    'JOIN disks d ON d.id = f.disk_id ' +
    'LEFT JOIN media_meta m ON m.file_id = f.id ';

  WhereClause := ' WHERE 1=1';
  if FtsQuery <> '' then
  begin
    SqlText := SqlText + 'JOIN files_fts ON files_fts.rowid = f.id ';
    WhereClause := WhereClause + ' AND files_fts MATCH :fts_q';
  end;

  case AFilter.Presence of
    pfPresent: WhereClause := WhereClause + ' AND f.is_present = 1';
    pfMissing: WhereClause := WhereClause + ' AND f.is_present = 0';
    pfAll: ;
  end;

  if AFilter.HasMediaType then
    WhereClause := WhereClause + ' AND f.media_type = :media_type';
  if ExtNorm <> '' then
    WhereClause := WhereClause + ' AND f.ext = :ext';
  if AFilter.DiskId > 0 then
    WhereClause := WhereClause + ' AND f.disk_id = :disk_id';

  SqlText := SqlText + WhereClause;
  if FtsQuery <> '' then
    SqlText := SqlText + ' ORDER BY bm25(files_fts), d.label COLLATE NOCASE, f.rel_path'
  else
    SqlText := SqlText + ' ORDER BY d.label COLLATE NOCASE, f.rel_path';

  if AFilter.Limit > 0 then
    SqlText := SqlText + ' LIMIT :lim';
  SqlText := SqlText + ';';

  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.Transaction := FTrans;
    Q.SQL.Text := SqlText;

    if FtsQuery <> '' then
      Q.ParamByName('fts_q').AsString := FtsQuery;
    if AFilter.HasMediaType then
      Q.ParamByName('media_type').AsString := MediaTypeToStr(AFilter.MediaType);
    if ExtNorm <> '' then
      Q.ParamByName('ext').AsString := ExtNorm;
    if AFilter.DiskId > 0 then
      Q.ParamByName('disk_id').AsLargeInt := AFilter.DiskId;
    if AFilter.Limit > 0 then
      Q.ParamByName('lim').AsInteger := AFilter.Limit;

    Q.Open;
    while not Q.EOF do
    begin
      Rec.FileId := Q.FieldByName('id').AsLargeInt;
      Rec.DiskId := Q.FieldByName('disk_id').AsLargeInt;
      Rec.DiskLabel := Q.FieldByName('disk_label').AsString;
      Rec.RelPath := Q.FieldByName('rel_path').AsString;
      Rec.Filename := Q.FieldByName('filename').AsString;
      Rec.Ext := Q.FieldByName('ext').AsString;
      Rec.MediaType := Q.FieldByName('media_type').AsString;
      Rec.SizeBytes := Q.FieldByName('size_bytes').AsLargeInt;
      Rec.MtimeUnix := Q.FieldByName('mtime_unix').AsLargeInt;
      Rec.IsPresent := Q.FieldByName('is_present').AsInteger = 1;
      Rec.FileHash := Q.FieldByName('file_hash').AsString;
      Rec.Width := Q.FieldByName('width').AsInteger;
      Rec.Height := Q.FieldByName('height').AsInteger;
      Rec.DurationMs := Q.FieldByName('duration_ms').AsLargeInt;
      Rec.TakenAt := Q.FieldByName('taken_at').AsString;

      Inc(Count);
      SetLength(Result, Count);
      Result[Count - 1] := Rec;
      Q.Next;
    end;
    Q.Close;
    if FTrans.Active then
      FTrans.Commit;
  finally
    Q.Free;
  end;
end;

function TPasCatalogDb.FindDuplicates(const AFilter: TDupFilter): TDupReport;
var
  Q: TSQLQuery;
  WhereBase, GroupSelect, GroupByClause, HavingClause, JoinCond: string;
  CteSql, LimitSql, CurKey, RowKey: string;
  GrpIdx, FileIdx: Integer;
  Item: TDupFileItem;

  procedure BindCommonParams(const AQuery: TSQLQuery);
  begin
    if AFilter.DiskId > 0 then
      AQuery.ParamByName('disk_id').AsLargeInt := AFilter.DiskId;
    if AFilter.HasMediaType then
      AQuery.ParamByName('media_type').AsString := MediaTypeToStr(AFilter.MediaType);
  end;

begin
  EnsureOpen;
  Result := Default(TDupReport);
  Result.Mode := AFilter.Mode;

  WhereBase := 'f.is_present = 1';
  if AFilter.DiskId > 0 then
    WhereBase := WhereBase + ' AND f.disk_id = :disk_id';
  if AFilter.HasMediaType then
    WhereBase := WhereBase + ' AND f.media_type = :media_type';

  case AFilter.Mode of
    dmHash:
      begin
        WhereBase := WhereBase + ' AND f.file_hash IS NOT NULL';
        GroupSelect := 'f.file_hash AS grp_key, MAX(f.size_bytes) AS rep_size';
        GroupByClause := 'f.file_hash';
        JoinCond := 'f.file_hash = g.grp_key';
      end;
    dmPartial:
      begin
        WhereBase := WhereBase + ' AND f.partial_hash IS NOT NULL';
        GroupSelect := 'f.size_bytes AS rep_size, f.partial_hash AS ph, (CAST(f.size_bytes AS TEXT) || '':'' || f.partial_hash) AS grp_key';
        GroupByClause := 'f.size_bytes, f.partial_hash';
        JoinCond := 'f.size_bytes = g.rep_size AND f.partial_hash = g.ph';
      end;
    dmSize:
      begin
        WhereBase := WhereBase + ' AND f.size_bytes > 0';
        GroupSelect := 'f.size_bytes AS rep_size, CAST(f.size_bytes AS TEXT) AS grp_key';
        GroupByClause := 'f.size_bytes';
        JoinCond := 'f.size_bytes = g.rep_size';
      end;
    dmName:
      begin
        GroupSelect := 'LOWER(f.filename) AS grp_key, MAX(f.size_bytes) AS rep_size';
        GroupByClause := 'LOWER(f.filename)';
        JoinCond := 'LOWER(f.filename) = g.grp_key';
      end;
  end;

  HavingClause := 'COUNT(*) > 1';
  if AFilter.CrossDiskOnly then
    HavingClause := HavingClause + ' AND COUNT(DISTINCT f.disk_id) > 1';

  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.Transaction := FTrans;

    // Count hashed files when relevant so CLI can warn if none exist
    if AFilter.Mode = dmHash then
    begin
      Q.SQL.Text := 'SELECT COUNT(*) FROM files WHERE is_present = 1 AND file_hash IS NOT NULL;';
      Q.Open;
      Result.HashedFileCount := Q.Fields[0].AsLargeInt;
      Q.Close;
    end
    else if AFilter.Mode = dmPartial then
    begin
      Q.SQL.Text := 'SELECT COUNT(*) FROM files WHERE is_present = 1 AND partial_hash IS NOT NULL;';
      Q.Open;
      Result.HashedFileCount := Q.Fields[0].AsLargeInt;
      Q.Close;
    end;

    // 1. Totals across all matching duplicate groups
    Q.SQL.Text :=
      'SELECT COUNT(*) AS grp_cnt, ' +
      '       COALESCE(SUM(cnt - 1), 0) AS extra_cnt, ' +
      '       COALESCE(SUM(wasted), 0) AS total_wasted ' +
      'FROM (' +
      '  SELECT COUNT(*) AS cnt, (SUM(f.size_bytes) - MAX(f.size_bytes)) AS wasted ' +
      '  FROM files f ' +
      '  WHERE ' + WhereBase + ' ' +
      '  GROUP BY ' + GroupByClause + ' ' +
      '  HAVING ' + HavingClause +
      ');';
    BindCommonParams(Q);
    Q.Open;
    Result.GroupCount := Q.FieldByName('grp_cnt').AsLargeInt;
    Result.ExtraFileCount := Q.FieldByName('extra_cnt').AsLargeInt;
    Result.TotalWastedBytes := Q.FieldByName('total_wasted').AsLargeInt;
    Q.Close;

    if Result.GroupCount = 0 then
    begin
      if FTrans.Active then
        FTrans.Commit;
      Exit;
    end;

    // 2. Fetch member rows for top N duplicate groups in one query
    if AFilter.Limit > 0 then
      LimitSql := ' LIMIT :lim'
    else
      LimitSql := '';

    CteSql :=
      'WITH dup_groups AS (' +
      '  SELECT ' + GroupSelect + ', COUNT(*) AS cnt, (SUM(f.size_bytes) - MAX(f.size_bytes)) AS wasted ' +
      '  FROM files f ' +
      '  WHERE ' + WhereBase + ' ' +
      '  GROUP BY ' + GroupByClause + ' ' +
      '  HAVING ' + HavingClause + ' ' +
      '  ORDER BY wasted DESC, cnt DESC, grp_key ASC' + LimitSql + ' ' +
      ') ' +
      'SELECT g.grp_key, g.cnt, g.rep_size, g.wasted, ' +
      '       f.id AS file_id, f.disk_id, d.label AS disk_label, ' +
      '       f.rel_path, f.size_bytes, COALESCE(f.file_hash, '''') AS file_hash ' +
      'FROM dup_groups g ' +
      'JOIN files f ON ' + JoinCond + ' AND ' + WhereBase + ' ' +
      'JOIN disks d ON d.id = f.disk_id ' +
      'ORDER BY g.wasted DESC, g.cnt DESC, g.grp_key ASC, d.label COLLATE NOCASE, f.rel_path;';

    Q.SQL.Text := CteSql;
    BindCommonParams(Q);
    if AFilter.Limit > 0 then
      Q.ParamByName('lim').AsInteger := AFilter.Limit;

    Q.Open;
    CurKey := '';
    GrpIdx := -1;
    while not Q.EOF do
    begin
      RowKey := Q.FieldByName('grp_key').AsString;
      if (GrpIdx < 0) or (RowKey <> CurKey) then
      begin
        Inc(GrpIdx);
        SetLength(Result.Groups, GrpIdx + 1);
        Result.Groups[GrpIdx] := Default(TDupGroup);
        Result.Groups[GrpIdx].GroupKey := RowKey;
        Result.Groups[GrpIdx].CopyCount := Q.FieldByName('cnt').AsLargeInt;
        Result.Groups[GrpIdx].SizeBytes := Q.FieldByName('rep_size').AsLargeInt;
        Result.Groups[GrpIdx].WastedBytes := Q.FieldByName('wasted').AsLargeInt;
        CurKey := RowKey;
      end;

      Item.FileId := Q.FieldByName('file_id').AsLargeInt;
      Item.DiskId := Q.FieldByName('disk_id').AsLargeInt;
      Item.DiskLabel := Q.FieldByName('disk_label').AsString;
      Item.RelPath := Q.FieldByName('rel_path').AsString;
      Item.SizeBytes := Q.FieldByName('size_bytes').AsLargeInt;
      Item.FileHash := Q.FieldByName('file_hash').AsString;

      FileIdx := Length(Result.Groups[GrpIdx].Files);
      SetLength(Result.Groups[GrpIdx].Files, FileIdx + 1);
      Result.Groups[GrpIdx].Files[FileIdx] := Item;
      Q.Next;
    end;
    Q.Close;

    if FTrans.Active then
      FTrans.Commit;
  finally
    Q.Free;
  end;
end;

end.
