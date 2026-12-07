unit uMediaProbe;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, Classes, fpjson, jsonparser, uTypes, uDiskInfo;

type
  TMediaMetaRecord = record
    HasWidth: Boolean;
    Width: Integer;
    HasHeight: Boolean;
    Height: Integer;
    HasDurationMs: Boolean;
    DurationMs: Int64;
    VideoCodec: string;
    AudioCodec: string;
    HasBitrateBps: Boolean;
    BitrateBps: Int64;
    HasFps: Boolean;
    Fps: Double;
    TakenAt: string;
    CameraMake: string;
    CameraModel: string;
    Artist: string;
    Album: string;
    Title: string;
    HasTrackNumber: Boolean;
    TrackNumber: Integer;
    HasGps: Boolean;
    GpsLat: Double;
    GpsLon: Double;
    MetaSource: string;
  end;

function ProbeMediaFile(const AFilePath: string; const AMediaType: TMediaType;
  out AMeta: TMediaMetaRecord): Boolean;

implementation

function GetStrField(const AObj: TJSONObject; const AKey: string): string;
var
  D: TJSONData;
begin
  Result := '';
  if AObj = nil then
    Exit;
  D := AObj.Find(AKey);
  if (D <> nil) and (not D.IsNull) then
    Result := Trim(D.AsString);
end;

function GetStrFieldCaseInsensitive(const AObj: TJSONObject; const AKey: string): string;
var
  I: Integer;
  D: TJSONData;
begin
  Result := GetStrField(AObj, AKey);
  if (Result <> '') or (AObj = nil) then
    Exit;
  for I := 0 to AObj.Count - 1 do
  begin
    if SameText(AObj.Names[I], AKey) then
    begin
      D := AObj.Items[I];
      if (D <> nil) and (not D.IsNull) then
        Result := Trim(D.AsString);
      Exit;
    end;
  end;
end;

function TryGetFloat(const AObj: TJSONObject; const AKey: string; out AVal: Double): Boolean;
var
  D: TJSONData;
  FS: TFormatSettings;
begin
  Result := False;
  AVal := 0;
  if AObj = nil then
    Exit;
  D := AObj.Find(AKey);
  if (D = nil) or D.IsNull then
    Exit;
  if D.JSONType in [jtNumber] then
  begin
    AVal := D.AsFloat;
    Exit(True);
  end;
  FS := DefaultFormatSettings;
  FS.DecimalSeparator := '.';
  Result := TryStrToFloat(Trim(D.AsString), AVal, FS);
end;

function TryGetInt64(const AObj: TJSONObject; const AKey: string; out AVal: Int64): Boolean;
var
  D: TJSONData;
begin
  Result := False;
  AVal := 0;
  if AObj = nil then
    Exit;
  D := AObj.Find(AKey);
  if (D = nil) or D.IsNull then
    Exit;
  if D.JSONType = jtNumber then
  begin
    AVal := D.AsInt64;
    Exit(True);
  end;
  Result := TryStrToInt64(Trim(D.AsString), AVal);
end;

function TryParseFraction(const AStr: string; out AFps: Double): Boolean;
var
  SlashPos: Integer;
  Num, Den: Double;
  FS: TFormatSettings;
begin
  Result := False;
  AFps := 0;
  SlashPos := Pos('/', AStr);
  FS := DefaultFormatSettings;
  FS.DecimalSeparator := '.';
  if SlashPos > 0 then
  begin
    if TryStrToFloat(Copy(AStr, 1, SlashPos - 1), Num, FS) and
       TryStrToFloat(Copy(AStr, SlashPos + 1, Length(AStr)), Den, FS) and
       (Den > 0) then
    begin
      AFps := Num / Den;
      Result := AFps > 0;
    end;
  end
  else if TryStrToFloat(AStr, Num, FS) and (Num > 0) then
  begin
    AFps := Num;
    Result := True;
  end;
end;

function ParseLeadingInt(const AStr: string; out AVal: Integer): Boolean;
var
  SlashPos: Integer;
  S: string;
begin
  S := Trim(AStr);
  SlashPos := Pos('/', S);
  if SlashPos > 0 then
    S := Copy(S, 1, SlashPos - 1);
  Result := TryStrToInt(S, AVal);
end;

function ProbeWithFfprobe(const AFilePath: string; out AMeta: TMediaMetaRecord): Boolean;
var
  OutStr, CodecType, CodecName, FrameRateStr, TrackStr: string;
  ExitCode, I, Trk: Integer;
  RootData: TJSONData;
  RootObj, FmtObj, TagsObj, StreamObj: TJSONObject;
  StreamsArr: TJSONArray;
  DurSec, FpsVal: Double;
  BitVal, WVal, HVal: Int64;
