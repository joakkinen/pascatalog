unit uCli;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, Classes, StrUtils, fpjson, uTypes, uDatabase, uScanner;

type
  TCliOptions = record
    DbPath: string;
    JsonOutput: Boolean;
    ShowHelp: Boolean;
    ShowVersion: Boolean;
    DiskIdFilter: Int64;
    LabelOverride: string;
    ComputeHash: Boolean;
    ExtractMeta: Boolean;
    IncludeHidden: Boolean;
    ShowProgress: Boolean;
    HasMediaType: Boolean;
    MediaType: TMediaType;
    ExtFilter: string;
    Presence: TPresenceFilter;
    HasLimit: Boolean;
    Limit: Integer;
    DupMode: TDupMode;
    CrossDiskOnly: Boolean;
    Command: string;
    Args: array of string;
  end;

function ParseCliArgs(const AParams: array of string; out AOpts: TCliOptions; out AError: string): Boolean;
function RunCli(const AOpts: TCliOptions): Integer;
procedure PrintUsage;

implementation

procedure PrintUsage;
begin
  WriteLn('Uso: pascatalog [opciones globales] <comando> [argumentos]');
  WriteLn;
  WriteLn('Comandos:');
  WriteLn('  init                       Inicializa la base de datos del catálogo');
  WriteLn('  scan <ruta> [opciones]     Escanea un directorio o disco externo');
  WriteLn('    --label <nombre>           Etiqueta legible para el disco');
  WriteLn('    --hash                     Calcula hash parcial y completo (SHA-1)');
  WriteLn('    --meta                     Extrae metadatos (ffprobe / exiftool)');
  WriteLn('    --include-hidden           Incluye archivos y carpetas ocultos');
  WriteLn('    -p, --progress             Muestra barra de progreso durante el escaneo');
  WriteLn('  disks                      Lista los discos registrados en el catálogo');
  WriteLn('  find [consulta] [opciones] Busca archivos en el catálogo (FTS5)');
  WriteLn('    --type <tipo>              Filtra por tipo: image, video, audio, other');
  WriteLn('    --ext <ext>                Filtra por extensión (ej. jpg, mkv, flac)');
  WriteLn('    --disk <id>                Filtra por ID de disco');
  WriteLn('    --missing | --all          Muestra archivos ausentes (is_present=0) o todos');
  WriteLn('    --limit <N>                Máximo de resultados (por defecto 100; 0=todos)');
  WriteLn('  duplicates [opciones]      Detecta archivos duplicados');
  WriteLn('    --by <criterio>            hash (defecto), partial, size o name');
  WriteLn('    --disk <id>                Restringe a archivos del disco indicado');
  WriteLn('    --type <tipo>              Filtra por tipo: image, video, audio, other');
  WriteLn('    --cross-disk               Solo duplicados presentes en más de un disco');
  WriteLn('    --limit <N>                Máximo de grupos (por defecto 50; 0=todos)');
  WriteLn('  stats [--disk <id>]        Muestra estadísticas de la colección');
  WriteLn('  help                       Muestra esta ayuda');
  WriteLn;
  WriteLn('Opciones globales:');
  WriteLn('  --db <ruta>                Ruta a la base de datos SQLite');
  WriteLn('                             (por defecto: ', DefaultDbPath, ')');
  WriteLn('  --json                     Devuelve la salida en formato JSON');
  WriteLn('  -h, --help                 Muestra esta ayuda');
  WriteLn('  -v, --version              Muestra la versión del programa');
end;

function TryParseMediaType(const AStr: string; out AType: TMediaType): Boolean;
var
  Lower: string;
begin
  Lower := LowerCase(Trim(AStr));
  if Lower = 'image' then begin AType := mtImage; Exit(True); end;
  if Lower = 'video' then begin AType := mtVideo; Exit(True); end;
  if Lower = 'audio' then begin AType := mtAudio; Exit(True); end;
  if Lower = 'other' then begin AType := mtOther; Exit(True); end;
  AType := mtOther;
  Result := False;
end;

function TryParseDupMode(const AStr: string; out AMode: TDupMode): Boolean;
var
  Lower: string;
begin
  Lower := LowerCase(Trim(AStr));
  if Lower = 'hash' then begin AMode := dmHash; Exit(True); end;
  if Lower = 'partial' then begin AMode := dmPartial; Exit(True); end;
  if Lower = 'size' then begin AMode := dmSize; Exit(True); end;
  if Lower = 'name' then begin AMode := dmName; Exit(True); end;
  AMode := dmHash;
  Result := False;
end;

