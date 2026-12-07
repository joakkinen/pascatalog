program pascatalog;

{$mode objfpc}{$H+}

uses
  cwstring, SysUtils, Classes, CustApp,
  uTypes, uCli;

type
  TPasCatalogApp = class(TCustomApplication)
  protected
    procedure DoRun; override;
  public
    constructor Create(TheOwner: TComponent); override;
  end;

constructor TPasCatalogApp.Create(TheOwner: TComponent);
begin
  inherited Create(TheOwner);
  StopOnException := True;
end;

procedure TPasCatalogApp.DoRun;
var
  ArgList: array of string;
  I: Integer;
  Opts: TCliOptions;
  ErrMsg: string;
begin
  ArgList := nil;
  SetLength(ArgList, ParamCount);
  for I := 1 to ParamCount do
    ArgList[I - 1] := ParamStr(I);

  if not ParseCliArgs(ArgList, Opts, ErrMsg) then
  begin
    WriteLn(StdErr, 'Error: ', ErrMsg);
    WriteLn(StdErr, 'Usa "pascatalog --help" para ver las opciones disponibles.');
    ExitCode := 1;
    Terminate;
    Exit;
  end;

  ExitCode := RunCli(Opts);
  Terminate;
end;

var
  Application: TPasCatalogApp;
begin
  DefaultSystemCodePage := CP_UTF8;
  SetMultiByteConversionCodePage(CP_UTF8);
  SetMultiByteFileSystemCodePage(CP_UTF8);
  SetMultiByteRTLFileSystemCodePage(CP_UTF8);
  Application := TPasCatalogApp.Create(nil);
  try
    Application.Title := APP_NAME;
    Application.Run;
  finally
    Application.Free;
  end;
end.
