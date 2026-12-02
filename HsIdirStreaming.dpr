(*
        PsyTrance Music Streaming by Hs32-Idir
            -Web : http://wWw.Hs32-Idir.Tk
  |-------------------------------------------------|
  | - Web Music streaming ( Psy Trance )            |
  |   Delphi Open source application.               |
  |       : Psychedelic music type :                |
  |-------------------------------------------------|

  Console Icecast / SHOUTcast recorder.

  Compatible Delphi 7 and Delphi 10 Seattle (ANSI + Unicode).

  Corrections / ameliorations par rapport a la version d'origine :
    - resolution DNS + connexion TCP avec timeout (plus de blocage infini)
    - envoi HTTP complet (SendAll) : plus de perte d'octets si send() partiel
    - entete HTTP/ICY lu jusqu'a CRLFCRLF (pas de dependance a un seul paquet)
    - detection du code 200 (ICY 200 OK ou HTTP/... 200 ...)
    - prise en charge de icy-metaint : les blocs de metadonnees sont retires
      (audio propre) et le titre "Now playing" est affiche
    - 1 fichier .mp3 par chanson : nouveau fichier a chaque changement de titre
    - dossier de sortie "<station> - <annee>", fichiers "Artiste - Titre.mp3"
    - coupe alignee sur une vraie frame MP3 (0xFF ...), jamais au milieu d'une frame
    - position en Int64 (flux > 2 Go), plus de debordement Integer
    - ecriture fichier bufferisee (64 Ko) : beaucoup moins d'appels systeme
    - arret propre via Ctrl+C (SetConsoleCtrlHandler), plus de TerminateThread
    - reconnexion automatique avec delai, sans marteler le serveur
    - liberation systematique socket/handle/fichier (try/finally)
*)

program HsIdirStreaming;

{$O+}                         // optimisations du compilateur
{$APPTYPE CONSOLE}
{$RANGECHECKS OFF}
{$OVERFLOWCHECKS OFF}

uses
  Windows, Winsock, SysUtils, Classes;

const
  DEFAULT_HOST    = 'eilo.org';   // hote du flux
  DEFAULT_PORT    = 8000;         // port du flux
  DEFAULT_PATH    = 'psychedelic';// chemin / type de musique
  REQUEST_METADATA = True;        // demander les metadonnees ICY (indispensable au decoupage)

  CONNECT_TIMEOUT_MS = 15000;     // timeout de connexion
  RECV_TIMEOUT_MS    = 3000;      // timeout de reception (reactivite Ctrl+C)
  RECV_BUFFER_SIZE   = 64 * 1024; // taille du tampon reseau
  FILE_BUFFER_SIZE   = 64 * 1024; // taille du tampon d'ecriture fichier
  MAX_HEADER_SIZE    = 64 * 1024; // limite de l'entete HTTP
  MAX_META_BYTES     = 255 * 16;  // taille max d'un bloc ICY metadata
  RECONNECT_DELAY_MS = 3000;      // delai entre deux reconnexions
  STALL_TIMEOUTS     = 3;         // nb de timeouts avant reconnexion

var
  gStopEvent: THandle = 0;

{ --------------------------------------------------------------- outils }

function MinInt(A, B: Integer): Integer;
begin
  if A < B then Result := A else Result := B;
end;

function CtrlHandler(dwCtrlType: DWORD): BOOL; stdcall;
begin
  Result := False;
  case dwCtrlType of
    CTRL_C_EVENT, CTRL_BREAK_EVENT, CTRL_CLOSE_EVENT, CTRL_SHUTDOWN_EVENT:
      begin
        if gStopEvent <> 0 then SetEvent(gStopEvent);
        Result := True;   // on gere nous-memes la fermeture
      end;
  end;
end;

function StopRequested: Boolean;
begin
  Result := (gStopEvent <> 0) and
            (WaitForSingleObject(gStopEvent, 0) = WAIT_OBJECT_0);
end;

{ --------------------------------------------------- ecriture fichier }