function ParseCliArgs(const AParams: array of string; out AOpts: TCliOptions; out AError: string): Boolean;
var
  I, ArgCount, LimVal: Integer;
  P, Val: string;
  ExpectingValFor: string;
  EndOfFlags: Boolean;
begin
  Result := False;
  AError := '';
  AOpts := Default(TCliOptions);
  AOpts.DbPath := DefaultDbPath;
  AOpts.Presence := pfPresent;
  AOpts.DupMode := dmHash;
  ArgCount := 0;
  ExpectingValFor := '';
  EndOfFlags := False;

  I := Low(AParams);
  while I <= High(AParams) do
  begin
    P := AParams[I];
    if ExpectingValFor <> '' then
    begin
      if ExpectingValFor = '--db' then
        AOpts.DbPath := P
      else if ExpectingValFor = '--label' then
        AOpts.LabelOverride := P
      else if ExpectingValFor = '--ext' then
        AOpts.ExtFilter := P
      else if ExpectingValFor = '--type' then
      begin
        if not TryParseMediaType(P, AOpts.MediaType) then
        begin
          AError := 'Valor inválido para --type (usa image, video, audio u other): ' + P;
          Exit;
        end;
        AOpts.HasMediaType := True;
      end
      else if ExpectingValFor = '--by' then
      begin
        if not TryParseDupMode(P, AOpts.DupMode) then
        begin
          AError := 'Valor inválido para --by (usa hash, partial, size o name): ' + P;
          Exit;
        end;
      end
      else if ExpectingValFor = '--limit' then
      begin
        if not TryStrToInt(P, LimVal) or (LimVal < 0) then
        begin
          AError := 'Valor inválido para --limit: ' + P;
          Exit;
        end;
        AOpts.HasLimit := True;
        AOpts.Limit := LimVal;
      end
      else if ExpectingValFor = '--disk' then
      begin
        if not TryStrToInt64(P, AOpts.DiskIdFilter) or (AOpts.DiskIdFilter <= 0) then
        begin
          AError := 'Valor inválido para --disk: ' + P;
          Exit;
        end;
      end;
      ExpectingValFor := '';
      Inc(I);
      Continue;
    end;

    if (not EndOfFlags) and (P = '--') then
    begin
      EndOfFlags := True;
      Inc(I);
      Continue;
    end;

    if not EndOfFlags then
    begin
      if (P = '-h') or (P = '--help') then
      begin
        AOpts.ShowHelp := True;
        Inc(I);
        Continue;
      end
      else if (P = '-v') or (P = '--version') then
      begin
        AOpts.ShowVersion := True;
        Inc(I);
        Continue;
      end
      else if P = '--json' then
      begin
        AOpts.JsonOutput := True;
        Inc(I);
        Continue;
      end
      else if P = '--hash' then
      begin
        AOpts.ComputeHash := True;
        Inc(I);
        Continue;
      end
      else if P = '--meta' then
      begin
        AOpts.ExtractMeta := True;
        Inc(I);
        Continue;
      end
      else if P = '--include-hidden' then
      begin
        AOpts.IncludeHidden := True;
        Inc(I);
        Continue;
      end
      else if (P = '--progress') or (P = '-p') then
      begin
        AOpts.ShowProgress := True;
        Inc(I);
        Continue;
      end
      else if P = '--missing' then
      begin
        AOpts.Presence := pfMissing;
        Inc(I);
        Continue;
      end
      else if P = '--all' then
      begin
        AOpts.Presence := pfAll;
        Inc(I);
        Continue;
      end
      else if P = '--cross-disk' then
      begin
        AOpts.CrossDiskOnly := True;
        Inc(I);
        Continue;
      end
      else if P = '--db' then
      begin
        ExpectingValFor := '--db';
        Inc(I);
        Continue;
      end
      else if Pos('--db=', P) = 1 then
      begin
        Val := Copy(P, 6, Length(P));
        if Val = '' then
        begin
          AError := 'La opción --db= requiere una ruta.';
          Exit;
        end;
        AOpts.DbPath := Val;
        Inc(I);
        Continue;
      end
      else if P = '--label' then
      begin
        ExpectingValFor := '--label';
        Inc(I);
        Continue;
      end
      else if Pos('--label=', P) = 1 then
      begin
        AOpts.LabelOverride := Copy(P, 9, Length(P));
        Inc(I);
        Continue;
      end
      else if P = '--type' then
      begin
        ExpectingValFor := '--type';
        Inc(I);
        Continue;
      end
      else if Pos('--type=', P) = 1 then
      begin
        Val := Copy(P, 8, Length(P));
        if not TryParseMediaType(Val, AOpts.MediaType) then
        begin
          AError := 'Valor inválido para --type (usa image, video, audio u other): ' + Val;
          Exit;
        end;
        AOpts.HasMediaType := True;
        Inc(I);
        Continue;
      end
      else if P = '--ext' then
      begin
        ExpectingValFor := '--ext';
        Inc(I);
        Continue;
      end
      else if Pos('--ext=', P) = 1 then
      begin
        AOpts.ExtFilter := Copy(P, 7, Length(P));
        Inc(I);
        Continue;
      end
      else if P = '--by' then
      begin
        ExpectingValFor := '--by';
        Inc(I);
        Continue;
      end
      else if Pos('--by=', P) = 1 then
      begin
        Val := Copy(P, 6, Length(P));
        if not TryParseDupMode(Val, AOpts.DupMode) then
        begin
          AError := 'Valor inválido para --by (usa hash, partial, size o name): ' + Val;
          Exit;
        end;
        Inc(I);
        Continue;
      end
      else if P = '--limit' then
      begin
        ExpectingValFor := '--limit';
        Inc(I);
        Continue;
      end
      else if Pos('--limit=', P) = 1 then
      begin
        Val := Copy(P, 9, Length(P));
        if not TryStrToInt(Val, LimVal) or (LimVal < 0) then
        begin
          AError := 'Valor inválido para --limit: ' + Val;
          Exit;
        end;
        AOpts.HasLimit := True;
        AOpts.Limit := LimVal;
        Inc(I);
        Continue;
      end
      else if P = '--disk' then
      begin
        ExpectingValFor := '--disk';
        Inc(I);
        Continue;
      end
      else if Pos('--disk=', P) = 1 then
      begin
        Val := Copy(P, 8, Length(P));
        if not TryStrToInt64(Val, AOpts.DiskIdFilter) or (AOpts.DiskIdFilter <= 0) then
        begin
          AError := 'Valor inválido para --disk: ' + Val;
          Exit;
        end;
        Inc(I);
        Continue;
      end
      else if (Length(P) > 0) and (P[1] = '-') then
      begin
        AError := 'Opción desconocida: ' + P;
        Exit;
      end;
    end;

    if AOpts.Command = '' then
      AOpts.Command := LowerCase(P)
    else
    begin
      Inc(ArgCount);
      SetLength(AOpts.Args, ArgCount);
      AOpts.Args[ArgCount - 1] := P;
    end;
    Inc(I);
  end;

  if ExpectingValFor <> '' then
  begin
    AError := 'Falta un valor para la opción ' + ExpectingValFor;
    Exit;
  end;

  Result := True;
