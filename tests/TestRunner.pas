program TestRunner;

{$mode objfpc}{$H+}

uses
  cwstring, Classes, SysUtils, consoletestrunner, uDbTests;

type
  TPasCatalogTestRunner = class(TTestRunner)
  end;

var
  App: TPasCatalogTestRunner;
begin
  DefaultSystemCodePage := CP_UTF8;
  SetMultiByteConversionCodePage(CP_UTF8);
  SetMultiByteFileSystemCodePage(CP_UTF8);
  SetMultiByteRTLFileSystemCodePage(CP_UTF8);
  App := TPasCatalogTestRunner.Create(nil);
  try
    App.Initialize;
    App.Title := 'pascatalog test runner';
    App.Run;
  finally
    App.Free;
  end;
end.