type
  TFileSink = class
  private
    FStream: TFileStream;
    FBuf: array[0..FILE_BUFFER_SIZE - 1] of Byte;
    FUsed: Integer;
    FTotal: Int64;
    procedure Flush;
  public
    constructor Create(const FileName: string; Append: Boolean = False);
    destructor Destroy; override;
    procedure Write(const Data; Len: Integer);
    property Total: Int64 read FTotal;
  end;

constructor TFileSink.Create(const FileName: string; Append: Boolean);
begin
  inherited Create;
  if Append then
    FStream := TFileStream.Create(FileName, fmOpenReadWrite or fmShareDenyNone)
  else
    FStream := TFileStream.Create(FileName, fmCreate);
  if Append then FStream.Seek(0, soFromEnd);
  FUsed := 0;
  FTotal := 0;
end;

destructor TFileSink.Destroy;
begin
  try
    if FUsed > 0 then Flush;
  finally
    FStream.Free;
  end;
  inherited;
end;

procedure TFileSink.Flush;
begin
  if FUsed > 0 then
  begin
    FStream.WriteBuffer(FBuf[0], FUsed);
    FUsed := 0;
  end;
end;

procedure TFileSink.Write(const Data; Len: Integer);
var
  Src: PByte;
  N, Space: Integer;
begin
  if Len <= 0 then Exit;
  Src := @Data;
  Inc(FTotal, Len);
  while Len > 0 do
  begin
    Space := SizeOf(FBuf) - FUsed;
    N := MinInt(Space, Len);
    Move(Src^, FBuf[FUsed], N);
    Inc(FUsed, N);
    Inc(Src, N);
    Dec(Len, N);
    if FUsed = SizeOf(FBuf) then Flush;
  end;
end;

{ -------------------- detection de frames MPEG audio (Layer III) ------------ }

const
  FSCAN_CAP   = 262144; // 256 Ko : tampon de scan (couvre un gros bloc icy-metaint)
  FSCAN_PROBE = 8192;   // au-dela, sans frame MP3 detectable, on applique le repli

type
  PByteWindow = ^TByteWindow;
  TByteWindow = array[0..4095] of Byte;

{ Longueur d'une frame MPEG Layer III a partir de son en-tete de 4 octets.
  Renvoie 0 si l'en-tete n'est pas une frame Layer III valide. }
function MpegFrameLength(P: PByte): Integer;
const
  BR_V1L3: array[1..14] of Integer =
    (32,40,48,56,64,80,96,112,128,160,192,224,256,320);
  BR_V2L3: array[1..14] of Integer =
    (8,16,24,32,40,48,56,64,80,96,112,128,144,160);
  SR_V1:  array[0..2] of Integer = (44100,48000,32000);
  SR_V2:  array[0..2] of Integer = (22050,24000,16000);
  SR_V25: array[0..2] of Integer = (11025,12000,8000);
var
  B1, B2, Ver, Layer, BrIdx, SrIdx, Pad, Br, Sr: Integer;
  W: PByteWindow;
begin
  Result := 0;
  W := PByteWindow(P);
  if W^[0] <> $FF then Exit;
  B1 := W^[1];
  if (B1 and $E0) <> $E0 then Exit;            // sync 11 bits = 111
  Ver   := (B1 shr 3) and 3;
  Layer := (B1 shr 1) and 3;
  if Layer <> 1 then Exit;                      // Layer III uniquement
  if Ver = 1 then Exit;                         // version reservee
  B2 := W^[2];
  BrIdx := (B2 shr 4) and $F;
  SrIdx := (B2 shr 2) and 3;
  Pad   := (B2 shr 1) and 1;
  if (BrIdx < 1) or (BrIdx > 14) or (SrIdx = 3) then Exit;
  case Ver of
    3: begin Br := BR_V1L3[BrIdx]; Sr := SR_V1[SrIdx];  Result := (144 * Br * 1000) div Sr + Pad; end;
    2: begin Br := BR_V2L3[BrIdx]; Sr := SR_V2[SrIdx];  Result := (72  * Br * 1000) div Sr + Pad; end;
    0: begin Br := BR_V2L3[BrIdx]; Sr := SR_V25[SrIdx]; Result := (72  * Br * 1000) div Sr + Pad; end;
  else
    Exit;
  end;
  if (Result < 24) or (Result > 2880) then Result := 0;