end;

function CmdInit(const AOpts: TCliOptions): Integer;
var
  Db: TPasCatalogDb;
  Version: Integer;
  JsonObj: TJSONObject;
begin
  Db := TPasCatalogDb.Create(AOpts.DbPath);
  try
    Db.Open(True);
    Db.InitSchema;
    Version := Db.GetSchemaVersion;
    if AOpts.JsonOutput then
    begin
      JsonObj := TJSONObject.Create;
      try
        JsonObj.Add('status', 'ok');
        JsonObj.Add('db_path', AOpts.DbPath);
        JsonObj.Add('schema_version', Version);
        WriteLn(JsonObj.AsJSON);
      finally
        JsonObj.Free;
      end;
    end
    else
    begin
      WriteLn('Base de datos inicializada correctamente.');
      WriteLn('  Ruta:    ', AOpts.DbPath);
      WriteLn('  Esquema: v', Version);
    end;
    Result := 0;
  finally
    Db.Free;
  end;
end;

type
  TProgressState = record
    StartTick: QWord;
    LastDrawTick: QWord;
    HasDrawn: Boolean;
  end;
  PProgressState = ^TProgressState;

function TruncateName(const AName: string; const AMaxChars: Integer): string;
begin
  if Length(AName) <= AMaxChars then
    Result := AName
  else if AMaxChars > 3 then
    Result := '...' + Copy(AName, Length(AName) - (AMaxChars - 4), AMaxChars - 3)
  else
    Result := Copy(AName, 1, AMaxChars);
end;

function RenderProgressBar(const APct, AWidth: Integer): string;
var
  Filled, Empty: Integer;
begin
  if APct <= 0 then
    Filled := 0
  else if APct >= 100 then
    Filled := AWidth
  else
    Filled := (APct * AWidth) div 100;
  Empty := AWidth - Filled;
  if (Filled > 0) and (Filled < AWidth) then
    Result := '[' + StringOfChar('=', Filled - 1) + '>' + StringOfChar(' ', Empty) + ']'
  else
    Result := '[' + StringOfChar('=', Filled) + StringOfChar(' ', Empty) + ']';