begin
  Result := False;
  AMeta := Default(TMediaMetaRecord);
  if not RunProcessCapture('ffprobe',
    ['-v', 'quiet', '-print_format', 'json', '-show_format', '-show_streams', AFilePath],
    OutStr, ExitCode) then
    Exit;
  if (ExitCode <> 0) or (Trim(OutStr) = '') then
    Exit;

  try
    RootData := GetJSON(OutStr);
    try
      if not (RootData is TJSONObject) then
        Exit;
      RootObj := TJSONObject(RootData);

      FmtObj := RootObj.Get('format', TJSONObject(nil));
      if FmtObj <> nil then
      begin
        if TryGetFloat(FmtObj, 'duration', DurSec) and (DurSec >= 0) then
        begin
          AMeta.DurationMs := Round(DurSec * 1000.0);
          AMeta.HasDurationMs := True;
        end;
        if TryGetInt64(FmtObj, 'bit_rate', BitVal) and (BitVal > 0) then
        begin
          AMeta.BitrateBps := BitVal;
          AMeta.HasBitrateBps := True;
        end;
        TagsObj := FmtObj.Get('tags', TJSONObject(nil));
        if TagsObj <> nil then
        begin
          AMeta.Title := GetStrFieldCaseInsensitive(TagsObj, 'title');
          AMeta.Artist := GetStrFieldCaseInsensitive(TagsObj, 'artist');
          AMeta.Album := GetStrFieldCaseInsensitive(TagsObj, 'album');
          AMeta.TakenAt := GetStrFieldCaseInsensitive(TagsObj, 'creation_time');
          TrackStr := GetStrFieldCaseInsensitive(TagsObj, 'track');
          if (TrackStr <> '') and ParseLeadingInt(TrackStr, Trk) then
          begin
            AMeta.TrackNumber := Trk;
            AMeta.HasTrackNumber := True;
          end;
        end;
      end;

      StreamsArr := RootObj.Get('streams', TJSONArray(nil));
      if StreamsArr <> nil then
      begin
        for I := 0 to StreamsArr.Count - 1 do
        begin
          if not (StreamsArr.Items[I] is TJSONObject) then
            Continue;
          StreamObj := TJSONObject(StreamsArr.Items[I]);
          CodecType := LowerCase(GetStrField(StreamObj, 'codec_type'));
          CodecName := LowerCase(GetStrField(StreamObj, 'codec_name'));

          if (CodecType = 'video') and (AMeta.VideoCodec = '') then
          begin
            AMeta.VideoCodec := CodecName;
            if TryGetInt64(StreamObj, 'width', WVal) and (WVal > 0) then
            begin
              AMeta.Width := Integer(WVal);
              AMeta.HasWidth := True;
            end;
            if TryGetInt64(StreamObj, 'height', HVal) and (HVal > 0) then
            begin
              AMeta.Height := Integer(HVal);
              AMeta.HasHeight := True;
            end;
            FrameRateStr := GetStrField(StreamObj, 'avg_frame_rate');
            if (FrameRateStr = '') or (FrameRateStr = '0/0') then
              FrameRateStr := GetStrField(StreamObj, 'r_frame_rate');
            if (FrameRateStr <> '') and TryParseFraction(FrameRateStr, FpsVal) then
            begin
              AMeta.Fps := FpsVal;
              AMeta.HasFps := True;
            end;
          end
          else if (CodecType = 'audio') and (AMeta.AudioCodec = '') then
            AMeta.AudioCodec := CodecName;
        end;
      end;

      AMeta.MetaSource := 'ffprobe';
      Result := (AMeta.VideoCodec <> '') or (AMeta.AudioCodec <> '') or AMeta.HasDurationMs;
    finally
      RootData.Free;
    end;
  except
    Result := False;
  end;
end;

function ProbeWithExiftool(const AFilePath: string; out AMeta: TMediaMetaRecord): Boolean;
var
  OutStr: string;
  ExitCode: Integer;
  RootData: TJSONData;
  Arr: TJSONArray;
  Obj: TJSONObject;
  WVal, HVal: Int64;
  LatVal, LonVal: Double;
begin
  Result := False;
  AMeta := Default(TMediaMetaRecord);
  if not RunProcessCapture('exiftool',
    ['-j', '-n', '-d', '%Y-%m-%dT%H:%M:%S', AFilePath],
    OutStr, ExitCode) then
    Exit;
  if (ExitCode <> 0) or (Trim(OutStr) = '') then
    Exit;

  try
    RootData := GetJSON(OutStr);
    try
      if not (RootData is TJSONArray) then
        Exit;
      Arr := TJSONArray(RootData);
      if (Arr.Count = 0) or (not (Arr.Items[0] is TJSONObject)) then
        Exit;
      Obj := TJSONObject(Arr.Items[0]);

      if TryGetInt64(Obj, 'ImageWidth', WVal) and (WVal > 0) then
      begin
        AMeta.Width := Integer(WVal);
        AMeta.HasWidth := True;
      end;
      if TryGetInt64(Obj, 'ImageHeight', HVal) and (HVal > 0) then
      begin
        AMeta.Height := Integer(HVal);
        AMeta.HasHeight := True;
      end;

      AMeta.TakenAt := GetStrField(Obj, 'DateTimeOriginal');
      if AMeta.TakenAt = '' then
        AMeta.TakenAt := GetStrField(Obj, 'CreateDate');
      AMeta.CameraMake := GetStrField(Obj, 'Make');
      AMeta.CameraModel := GetStrField(Obj, 'Model');

      if TryGetFloat(Obj, 'GPSLatitude', LatVal) and TryGetFloat(Obj, 'GPSLongitude', LonVal) then
      begin
        AMeta.GpsLat := LatVal;
        AMeta.GpsLon := LonVal;
        AMeta.HasGps := True;
      end;

      AMeta.MetaSource := 'exiftool';
      Result := AMeta.HasWidth or AMeta.HasHeight or (AMeta.TakenAt <> '') or
                (AMeta.CameraMake <> '') or (AMeta.CameraModel <> '') or AMeta.HasGps;
    finally
      RootData.Free;
    end;
  except
    Result := False;
  end;
end;

function ProbeMediaFile(const AFilePath: string; const AMediaType: TMediaType;
  out AMeta: TMediaMetaRecord): Boolean;
begin
  AMeta := Default(TMediaMetaRecord);
  case AMediaType of
    mtVideo, mtAudio:
      Result := ProbeWithFfprobe(AFilePath, AMeta);
    mtImage:
      Result := ProbeWithExiftool(AFilePath, AMeta);
  else
    Result := False;
  end;
end;

end.