end;

{ -------------------------------------------- ecrivain par chanson }

type
  TTrackWriter = class
  private
    FAlbumDir: string;      // dossier de sortie : <racine>\<album> - <annee>
    FCurrent: TFileSink;    // fichier en cours d'ecriture
    FCurrentPath: string;   // chemin du fichier en cours
    FTitle: string;         // titre officiel du fichier ('' = provisoire)
    FSeq: Integer;
    FTotal: Int64;
    FPendingTitle: string;  // nouveau titre en attente d'une frontiere de frame
    FScan: array[0..FSCAN_CAP - 1] of Byte; // audio tamponne pendant la coupe
    FScanLen: Integer;
    function Sanitize(const S: string): string;
    function UniquePath(const Dir, Base: string): string;
    procedure EnsureDir(const Dir: string);
    procedure OpenProvisional;
    procedure OpenTitled(const Title: string);
    procedure DoSplitAt(Boundary: Integer);
    procedure AppendScan(const Data; Len: Integer);
    procedure ProcessPendingScan;
  public
    constructor Create(const RootDir, Album: string);
    destructor Destroy; override;
    procedure Write(const Data; Len: Integer);
    procedure OnTitle(const Title: AnsiString);
    property Total: Int64 read FTotal;
    property AlbumDir: string read FAlbumDir;
  end;

constructor TTrackWriter.Create(const RootDir, Album: string);
begin
  inherited Create;
  EnsureDir(RootDir);
  FAlbumDir := IncludeTrailingPathDelimiter(RootDir) +
               Sanitize(Album) + ' - ' + FormatDateTime('yyyy', Now);
  EnsureDir(FAlbumDir);
  FCurrent := nil;
  FTitle := '';
  FSeq := 0;
  FTotal := 0;
  FPendingTitle := '';
  FScanLen := 0;
end;

destructor TTrackWriter.Destroy;
begin
  // flux termine sans frontiere confirmee : on rattache les octets au morceau courant
  if (FPendingTitle <> '') and (FScanLen > 0) and (FCurrent <> nil) then
  begin
    FCurrent.Write(FScan[0], FScanLen);
    FScanLen := 0;
  end;
  if FCurrent <> nil then FCurrent.Free;   // flush + fermeture
  inherited;
end;

function TTrackWriter.Sanitize(const S: string): string;
var
  I: Integer;
  C: Char;
begin
  Result := '';
  for I := 1 to Length(S) do
  begin
    C := S[I];
    if C < #32 then Continue;
    case C of
      '<', '>', ':', '"', '/', '\', '|', '?', '*': Result := Result + '_';
    else
      Result := Result + C;
    end;
  end;
  Result := Trim(Result);
  while (Length(Result) > 0) and
        ((Result[Length(Result)] = '.') or (Result[Length(Result)] = ' ')) do
    Delete(Result, Length(Result), 1);
  while Pos('  ', Result) > 0 do
    Result := StringReplace(Result, '  ', ' ', [rfReplaceAll]);
  if Result = '' then Result := 'Unknown';
  if Length(Result) > 120 then SetLength(Result, 120);
  Result := Trim(Result);
end;

procedure TTrackWriter.EnsureDir(const Dir: string);
begin
  if (Dir <> '') and not DirectoryExists(Dir) then
    ForceDirectories(Dir);
end;

function TTrackWriter.UniquePath(const Dir, Base: string): string;
var
  Candidate: string;
  N: Integer;
begin
  Candidate := IncludeTrailingPathDelimiter(Dir) + Base + '.mp3';
  if not FileExists(Candidate) then
  begin
    Result := Candidate;
    Exit;
  end;
  N := 2;
  repeat
    Candidate := IncludeTrailingPathDelimiter(Dir) + Base + ' (' + IntToStr(N) + ').mp3';
    Inc(N);
  until not FileExists(Candidate);
  Result := Candidate;
