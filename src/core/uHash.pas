unit uHash;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, Classes, sha1;

function ComputePartialSha1(const AFilePath: string; const ASizeBytes: Int64): string;
function ComputeFullSha1(const AFilePath: string): string;

implementation

const
  PARTIAL_CHUNK_SIZE = 65536; // 64 KiB
  FULL_BUF_SIZE      = 262144; // 256 KiB

function ComputePartialSha1(const AFilePath: string; const ASizeBytes: Int64): string;
var
  FS: TFileStream;
  Ctx: TSHA1Context;
  Digest: TSHA1Digest;
  Buf: array of Byte;
  ReadCount: LongInt;
  SizeLe: Int64;
begin
  Result := '';
  SHA1Init(Ctx);
  SizeLe := NtoLE(ASizeBytes);
  SHA1Update(Ctx, SizeLe, SizeOf(SizeLe));

  FS := TFileStream.Create(AFilePath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Buf, PARTIAL_CHUNK_SIZE);
    if ASizeBytes <= PARTIAL_CHUNK_SIZE * 2 then
    begin
      while True do
      begin
        ReadCount := FS.Read(Buf[0], PARTIAL_CHUNK_SIZE);
        if ReadCount <= 0 then
          Break;
        SHA1Update(Ctx, Buf[0], ReadCount);
      end;
    end
    else
    begin
      // Head chunk
      ReadCount := FS.Read(Buf[0], PARTIAL_CHUNK_SIZE);
      if ReadCount > 0 then
        SHA1Update(Ctx, Buf[0], ReadCount);
      // Tail chunk
      FS.Seek(-PARTIAL_CHUNK_SIZE, soEnd);
      ReadCount := FS.Read(Buf[0], PARTIAL_CHUNK_SIZE);
      if ReadCount > 0 then
        SHA1Update(Ctx, Buf[0], ReadCount);
    end;
  finally
    FS.Free;
  end;

  SHA1Final(Ctx, Digest);
  Result := LowerCase(SHA1Print(Digest));
end;

function ComputeFullSha1(const AFilePath: string): string;
var
  FS: TFileStream;
  Ctx: TSHA1Context;
  Digest: TSHA1Digest;
  Buf: array of Byte;
  ReadCount: LongInt;
begin
  Result := '';
  SHA1Init(Ctx);
  FS := TFileStream.Create(AFilePath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Buf, FULL_BUF_SIZE);
    while True do
    begin
      ReadCount := FS.Read(Buf[0], FULL_BUF_SIZE);
      if ReadCount <= 0 then
        Break;
      SHA1Update(Ctx, Buf[0], ReadCount);
    end;
  finally
    FS.Free;
  end;
  SHA1Final(Ctx, Digest);
  Result := LowerCase(SHA1Print(Digest));
end;

end.

