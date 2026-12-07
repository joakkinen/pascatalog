unit uTypes;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, DateUtils;

const
  APP_NAME    = 'pascatalog';
  APP_VERSION = '0.1.0';

type
  TMediaType = (mtImage, mtVideo, mtAudio, mtOther);

  TDiskRecord = record
    Id: Int64;
    Uuid: string;
    LabelName: string;
    FsLabel: string;
    Model: string;
    TotalBytes: Int64;
    HasTotalBytes: Boolean;
    LastMountPoint: string;
    FirstSeenAt: string;
    LastScannedAt: string;
    Notes: string;
    FileCount: Int64;
    UsedBytes: Int64;
  end;

  TDiskArray = array of TDiskRecord;

  TExtStat = record
    Ext: string;
    MediaType: string;
    FileCount: Int64;
    TotalBytes: Int64;
  end;

  TExtStatArray = array of TExtStat;

  TCatalogStats = record
    DiskCount: Int64;
    PresentFiles: Int64;
    MissingFiles: Int64;
    TotalBytes: Int64;
    ImageCount: Int64;
    VideoCount: Int64;
    AudioCount: Int64;
    OtherCount: Int64;
    TopExtensions: TExtStatArray;
  end;

  TPresenceFilter = (pfPresent, pfMissing, pfAll);

  TFindFilter = record
    QueryText: string;
    HasMediaType: Boolean;
    MediaType: TMediaType;
    ExtFilter: string;
    DiskId: Int64;
    Presence: TPresenceFilter;
    Limit: Integer;
  end;

  TFindResultRecord = record
    FileId: Int64;
    DiskId: Int64;
    DiskLabel: string;
    RelPath: string;
    Filename: string;
    Ext: string;
    MediaType: string;
    SizeBytes: Int64;
    MtimeUnix: Int64;
    IsPresent: Boolean;
    FileHash: string;
    Width: Integer;
    Height: Integer;
    DurationMs: Int64;
    TakenAt: string;
  end;

  TFindResultArray = array of TFindResultRecord;

  TDupMode = (dmHash, dmPartial, dmSize, dmName);

  TDupFilter = record
    Mode: TDupMode;
    DiskId: Int64;
    HasMediaType: Boolean;
    MediaType: TMediaType;
    CrossDiskOnly: Boolean;
    Limit: Integer;
  end;

  TDupFileItem = record
    FileId: Int64;
    DiskId: Int64;
    DiskLabel: string;
    RelPath: string;
    SizeBytes: Int64;
    FileHash: string;
  end;

  TDupGroup = record
    GroupKey: string;
    CopyCount: Int64;
    SizeBytes: Int64;
    WastedBytes: Int64;
    Files: array of TDupFileItem;
  end;

  TDupReport = record
    Mode: TDupMode;
    GroupCount: Int64;
    ExtraFileCount: Int64;
    TotalWastedBytes: Int64;
    HashedFileCount: Int64;
    Groups: array of TDupGroup;
  end;

function MediaTypeToStr(const AMediaType: TMediaType): string;
function StrToMediaType(const AStr: string): TMediaType;
function DupModeToStr(const AMode: TDupMode): string;
function UtcNowIso8601: string;
function FormatBytes(const ABytes: Int64): string;
function FormatDurationMs(const AMs: Int64): string;
function DefaultDbPath: string;

implementation

function MediaTypeToStr(const AMediaType: TMediaType): string;
begin
  case AMediaType of
    mtImage: Result := 'image';
    mtVideo: Result := 'video';
    mtAudio: Result := 'audio';
  else
    Result := 'other';
  end;
end;

function StrToMediaType(const AStr: string): TMediaType;
var
  Lower: string;
begin
  Lower := LowerCase(Trim(AStr));
  if Lower = 'image' then
    Result := mtImage
  else if Lower = 'video' then
    Result := mtVideo
  else if Lower = 'audio' then
    Result := mtAudio
  else
    Result := mtOther;
end;

function DupModeToStr(const AMode: TDupMode): string;
begin
  case AMode of
    dmHash: Result := 'hash';
    dmPartial: Result := 'partial';
    dmSize: Result := 'size';
    dmName: Result := 'name';
  end;
end;

function FormatDurationMs(const AMs: Int64): string;
var
  TotalSec, Hrs, Mins, Secs: Int64;
begin
  if AMs <= 0 then
    Exit('');
  TotalSec := AMs div 1000;
  Hrs := TotalSec div 3600;
  Mins := (TotalSec mod 3600) div 60;
  Secs := TotalSec mod 60;
  if Hrs > 0 then
    Result := Format('%.2d:%.2d:%.2d', [Hrs, Mins, Secs])
  else
    Result := Format('%.2d:%.2d', [Mins, Secs]);
end;

function UtcNowIso8601: string;
var
  NowUtc: TDateTime;
begin
  NowUtc := LocalTimeToUniversal(Now);
  Result := FormatDateTime('yyyy"-"mm"-"dd"T"hh":"nn":"ss"Z"', NowUtc);
end;

function FormatBytes(const ABytes: Int64): string;
const
  KB = 1024.0;
  MB = KB * 1024.0;
  GB = MB * 1024.0;
  TB = GB * 1024.0;
var
  V: Double;
begin
  if ABytes < 0 then
    Exit('0 B');
  V := ABytes;
  if V < KB then
    Result := IntToStr(ABytes) + ' B'
  else if V < MB then
    Result := FormatFloat('0.0', V / KB) + ' KiB'
  else if V < GB then
    Result := FormatFloat('0.0', V / MB) + ' MiB'
  else if V < TB then
    Result := FormatFloat('0.00', V / GB) + ' GiB'
  else
    Result := FormatFloat('0.00', V / TB) + ' TiB';
end;

function DefaultDbPath: string;
var
  XdgData: string;
  HomeDir: string;
begin
  XdgData := GetEnvironmentVariable('XDG_DATA_HOME');
  if XdgData = '' then
  begin
    HomeDir := GetEnvironmentVariable('HOME');
    if HomeDir = '' then
      Exit('pascatalog.db');
    XdgData := IncludeTrailingPathDelimiter(HomeDir) + '.local/share';
  end;
  Result := IncludeTrailingPathDelimiter(XdgData) + APP_NAME + DirectorySeparator + 'catalog.db';
end;

end.