end;

procedure TTrackWriter.OpenProvisional;
begin
  Inc(FSeq);
  FCurrentPath := UniquePath(FAlbumDir, 'Unknown ' + IntToStr(FSeq));
  FCurrent := TFileSink.Create(FCurrentPath);
  FTitle := '';
end;

procedure TTrackWriter.OpenTitled(const Title: string);
begin
  FCurrentPath := UniquePath(FAlbumDir, Sanitize(Title));
  FCurrent := TFileSink.Create(FCurrentPath);
  FTitle := Title;
end;

procedure TTrackWriter.Write(const Data; Len: Integer);
begin
  if Len <= 0 then Exit;
  Inc(FTotal, Len);
  if FPendingTitle <> '' then
  begin
    AppendScan(Data, Len);     // on cherche une frontiere de frame avant de couper
    Exit;
  end;
  if FCurrent = nil then
  begin
    if FTitle <> '' then
      OpenTitled(FTitle)
    else
      OpenProvisional;
  end;
  FCurrent.Write(Data, Len);
end;

{ Ajoute de l'audio au tampon de scan tant qu'on cherche une frontiere de frame. }
procedure TTrackWriter.AppendScan(const Data; Len: Integer);
var
  Src: PByte;
  Take: Integer;
begin
  Src := @Data;
  while Len > 0 do
  begin
    if FScanLen >= SizeOf(FScan) then
    begin
      // tampon plein sans frontiere exploitable (flux non MP3 ?) : coupe de repli
      DoSplitAt(FScanLen);
      if Len > 0 then
      begin
        FCurrent.Write(Src^, Len);   // plus rien en attente : direct dans le nouveau fichier
        Exit;
      end;
    end;
    Take := SizeOf(FScan) - FScanLen;
    if Take > Len then Take := Len;
    Move(Src^, FScan[FScanLen], Take);
    Inc(FScanLen, Take);
    Inc(Src, Take);
    Dec(Len, Take);
  end;
  ProcessPendingScan;
end;