end;

procedure CliScanProgressCallback(const AInfo: TScanProgressInfo; AUserData: Pointer);
var
  State: PProgressState;
  NowTick, ElapsedMs: QWord;
  Pct: Integer;
  Bar, ElapsedStr, Line: string;
  IsFinal: Boolean;
begin
  State := PProgressState(AUserData);
  NowTick := GetTickCount64;
  IsFinal := (AInfo.Phase = spScanning) and (AInfo.TotalFiles > 0) and
             (AInfo.ProcessedFiles >= AInfo.TotalFiles);

  if State^.HasDrawn and (not IsFinal) and (AInfo.CurrentFile <> '') and
     ((NowTick - State^.LastDrawTick) < 100) then
    Exit;

  State^.LastDrawTick := NowTick;
  State^.HasDrawn := True;

  if AInfo.Phase = spDiscovering then
  begin
    Line := Format('Preparando escaneo: %d archivos (%s)...', [
      AInfo.TotalFiles,
      FormatBytes(AInfo.TotalBytes)
    ]);
    Write(StdErr, #13, Line, #27'[K');
    Flush(StdErr);
    Exit;
  end;

  if AInfo.TotalFiles > 0 then
    Pct := Integer((AInfo.ProcessedFiles * 100) div AInfo.TotalFiles)
  else
    Pct := 100;

  ElapsedMs := NowTick - State^.StartTick;
  ElapsedStr := FormatDurationMs(Int64(ElapsedMs));
  if ElapsedStr = '' then
    ElapsedStr := '00:00';

  Bar := RenderProgressBar(Pct, 24);
  Line := Format('%s %3d%% (%d/%d) %s/%s | %s | %s', [
    Bar,
    Pct,
    AInfo.ProcessedFiles,
    AInfo.TotalFiles,
    FormatBytes(AInfo.ProcessedBytes),
    FormatBytes(AInfo.TotalBytes),
    ElapsedStr,
    TruncateName(AInfo.CurrentFile, 24)
  ]);
  Write(StdErr, #13, Line, #27'[K');
  if IsFinal then
    WriteLn(StdErr);
  Flush(StdErr);
end;

function CmdScan(const AOpts: TCliOptions): Integer;
var
  Db: TPasCatalogDb;
  ScanOpts: TScanOptions;
  Summary: TScanSummary;
  JsonObj: TJSONObject;
  ProgState: TProgressState;
begin
  if Length(AOpts.Args) = 0 then
  begin
    WriteLn(StdErr, 'Error: "scan" requiere indicar la ruta a escanear. Ej: pascatalog scan /mnt/disco');
    Exit(1);
  end;

  ScanOpts := Default(TScanOptions);
  ScanOpts.RootPath := AOpts.Args[0];
  ScanOpts.LabelOverride := AOpts.LabelOverride;
  ScanOpts.ComputeHash := AOpts.ComputeHash;
  ScanOpts.ExtractMeta := AOpts.ExtractMeta;
  ScanOpts.IncludeHidden := AOpts.IncludeHidden;
  ScanOpts.ShowProgress := AOpts.ShowProgress;
  if AOpts.ShowProgress then
  begin
    ProgState := Default(TProgressState);
    ProgState.StartTick := GetTickCount64;
    ScanOpts.OnProgress := @CliScanProgressCallback;
    ScanOpts.ProgressUserData := @ProgState;
  end;

  Db := TPasCatalogDb.Create(AOpts.DbPath);
  try
    Db.Open(False);
    if Db.GetSchemaVersion < 1 then
      raise Exception.Create('La base de datos no está inicializada. Ejecuta "pascatalog init" primero.');

    try
      Summary := ExecuteScan(Db, ScanOpts);
    except
      if AOpts.ShowProgress and ProgState.HasDrawn then
      begin
        WriteLn(StdErr);
        Flush(StdErr);
      end;
      raise;
    end;
    if AOpts.ShowProgress and ProgState.HasDrawn and (Summary.FilesSeen = 0) then
    begin
      Write(StdErr, #13#27'[K');
      Flush(StdErr);
    end;

    if AOpts.JsonOutput then
    begin
      JsonObj := TJSONObject.Create;
      try
        JsonObj.Add('disk_id', Summary.DiskId);
        JsonObj.Add('scan_id', Summary.ScanId);
        JsonObj.Add('uuid', Summary.DiskUuid);
        JsonObj.Add('label', Summary.DiskLabel);
        JsonObj.Add('mount_point', Summary.MountPoint);
        JsonObj.Add('root_rel_path', Summary.RootRelPath);
        JsonObj.Add('files_seen', Summary.FilesSeen);
        JsonObj.Add('files_added', Summary.FilesAdded);
        JsonObj.Add('files_updated', Summary.FilesUpdated);
        JsonObj.Add('files_unchanged', Summary.FilesUnchanged);
        JsonObj.Add('files_restored', Summary.FilesRestored);
        JsonObj.Add('files_deleted', Summary.FilesDeleted);
        JsonObj.Add('hashed_files', Summary.HashedFiles);
        JsonObj.Add('meta_extracted', Summary.MetaExtracted);
        JsonObj.Add('total_bytes_seen', Summary.TotalBytesSeen);
        JsonObj.Add('errors', Summary.ErrorCount);
        WriteLn(JsonObj.AsJSON);
      finally
        JsonObj.Free;
      end;
    end
    else
    begin
      WriteLn('Escaneo completado.');
      WriteLn('  Disco:       [', Summary.DiskId, '] ', Summary.DiskLabel, ' (', Summary.DiskUuid, ')');
      WriteLn('  Punto base:  ', Summary.MountPoint,
              IfThen(Summary.RootRelPath <> '', ' [subcarpeta: ' + Summary.RootRelPath + ']', ''));
      WriteLn('  Vistos:      ', Summary.FilesSeen, ' archivos (', FormatBytes(Summary.TotalBytesSeen), ')');
      WriteLn('  Nuevos:      ', Summary.FilesAdded,
              ' | Actualizados: ', Summary.FilesUpdated,
              ' | Sin cambios: ', Summary.FilesUnchanged,
              ' | Restaurados: ', Summary.FilesRestored,
              ' | Ausentes (is_present=0): ', Summary.FilesDeleted);
      if AOpts.ComputeHash or AOpts.ExtractMeta or (Summary.ErrorCount > 0) then
        WriteLn('  Hashes: ', Summary.HashedFiles,
                ' | Metadatos: ', Summary.MetaExtracted,
                ' | Errores: ', Summary.ErrorCount);
    end;
    Result := 0;
  finally
    Db.Free;
  end;
end;

function CmdDisks(const AOpts: TCliOptions): Integer;
var
  Db: TPasCatalogDb;
  Disks: TDiskArray;
  I: Integer;
  Arr: TJSONArray;
  Item: TJSONObject;
begin
  Db := TPasCatalogDb.Create(AOpts.DbPath);
  try
    Db.Open(False);
    Disks := Db.ListDisks;
    if AOpts.JsonOutput then
    begin
      Arr := TJSONArray.Create;
      try
        for I := 0 to High(Disks) do
        begin
          Item := TJSONObject.Create;
          Item.Add('id', Disks[I].Id);
          Item.Add('uuid', Disks[I].Uuid);
          Item.Add('label', Disks[I].LabelName);
          Item.Add('fs_label', Disks[I].FsLabel);
          Item.Add('model', Disks[I].Model);
          if Disks[I].HasTotalBytes then
            Item.Add('total_bytes', Disks[I].TotalBytes)
          else
            Item.Add('total_bytes', TJSONNull.Create);
          Item.Add('last_mount_point', Disks[I].LastMountPoint);
          Item.Add('last_scanned_at', Disks[I].LastScannedAt);
          Item.Add('file_count', Disks[I].FileCount);
          Item.Add('used_bytes', Disks[I].UsedBytes);
          Arr.Add(Item);
        end;
        WriteLn(Arr.AsJSON);
      finally
        Arr.Free;
      end;
    end
    else
    begin
      if Length(Disks) = 0 then
        WriteLn('No hay discos registrados todavía. Usa "pascatalog scan <ruta>".')
      else
      begin
        WriteLn(Format('%-4s %-18s %-12s %-12s %-20s %s',
          ['ID', 'ETIQUETA', 'ARCHIVOS', 'TAMAÑO', 'ÚLTIMO ESCANEO', 'UUID']));
        WriteLn(StringOfChar('-', 88));
        for I := 0 to High(Disks) do
        begin
          WriteLn(Format('%-4d %-18s %-12d %-12s %-20s %s', [
            Disks[I].Id,
            Copy(Disks[I].LabelName, 1, 18),
            Disks[I].FileCount,
            FormatBytes(Disks[I].UsedBytes),
            Copy(Disks[I].LastScannedAt, 1, 19),
            Disks[I].Uuid
          ]));
        end;
      end;
    end;
    Result := 0;
  finally
    Db.Free;
  end;
end;

function CmdFind(const AOpts: TCliOptions): Integer;
var
  Db: TPasCatalogDb;
  Filter: TFindFilter;
  Rows: TFindResultArray;
  I: Integer;
  QueryStr, MetaSuffix, StatusTag: string;
  Arr: TJSONArray;
  Obj: TJSONObject;
begin
  QueryStr := '';
  for I := 0 to High(AOpts.Args) do
  begin
    if QueryStr <> '' then
      QueryStr := QueryStr + ' ';
    QueryStr := QueryStr + AOpts.Args[I];
  end;
  QueryStr := Trim(QueryStr);

  if (QueryStr = '') and (not AOpts.HasMediaType) and (Trim(AOpts.ExtFilter) = '') and
     (AOpts.DiskIdFilter = 0) and (AOpts.Presence = pfPresent) and (not AOpts.HasLimit) then
  begin
    WriteLn(StdErr, 'Error: indica una consulta o algún filtro (--type, --ext, --disk, --missing, --all).');
    Exit(1);
  end;

  Filter := Default(TFindFilter);
  Filter.QueryText := QueryStr;
  Filter.HasMediaType := AOpts.HasMediaType;
  Filter.MediaType := AOpts.MediaType;
  Filter.ExtFilter := AOpts.ExtFilter;
  Filter.DiskId := AOpts.DiskIdFilter;
  Filter.Presence := AOpts.Presence;
  if AOpts.HasLimit then
    Filter.Limit := AOpts.Limit
  else
    Filter.Limit := 100;

  Db := TPasCatalogDb.Create(AOpts.DbPath);
  try
    Db.Open(False);
    Rows := Db.FindFiles(Filter);
    if AOpts.JsonOutput then
    begin
      Arr := TJSONArray.Create;
      try
        for I := 0 to High(Rows) do
        begin
          Obj := TJSONObject.Create;
          Obj.Add('file_id', Rows[I].FileId);
          Obj.Add('disk_id', Rows[I].DiskId);
          Obj.Add('disk_label', Rows[I].DiskLabel);
          Obj.Add('rel_path', Rows[I].RelPath);
          Obj.Add('filename', Rows[I].Filename);
          Obj.Add('ext', Rows[I].Ext);
          Obj.Add('media_type', Rows[I].MediaType);
          Obj.Add('size_bytes', Rows[I].SizeBytes);
          Obj.Add('mtime_unix', Rows[I].MtimeUnix);
          Obj.Add('is_present', Rows[I].IsPresent);
          if Rows[I].FileHash <> '' then
            Obj.Add('file_hash', Rows[I].FileHash)
          else
            Obj.Add('file_hash', TJSONNull.Create);
          if (Rows[I].Width > 0) and (Rows[I].Height > 0) then
          begin
            Obj.Add('width', Rows[I].Width);
            Obj.Add('height', Rows[I].Height);
          end;
          if Rows[I].DurationMs > 0 then
            Obj.Add('duration_ms', Rows[I].DurationMs);
          if Rows[I].TakenAt <> '' then
            Obj.Add('taken_at', Rows[I].TakenAt);
          Arr.Add(Obj);
        end;
        WriteLn(Arr.AsJSON);
      finally
        Arr.Free;
      end;
    end
    else
    begin
      if Length(Rows) = 0 then
        WriteLn('No se encontraron archivos que coincidan con la búsqueda.')
      else
      begin
        WriteLn(Format('%-16s %-7s %-11s %s', ['DISCO', 'TIPO', 'TAMAÑO', 'RUTA']));
        WriteLn(StringOfChar('-', 88));
        for I := 0 to High(Rows) do
        begin
          MetaSuffix := '';
          if (Rows[I].Width > 0) and (Rows[I].Height > 0) then
            MetaSuffix := MetaSuffix + Format(' [%dx%d]', [Rows[I].Width, Rows[I].Height]);
          if Rows[I].DurationMs > 0 then
            MetaSuffix := MetaSuffix + ' [' + FormatDurationMs(Rows[I].DurationMs) + ']';
          if Rows[I].IsPresent then
            StatusTag := ''
          else
            StatusTag := ' [AUSENTE]';

          WriteLn(Format('%-16s %-7s %-11s %s%s%s', [
            Copy(Rows[I].DiskLabel, 1, 16),
            Rows[I].MediaType,
            FormatBytes(Rows[I].SizeBytes),
            Rows[I].RelPath,
            MetaSuffix,
            StatusTag
          ]));
        end;
        WriteLn;
        WriteLn('Total mostrado: ', Length(Rows),
                IfThen((Filter.Limit > 0) and (Length(Rows) = Filter.Limit),
                  ' (límite alcanzado; usa --limit 0 para ver todos)', ''));
      end;
    end;
    Result := 0;
  finally
    Db.Free;
  end;
end;

function CmdDuplicates(const AOpts: TCliOptions): Integer;
var
  Db: TPasCatalogDb;
  Filter: TDupFilter;
  Report: TDupReport;
  I, J: Integer;
  RootObj, GrpObj, FileObj: TJSONObject;
  GrpArr, FileArr: TJSONArray;
begin
  Filter := Default(TDupFilter);
  Filter.Mode := AOpts.DupMode;
  Filter.DiskId := AOpts.DiskIdFilter;
  Filter.HasMediaType := AOpts.HasMediaType;
  Filter.MediaType := AOpts.MediaType;
  Filter.CrossDiskOnly := AOpts.CrossDiskOnly;
  if AOpts.HasLimit then
    Filter.Limit := AOpts.Limit
  else
    Filter.Limit := 50;

  Db := TPasCatalogDb.Create(AOpts.DbPath);
  try
    Db.Open(False);
    Report := Db.FindDuplicates(Filter);

    if AOpts.JsonOutput then
    begin
      RootObj := TJSONObject.Create;
      try
        RootObj.Add('mode', DupModeToStr(Report.Mode));
        RootObj.Add('group_count', Report.GroupCount);
        RootObj.Add('extra_file_count', Report.ExtraFileCount);
        RootObj.Add('total_wasted_bytes', Report.TotalWastedBytes);
        GrpArr := TJSONArray.Create;
        for I := 0 to High(Report.Groups) do
        begin
          GrpObj := TJSONObject.Create;
          GrpObj.Add('key', Report.Groups[I].GroupKey);
          GrpObj.Add('count', Report.Groups[I].CopyCount);
          GrpObj.Add('size_bytes', Report.Groups[I].SizeBytes);
          GrpObj.Add('wasted_bytes', Report.Groups[I].WastedBytes);
          FileArr := TJSONArray.Create;
          for J := 0 to High(Report.Groups[I].Files) do
          begin
            FileObj := TJSONObject.Create;
            FileObj.Add('file_id', Report.Groups[I].Files[J].FileId);
            FileObj.Add('disk_id', Report.Groups[I].Files[J].DiskId);
            FileObj.Add('disk_label', Report.Groups[I].Files[J].DiskLabel);
            FileObj.Add('rel_path', Report.Groups[I].Files[J].RelPath);
            FileObj.Add('size_bytes', Report.Groups[I].Files[J].SizeBytes);
            if Report.Groups[I].Files[J].FileHash <> '' then
              FileObj.Add('file_hash', Report.Groups[I].Files[J].FileHash)
            else
              FileObj.Add('file_hash', TJSONNull.Create);
            FileArr.Add(FileObj);
          end;
          GrpObj.Add('files', FileArr);
          GrpArr.Add(GrpObj);
        end;
        RootObj.Add('groups', GrpArr);
        WriteLn(RootObj.AsJSON);
      finally
        RootObj.Free;
      end;
    end
    else
    begin
      if (Report.Mode in [dmHash, dmPartial]) and (Report.HashedFileCount = 0) then
      begin
        WriteLn('No hay archivos con hash calculado todavía en el catálogo.');
        WriteLn('Ejecuta "pascatalog scan <ruta> --hash" o usa "pascatalog duplicates --by size".');
        Exit(0);
      end;

      if Report.GroupCount = 0 then
        WriteLn('No se encontraron duplicados con el criterio "', DupModeToStr(Report.Mode), '".')
      else
      begin
        WriteLn('Duplicados detectados (criterio: ', DupModeToStr(Report.Mode), '):');
        WriteLn('  Grupos: ', Report.GroupCount,
                ' | Copias extra: ', Report.ExtraFileCount,
                ' | Espacio recuperable aprox.: ', FormatBytes(Report.TotalWastedBytes));
        WriteLn;
        for I := 0 to High(Report.Groups) do
        begin
          WriteLn(Format('[%d] %d copias | %s (recuperable: %s) | clave: %s', [
            I + 1,
            Report.Groups[I].CopyCount,
            FormatBytes(Report.Groups[I].SizeBytes),
            FormatBytes(Report.Groups[I].WastedBytes),
            Report.Groups[I].GroupKey
          ]));
          for J := 0 to High(Report.Groups[I].Files) do
          begin
            WriteLn(Format('    - [%s] %s (%s)', [
              Report.Groups[I].Files[J].DiskLabel,
              Report.Groups[I].Files[J].RelPath,
              FormatBytes(Report.Groups[I].Files[J].SizeBytes)
            ]));
          end;
        end;
        if (Filter.Limit > 0) and (Report.GroupCount > Length(Report.Groups)) then
          WriteLn(Format('Mostrando %d de %d grupos (usa --limit 0 para ver todos).',
            [Length(Report.Groups), Report.GroupCount]));
      end;
    end;
    Result := 0;
  finally
    Db.Free;
  end;
end;

function CmdStats(const AOpts: TCliOptions): Integer;
var
  Db: TPasCatalogDb;
  Stats: TCatalogStats;
  I: Integer;
  RootObj, CountsObj, ExtObj: TJSONObject;
  ExtArr: TJSONArray;
begin
  Db := TPasCatalogDb.Create(AOpts.DbPath);
  try
    Db.Open(False);
    Stats := Db.GetCatalogStats(AOpts.DiskIdFilter);
    if AOpts.JsonOutput then
    begin
      RootObj := TJSONObject.Create;
      try
        RootObj.Add('disks', Stats.DiskCount);
        RootObj.Add('present_files', Stats.PresentFiles);
        RootObj.Add('missing_files', Stats.MissingFiles);
        RootObj.Add('total_bytes', Stats.TotalBytes);

        CountsObj := TJSONObject.Create;
        CountsObj.Add('image', Stats.ImageCount);
        CountsObj.Add('video', Stats.VideoCount);
        CountsObj.Add('audio', Stats.AudioCount);
        CountsObj.Add('other', Stats.OtherCount);
        RootObj.Add('by_media_type', CountsObj);

        ExtArr := TJSONArray.Create;
        for I := 0 to High(Stats.TopExtensions) do
        begin
          ExtObj := TJSONObject.Create;
          ExtObj.Add('ext', Stats.TopExtensions[I].Ext);
          ExtObj.Add('media_type', Stats.TopExtensions[I].MediaType);
          ExtObj.Add('file_count', Stats.TopExtensions[I].FileCount);
          ExtObj.Add('total_bytes', Stats.TopExtensions[I].TotalBytes);
          ExtArr.Add(ExtObj);
        end;
        RootObj.Add('top_extensions', ExtArr);
        WriteLn(RootObj.AsJSON);
      finally
        RootObj.Free;
      end;
    end
    else
    begin
      WriteLn('Resumen del catálogo (', AOpts.DbPath, '):');
      WriteLn('  Discos registrados: ', Stats.DiskCount);
      WriteLn('  Archivos activos:   ', Stats.PresentFiles, ' (', FormatBytes(Stats.TotalBytes), ')');
      WriteLn('  Archivos ausentes:  ', Stats.MissingFiles);
      WriteLn('  Por tipo:           imagen=', Stats.ImageCount,
              ' | vídeo=', Stats.VideoCount,
              ' | audio=', Stats.AudioCount,
              ' | otros=', Stats.OtherCount);
      if Length(Stats.TopExtensions) > 0 then
      begin
        WriteLn;
        WriteLn('  Top extensiones:');
        for I := 0 to High(Stats.TopExtensions) do
        begin
          WriteLn(Format('    .%-8s %-8s %8d archivos  %s', [
            Stats.TopExtensions[I].Ext,
            Stats.TopExtensions[I].MediaType,
            Stats.TopExtensions[I].FileCount,
            FormatBytes(Stats.TopExtensions[I].TotalBytes)
          ]));
        end;
      end;
    end;
    Result := 0;
  finally
    Db.Free;
  end;
end;

function RunCli(const AOpts: TCliOptions): Integer;
begin
  if AOpts.ShowVersion then
  begin
    WriteLn(APP_NAME, ' ', APP_VERSION);
    Exit(0);
  end;

  if AOpts.ShowHelp or (AOpts.Command = '') or (AOpts.Command = 'help') then
  begin
    PrintUsage;
    Exit(0);
  end;

  try
    if AOpts.Command = 'init' then
      Result := CmdInit(AOpts)
    else if AOpts.Command = 'scan' then
      Result := CmdScan(AOpts)
    else if AOpts.Command = 'disks' then
      Result := CmdDisks(AOpts)
    else if AOpts.Command = 'find' then
      Result := CmdFind(AOpts)
    else if AOpts.Command = 'duplicates' then
      Result := CmdDuplicates(AOpts)
    else if AOpts.Command = 'stats' then
      Result := CmdStats(AOpts)
    else
    begin
      WriteLn(StdErr, 'Comando desconocido: "', AOpts.Command, '". Usa "pascatalog --help".');
      Result := 1;
    end;
  except
    on E: Exception do
    begin
      WriteLn(StdErr, 'Error: ', E.Message);
      Result := 1;
    end;
  end;
end;

end.