{ Cherche la premiere frontiere de frame MP3 confirmee (en-tete valide suivi
  d'un second en-tete valide) puis coupe a cet endroit exact. }
procedure TTrackWriter.ProcessPendingScan;
var
  I, FrameLen, Probe: Integer;
begin
  if FPendingTitle = '' then Exit;
  I := 0;
  while I + 4 <= FScanLen do
  begin
    FrameLen := MpegFrameLength(@FScan[I]);
    if FrameLen > 0 then
    begin
      if I + FrameLen + 4 > FScanLen then
        Exit;                              // pas encore assez d'octets pour confirmer : on attend
      if MpegFrameLength(@FScan[I + FrameLen]) > 0 then
      begin
        DoSplitAt(I);                      // frontiere de frame confirmee
        Exit;
      end;
      // sinon faux positif : on continue la recherche
    end;
    Inc(I);
  end;
  // aucun en-tete de frame valide : flux non MP3 -> coupe au debut (= comportement d'origine)
  Probe := FSCAN_PROBE;
  if Probe > SizeOf(FScan) then Probe := SizeOf(FScan);
  if FScanLen >= Probe then
    DoSplitAt(0);
end;

{ Coupe le flux a la frontiere [Boundary] : les octets avant completent l'ancien
  morceau, les octets a partir de Boundary ouvrent le nouveau morceau (sur frame). }
procedure TTrackWriter.DoSplitAt(Boundary: Integer);
begin
  if (Boundary > 0) and (FCurrent <> nil) then
    FCurrent.Write(FScan[0], Boundary);
  if FCurrent <> nil then
  begin
    FCurrent.Free;
    FCurrent := nil;
  end;
  FCurrentPath := UniquePath(FAlbumDir, Sanitize(FPendingTitle));
  FCurrent := TFileSink.Create(FCurrentPath);
  FTitle := FPendingTitle;
  FPendingTitle := '';
  if FScanLen > Boundary then
    FCurrent.Write(FScan[Boundary], FScanLen - Boundary);
  FScanLen := 0;
  WriteLn('    >> ', FTitle);
end;

procedure TTrackWriter.OnTitle(const Title: AnsiString);
var
  T, NewPath: string;
begin
  T := Trim(string(Title));
  if T = '' then Exit;
  if (FTitle <> '') and SameText(T, FTitle) then Exit;   // meme chanson

  if FTitle = '' then
  begin
    // premier titre connu : on nomme le fichier provisoire (pas de coupe)
    if FCurrent <> nil then
    begin
      FCurrent.Free;                       // flush + fermeture
      FCurrent := nil;
      NewPath := UniquePath(FAlbumDir, Sanitize(T));
      if not RenameFile(FCurrentPath, NewPath) then
        NewPath := FCurrentPath;           // repli : on garde le nom provisoire
      FCurrent := TFileSink.Create(NewPath, True); // reouverture en ajout
      FCurrentPath := NewPath;
    end;
    FTitle := T;
    WriteLn('    >> ', T);
    Exit;
  end;

  // changement de chanson : on coupe a la prochaine frame MP3 (voir Write/Process)
  FPendingTitle := T;
end;

{ ------------------------------------------------------------ reseau }

function ResolveHost(const HostName: AnsiString; out Addr: u_long): Boolean;
var
  A: u_long;
  HostEnt: PHostEnt;
  PP: PPAnsiChar;
begin
  Result := False;
  A := inet_addr(PAnsiChar(HostName));
  if A <> INADDR_NONE then
  begin
    Addr := A;
    Result := True;
    Exit;
  end;
  HostEnt := gethostbyname(PAnsiChar(HostName));
  if HostEnt = nil then Exit;
  PP := PPAnsiChar(HostEnt^.h_addr_list);
  if (PP = nil) or (PP^ = nil) then Exit;
  Move(PP^^, Addr, SizeOf(Addr));
  Result := True;
end;

function SendAll(Sock: TSocket; const Data: AnsiString): Boolean;
var
  P: PAnsiChar;
  Total, Sent, N: Integer;
begin
  Result := False;
  Total := Length(Data);
  Sent := 0;
  P := PAnsiChar(Data);
  while Sent < Total do
  begin
    N := send(Sock, P^, Total - Sent, 0);
    if (N = SOCKET_ERROR) or (N = 0) then Exit;
    Inc(P, N);
    Inc(Sent, N);
  end;
  Result := True;
end;

function ConnectWithTimeout(Sock: TSocket; var Sa: TSockAddrIn;
  TimeoutMs: DWORD): Boolean;
var
  Mode: u_long;
  WSet: TFDSet;
  TV: TTimeVal;
  SoErr, Len, R: Integer;
begin
  Result := False;
  Mode := 1;
  if ioctlsocket(Sock, FIONBIO, Mode) <> 0 then Exit;
  if connect(Sock, Sa, SizeOf(Sa)) = SOCKET_ERROR then
  begin
    if WSAGetLastError <> WSAEWOULDBLOCK then
    begin
      Mode := 0; ioctlsocket(Sock, FIONBIO, Mode);
      Exit;
    end;
    FD_ZERO(WSet);
    FD_SET(Sock, WSet);
    TV.tv_sec  := TimeoutMs div 1000;
    TV.tv_usec := (TimeoutMs mod 1000) * 1000;
    R := select(0, nil, @WSet, nil, @TV);
    if R <= 0 then
    begin
      Mode := 0; ioctlsocket(Sock, FIONBIO, Mode);
      Exit;
    end;
    SoErr := 0;
    Len := SizeOf(SoErr);
    if getsockopt(Sock, SOL_SOCKET, SO_ERROR, PAnsiChar(@SoErr), Len) <> 0 then
    begin
      Mode := 0; ioctlsocket(Sock, FIONBIO, Mode);
      Exit;
    end;
    if SoErr <> 0 then
    begin
      Mode := 0; ioctlsocket(Sock, FIONBIO, Mode);
      Exit;
    end;
  end;
  Mode := 0;
  ioctlsocket(Sock, FIONBIO, Mode);
  Result := True;
end;

procedure SetRecvTimeout(Sock: TSocket; Ms: DWORD);
var
  T: Integer;
begin
  T := Integer(Ms);
  setsockopt(Sock, SOL_SOCKET, SO_RCVTIMEO, PAnsiChar(@T), SizeOf(T));
end;

{ ------------------------------------------------ requete et entetes }

function BuildRequest(const Path, Host: AnsiString; Port: Word;
  WantMeta: Boolean): AnsiString;
var
  ReqPath: AnsiString;
begin
  ReqPath := Path;
  if (ReqPath = '') or (ReqPath[1] <> '/') then ReqPath := '/' + ReqPath;
  Result := 'GET ' + ReqPath + ' HTTP/1.0' + #13#10 +
            'Host: ' + Host + ':' + AnsiString(IntToStr(Port)) + #13#10 +
            'User-Agent: HsIdir/2.0' + #13#10 +
            'Accept: */*' + #13#10 +
            'Connection: close' + #13#10;
  if WantMeta then
    Result := Result + 'Icy-MetaData: 1' + #13#10
  else
    Result := Result + 'Icy-MetaData: 0' + #13#10;
  Result := Result + #13#10;
end;

function ResponseIsOk(const HeaderText: AnsiString): Boolean;
var
  FirstLine, Code: AnsiString;
  P: Integer;
begin
  Result := False;
  P := Pos(#13#10, HeaderText);
  if P > 0 then FirstLine := Copy(HeaderText, 1, P - 1)
  else FirstLine := HeaderText;
  FirstLine := Trim(FirstLine);
  // "ICY 200 OK" ou "HTTP/1.1 200 OK" -> on prend le 2eme mot
  P := Pos(' ', FirstLine);
  if P = 0 then Exit;
  Delete(FirstLine, 1, P);
  FirstLine := TrimLeft(FirstLine);
  P := Pos(' ', FirstLine);
  if P > 0 then Code := Copy(FirstLine, 1, P - 1)
  else Code := FirstLine;
  Result := Code = '200';
end;

function ExtractHeader(const Headers, Name: AnsiString): AnsiString;
var
  S, Line: AnsiString;
  P, C: Integer;
begin
  Result := '';
  S := Headers;
  P := Pos(#13#10, S);
  while P > 0 do
  begin
    Line := Copy(S, 1, P - 1);
    Delete(S, 1, P + 1);
    C := Pos(':', Line);
    if C > 0 then
      if SameText(Trim(Copy(Line, 1, C - 1)), Name) then
      begin
        Result := Trim(Copy(Line, C + 1, Length(Line)));
        Exit;
      end;
    P := Pos(#13#10, S);
  end;
end;

{ -------------------------------------------------------- session }

function RunSession(const Host: AnsiString; Port: Word; const Path: AnsiString;
  const RootDir: string): Boolean;
var
  Sock: TSocket;
  Sa: TSockAddrIn;
  Addr: u_long;
  Request, HeaderText, Remainder, Album: AnsiString;
  RecvBuf: array[0..RECV_BUFFER_SIZE - 1] of Byte;
  N, P, Timeouts: Integer;
  MetaInt, MetaRemaining, MetaLen, MetaUsed: Integer;
  InMeta: Boolean;
  MetaBytes: array[0..MAX_META_BYTES - 1] of AnsiChar;
  Writer: TTrackWriter;

  procedure HandleMetadata(const Buf: array of AnsiChar; Len: Integer);
  var
    S: AnsiString;
    P1, P2: Integer;
  begin
    if Len <= 0 then Exit;
    SetLength(S, Len);
    Move(Buf[0], S[1], Len);
    P1 := Pos('StreamTitle=''', S);
    if P1 = 0 then Exit;
    S := Copy(S, P1 + Length('StreamTitle='''), MaxInt);
    P2 := Pos(''';', S);
    if P2 > 0 then S := Copy(S, 1, P2 - 1);
    S := Trim(S);
    if S <> '' then Writer.OnTitle(S);
  end;

  procedure ConsumeAudio(Data: PByte; Count: Integer);
  var
    Take: Integer;
  begin
    if MetaInt <= 0 then
    begin
      if Count > 0 then Writer.Write(Data^, Count);
      Exit;
    end;
    while Count > 0 do
    begin
      if not InMeta then
      begin
        Take := MinInt(MetaRemaining, Count);
        Writer.Write(Data^, Take);
        Inc(Data, Take);
        Dec(Count, Take);
        Dec(MetaRemaining, Take);
        if MetaRemaining <= 0 then
        begin
          InMeta := True;
          MetaLen := -1;     // on attend l'octet de longueur
          MetaUsed := 0;
        end;
      end
      else if MetaLen < 0 then
      begin
        MetaLen := Data^ * 16;
        Inc(Data);
        Dec(Count);
        if MetaLen = 0 then
        begin
          InMeta := False;
          MetaRemaining := MetaInt;
        end;
      end
      else
      begin
        Take := MinInt(MetaLen, Count);
        Move(Data^, MetaBytes[MetaUsed], Take);
        Inc(MetaUsed, Take);
        Inc(Data, Take);
        Dec(Count, Take);
        Dec(MetaLen, Take);
        if MetaLen <= 0 then
        begin
          HandleMetadata(MetaBytes, MetaUsed);
          InMeta := False;
          MetaRemaining := MetaInt;
          MetaUsed := 0;
        end;
      end;
    end;
  end;

begin
  Result := False;
  Writer := nil;
  Sock := socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if Sock = INVALID_SOCKET then
  begin
    WriteLn('* socket() a echoue : ', WSAGetLastError);
    Exit;
  end;
  try
    try
      if not ResolveHost(Host, Addr) then
      begin
        WriteLn('* Resolution impossible pour : ', Host);
        Exit;
      end;

      FillChar(Sa, SizeOf(Sa), 0);
      Sa.sin_family := AF_INET;
      Sa.sin_port := htons(Port);
      Sa.sin_addr.S_addr := Addr;

      WriteLn('* Connexion a ', Host, ':', Port, ' ...');
      if not ConnectWithTimeout(Sock, Sa, CONNECT_TIMEOUT_MS) then
      begin
        WriteLn('* Connexion echouee : ', WSAGetLastError);
        Exit;
      end;
      SetRecvTimeout(Sock, RECV_TIMEOUT_MS);

      Request := BuildRequest(Path, Host, Port, REQUEST_METADATA);
      if not SendAll(Sock, Request) then
      begin
        WriteLn('* send() a echoue : ', WSAGetLastError);
        Exit;
      end;

      // Lecture de l'entete HTTP/ICY jusqu'a CRLFCRLF
      HeaderText := '';
      repeat
        N := recv(Sock, RecvBuf, SizeOf(RecvBuf), 0);
        if N <= 0 then
        begin
          WriteLn('* Connexion fermee pendant la lecture de l''entete.');
          Exit;
        end;
        SetLength(HeaderText, Length(HeaderText) + N);
        Move(RecvBuf, HeaderText[Length(HeaderText) - N + 1], N);
        P := Pos(#13#10#13#10, HeaderText);
        if Length(HeaderText) > MAX_HEADER_SIZE then
        begin
          WriteLn('* Entete trop volumineux.');
          Exit;
        end;
      until P > 0;

      if not ResponseIsOk(HeaderText) then
      begin
        P := Pos(#13#10, HeaderText);
        if P > 0 then WriteLn('* Refuse : ', Copy(HeaderText, 1, P - 1))
        else WriteLn('* Refuse par le serveur.');
        Exit;
      end;

      MetaInt := StrToIntDef(ExtractHeader(HeaderText, 'icy-metaint'), 0);
      Album := ExtractHeader(HeaderText, 'icy-name');
      if Album = '' then Album := 'Radio';

      Writer := TTrackWriter.Create(RootDir, Album);

      MetaRemaining := MetaInt;
      MetaLen := 0;
      MetaUsed := 0;
      InMeta := False;

      WriteLn('* Dossier : ', Writer.AlbumDir);
      WriteLn('* Un fichier par chanson (icy-metaint=', MetaInt, ')');
      if MetaInt = 0 then
        WriteLn('* ATTENTION : pas de metadonnees ICY -> un seul fichier.');

      // Octets audio eventuellement lus avec l'entete
      Remainder := Copy(HeaderText, P + 4, MaxInt);
      if Length(Remainder) > 0 then
        ConsumeAudio(PByte(PAnsiChar(Remainder)), Length(Remainder));

      Result := True;
      Timeouts := 0;
      while not StopRequested do
      begin
        N := recv(Sock, RecvBuf, SizeOf(RecvBuf), 0);
        if N > 0 then
        begin
          Timeouts := 0;
          ConsumeAudio(@RecvBuf[0], N);
        end
        else if N = 0 then
        begin
          WriteLn('* Flux ferme par le serveur.');
          Break;
        end
        else
        begin
          if WSAGetLastError = WSAETIMEDOUT then
          begin
            Inc(Timeouts);
            if Timeouts >= STALL_TIMEOUTS then
            begin
              WriteLn('* Flux interrompu (timeout).');
              Break;
            end;
            Continue;   // on garde la main pour reagir vite a Ctrl+C
          end;
          WriteLn('* recv() erreur : ', WSAGetLastError);
          Break;
        end;
      end;

      WriteLn('* Octets enregistres : ', Writer.Total);
    except
      on E: Exception do
        WriteLn('* Exception : ', E.Message);
    end;
  finally
    Writer.Free;
    shutdown(Sock, SD_BOTH);
    closesocket(Sock);
  end;
end;

{ ---------------------------------------------------------- principal }

var
  WsaData: TWsaData;
  Host, Path: AnsiString;
  RootDir: string;
  Port: Word;
  I: Integer;

begin
  // Parametres : HsIdirStreaming.exe [hote] [port] [chemin] [dossier_sortie]
  Host := DEFAULT_HOST;
  Port := DEFAULT_PORT;
  Path := DEFAULT_PATH;
  RootDir := GetCurrentDir;
  if ParamStr(1) <> '' then Host := AnsiString(ParamStr(1));
  if ParamStr(2) <> '' then Port := Word(StrToIntDef(ParamStr(2), DEFAULT_PORT));
  if ParamStr(3) <> '' then Path := AnsiString(ParamStr(3));
  if ParamStr(4) <> '' then RootDir := ParamStr(4);

  WriteLn('**************************************************');
  WriteLn('  Hs32-Idir PsyTrance Stream Recorder');
  WriteLn('  Hote       : ', Host);
  WriteLn('  Port       : ', Port);
  WriteLn('  Flux       : /', Path);
  WriteLn('  Sortie     : ', RootDir);
  WriteLn('  1 fichier .mp3 par chanson, dossier "<radio> - <annee>".');
  WriteLn('  Ctrl+C pour arreter proprement.');
  WriteLn('**************************************************');

  for I := 1 to 5 do
  begin
    if WSAStartup(MAKEWORD(2, 2), WsaData) = 0 then Break;
    Sleep(300);
  end;
  if I > 5 then
  begin
    WriteLn('* WSAStartup a echoue.');
    Halt(1);
  end;

  gStopEvent := CreateEvent(nil, True, False, nil);
  SetConsoleCtrlHandler(@CtrlHandler, True);

  try
    while not StopRequested do
    begin
      RunSession(Host, Port, Path, RootDir);
      if StopRequested then Break;
      WriteLn('* Reconnexion dans ', RECONNECT_DELAY_MS div 1000,
              's... (Ctrl+C pour quitter)');
      WaitForSingleObject(gStopEvent, RECONNECT_DELAY_MS);
    end;
  finally
    WriteLn('');
    WriteLn('* Fermeture...');
    WSACleanup();
    WriteLn('* Termine.');
  end;

  Halt(0);
end.
