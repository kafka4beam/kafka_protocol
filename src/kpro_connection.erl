%%%   Copyright (c) 2014-2021, Klarna Bank AB (publ)
%%%   Copyright (c) 2021-2025, Kafka4beam
%%%
%%%   Licensed under the Apache License, Version 2.0 (the "License");
%%%   you may not use this file except in compliance with the License.
%%%   You may obtain a copy of the License at
%%%
%%%       http://www.apache.org/licenses/LICENSE-2.0
%%%
%%%   Unless required by applicable law or agreed to in writing, software
%%%   distributed under the License is distributed on an "AS IS" BASIS,
%%%   WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
%%%   See the License for the specific language governing permissions and
%%%   limitations under the License.
%%%

-module(kpro_connection).

%% API
-export([ all_cfg_keys/0
        , get_api_vsns/1
        , get_endpoint/1
        , get_tcp_sock/1
        , init/4
        , loop/2
        , request_sync/3
        , request_async/2
        , send/2
        , start/3
        , stop/1
        , debug/2
        , get_connect_timeout/1
        ]).

%% system calls support for worker process
-export([ system_continue/3
        , system_terminate/4
        , system_code_change/4
        , format_status/2
        ]).

-export_type([ config/0
             , connection/0
             ]).

-include("kpro_private.hrl").
-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").
-endif.

-define(DEFAULT_CONNECT_TIMEOUT, timer:seconds(5)).
-define(DEFAULT_REQUEST_TIMEOUT, timer:minutes(4)).
-define(DEFAULT_CLIENT_SOFTWARE_NAME, <<"erlang-kafka-protocol">>).
-define(SIZE_HEAD_BYTES, 4).

-type cfg_key() :: connect_timeout
                 | client_id
                 | client_software_name
                 | client_software_version
                 | extra_sock_opts
                 | debug
                 | nolink
                 | query_api_versions
                 | request_timeout
                 | sasl
                 | ssl.

-type cfg_val() :: term().
-type config() :: [{cfg_key(), cfg_val()}] | #{cfg_key() => cfg_val()}.
%% Connection configuration.
%%
%% It is a tuple list or map with following keys (all of them are optional):
%% <ul>
%%  <li>`connection_timeout': timeout (in ms) for the initial connection, defaults to 5 seconds</li>
%%  <li>`client_id': string representing the client in Kafka, defaults to "kpro-client"</li>
%%  <li>`client_software_name': name of the client software, sent to Kafka in the
%%       `ApiVersionsRequest' (KIP-511) so that brokers can report it, defaults to "erlang-kafka-protocol";
%%       it may contain only letters, digits, `-' and `.', and must start and end with a letter or digit</li>
%%  <li>`client_software_version': version of the client software, sent the same way and with the same
%%       restrictions as `client_software_name', defaults to the version of the `kafka_protocol' application,
%%       with each character it may not contain replaced with `-'</li>
%%  <li>`extra_sock_opts': extra options passed down to `gen_tpc', defaults to [].
%%       Without an address family option (e.g. `inet' or `inet6'),
%%       an IP address host is connected with its own family, and a hostname
%%       is connected over IPv4 first, then over IPv6 if IPv4 fails.
%%       Add `inet' to use IPv4 only, or `inet6' to use IPv6 only.</li>
%%  <li>`debug': debugging mode, defaults to false</li>
%%  <li>`nolink': whether not to link the `kpro_connection' process to the caller, defaults to false</li>
%%  <li>`query_api_version': whether to query Kafka for supported API versions at the beginning,
%%       so that `kpro' can use newer APIs; the `ApiVersionRequest' was introduced in Kafka 0.10,
%%       so set this to false when using an older version of Kafka; defaults to true.
%%       With true, `ApiVersionRequest' v3 is sent, which carries `client_software_name' and
%%       `client_software_version'; if the broker does not support v3, it replies with
%%       `unsupported_version' or closes the connection, and the query is retried with v0.
%%       A timeout or a v3 reply that does not decode is not retried: for such a server,
%%       set a version number.
%%       It can also be a version number from 0 to 3, then only that version is sent,
%%       and any error fails the connection</li>
%%  <li>`request_timeout': timeout (in ms) for the actual request, defaults to 4 minutes</li>
%%  <li>`sasl': configuration of SASL authentication, can be either `{Mechanism, Username, Password}'
%%       or `{Mechanism, File}' or `undefined', where `Mechanism' is `plain | scram_sha_256 | scram_sha_512',
%%       and `File' is the path to a text file which contains two lines, first line for username
%%       and second line for password; defaults to `undefined'</li>
%%  <li>`ssl': whether to use SSL, defaults to `false', more information can be found in
%%       <a href="https://hexdocs.pm/brod/authentication.html">brod documentation</a></li>
%% </ul>

-type requests() :: kpro_sent_reqs:requests().
-type hostname() :: kpro:hostname().
-type portnum()  :: kpro:portnum().
-type client_id() :: kpro:client_id().
-type connection() :: pid().

-define(undef, undefined).

-record(state, { client_id   :: client_id()
               , parent      :: pid()
               , config      :: config()
               , remote      :: kpro:endpoint()
               , sock        :: gen_tcp:socket() | ssl:sslsocket()
               , mod         :: ?undef | gen_tcp | ssl
               , req_timeout :: ?undef | timeout()
               , api_vsns    :: ?undef | kpro:vsn_ranges()
               , requests    :: ?undef | requests()
               , backlog     :: false | queue:queue()
               }).

-type state() :: #state{}.

%%%_* API ======================================================================

%% @doc Return all config keys make client config management easy.
-spec all_cfg_keys() -> [cfg_key()].
all_cfg_keys() ->
  [ connect_timeout, debug, client_id, request_timeout, sasl, ssl,
    nolink, query_api_versions, extra_sock_opts,
    client_software_name, client_software_version
  ].

%% @doc Connect to the given endpoint.
%% The started connection pid is linked to caller
%% unless `nolink := true' is found in `Config'
-spec start(hostname(), portnum(), config()) -> {ok, pid()} | {error, any()}.
start(Host, Port, Config) when is_list(Config) ->
  start(Host, Port, maps:from_list(Config));
start(Host, Port, #{nolink := true} = Config) ->
  proc_lib:start(?MODULE, init, [self(), host(Host), Port, Config]);
start(Host, Port, Config) ->
  proc_lib:start_link(?MODULE, init, [self(), host(Host), Port, Config]).

%% @doc Same as @link request_async/2.
%% Only that the message towards connection process is a cast (not a call),
%% unless the request requires no ack from Kafka, in which case call is
%% used to avoid message overflow.
%% It always return 'ok'.
-spec send(connection(), kpro:req()) -> ok.
send(Pid, #kpro_req{no_ack = true} = Request) ->
  _ = call(Pid, {send, Request}),
  ok;
send(Pid, Request) ->
  _ = erlang:send(Pid, {{self(), noreply}, {send, Request}}),
  ok.

%% @doc Send a request. Caller should expect to receive a response
%% having `Rsp#kpro_rsp.ref' the same as `Request#kpro_req.ref'
%% unless `Request#kpro_req.no_ack' is set to 'true'
-spec request_async(connection(), kpro:req()) -> ok | {error, any()}.
request_async(Pid, Request) ->
  call(Pid, {send, Request}).

%% @doc Send a request and wait for response for at most Timeout milliseconds.
-spec request_sync(connection(), kpro:req(), timeout()) ->
        ok | {ok, kpro:rsp()} | {error, any()}.
request_sync(Pid, Request, Timeout) ->
  case request_async(Pid, Request) of
    ok when Request#kpro_req.no_ack ->
      ok;
    ok ->
      wait_for_rsp(Pid, Request, Timeout);
    {error, Reason} ->
      {error, Reason}
  end.

%% @doc Stop socket process.
-spec stop(connection()) -> ok | {error, any()}.
stop(Pid) when is_pid(Pid) ->
  call(Pid, stop);
stop(_) ->
  ok.

-spec get_api_vsns(pid()) ->
        {ok, ?undef | kpro:vsn_ranges()} | {error, any()}.
get_api_vsns(Pid) ->
  call(Pid, get_api_vsns).

-spec get_endpoint(pid()) -> {ok, kpro:endpoint()} | {error, any()}.
get_endpoint(Pid) ->
  call(Pid, get_endpoint).

%% @hidden
-spec get_tcp_sock(pid()) -> {ok, port()}.
get_tcp_sock(Pid) ->
  call(Pid, get_tcp_sock).

%% @doc Enable/disable debugging on the socket process.
%%      debug(Pid, pring) prints debug info on stdout
%%      debug(Pid, File) prints debug info into a File
%%      debug(Pid, none) stops debugging
-spec debug(connection(), print | string() | none) -> ok.
debug(Pid, none) ->
  system_call(Pid, {debug, no_debug});
debug(Pid, print) ->
  system_call(Pid, {debug, {trace, true}});
debug(Pid, File) when is_list(File) ->
  system_call(Pid, {debug, {log_to_file, File}}).

%%%_* Internal functions =======================================================

-spec init(pid(), hostname(), portnum(), config()) -> no_return().
init(Parent, Host, Port, Config) ->
  State =
    try
      State0 = connect(Parent, Host, Port, Config),
      ReqTimeout = get_request_timeout(Config),
      ok = send_assert_max_req_age(self(), ReqTimeout),
      Requests = kpro_sent_reqs:new(),
      State0#state{requests = Requests, req_timeout = ReqTimeout}
    catch
      error : Reason ->
        IsSsl = maps:get(ssl, Config, false),
        SaslOpt = maps:get(sasl, Config, ?undef),
        {Cause, _Stage} = Error = connect_error(Reason),
        ok = maybe_log_hint(Host, Port, Cause, IsSsl, SaslOpt),
        proc_lib:init_fail(Parent, {error, Error}, {exit, normal})
    end,
  %% From now on, enter `{active, once}' mode
  %% NOTE: ssl doesn't support `{active, N}'
  ok = setopts(State#state.sock, State#state.mod, [{active, once}]),
  Debug = sys:debug_options(maps:get(debug, Config, [])),
  proc_lib:init_ack(Parent, {ok, self()}),
  loop(State, Debug).

%% Keep the cause first so callers can classify it independently of the stage.
-spec connect_error(term()) -> {term(), connect | api_versions | sasl_handshake | sasl_authenticate}.
connect_error({failed_to_query_api_versions, _} = Reason) ->
  {Reason, api_versions};
connect_error({API, Reason}) when API =:= api_versions;
                                 API =:= sasl_handshake;
                                 API =:= sasl_authenticate ->
  {Reason, API};
connect_error(Reason) ->
  {Reason, connect}.

%% Connect to the given endpoint, then initialize connection.
%% Raise an error exception for any failure.
-spec connect(pid(), hostname(), portnum(), config()) -> state().
connect(Parent, Host, Port, Config) ->
  Timeout = get_connect_timeout(Config),
  Deadline = deadline(Timeout),
  Query = get_api_versions_query(Config),
  try
    connect(Parent, Host, Port, Config, Query, Deadline)
  catch
    throw : api_versions_closed when Query =:= auto ->
      %% The broker closed the connection on ApiVersions v3,
      %% so connect again and query with v0, which every broker supports.
      connect(Parent, Host, Port, Config, 0, Deadline)
  end.

connect(Parent, Host, Port, Config, Query, Deadline) ->
  %% initial active opt should be 'false' before upgrading to ssl
  SockOpts = [{active, false}, binary] ++ get_extra_sock_opts(Config),
  case tcp_connect(Host, Port, SockOpts, Deadline) of
    {ok, Sock} ->
      State = #state{ client_id   = get_client_id(Config)
                    , parent      = Parent
                    , remote      = {Host, Port}
                    , config      = Config
                    , sock        = Sock
                    , backlog     = false
                    },
      init_connection(State, Config, Query, Deadline);
    {error, Reason} ->
      erlang:error(Reason)
  end.

%% Open a TCP connection and pick the address family:
%% * If `SockOpts' has `inet', `inet6', `local', `{ip, _}' or `{ifaddr, _}',
%%   the caller has chosen the family: pass `Host' to `gen_tcp' as is.
%% * If `Host' is an IP address (tuple or string), connect to the address.
%%   An IPv6 string needs this: `gen_tcp' resolves it as an IPv4 hostname.
%% * Otherwise `Host' is a hostname. Connect the default way (IPv4) first.
%%   If that fails before the deadline, try IPv6 with the time left.
tcp_connect(Host, Port, SockOpts, Deadline) ->
  case has_family_opt(SockOpts) of
    true -> gen_tcp:connect(Host, Port, SockOpts, timeout(Deadline));
    false -> tcp_connect_auto(parse_ip(Host), Port, SockOpts, Deadline)
  end.

tcp_connect_auto(IP, Port, SockOpts, Deadline) when is_tuple(IP) ->
  gen_tcp:connect(IP, Port, SockOpts, timeout(Deadline));
tcp_connect_auto(Host, Port, SockOpts, Deadline) ->
  case gen_tcp:connect(Host, Port, SockOpts, timeout(Deadline)) of
    {ok, Sock} ->
      {ok, Sock};
    {error, Reason} ->
      case timeout(Deadline) of
        0 ->
          {error, Reason};
        Timeout ->
          case gen_tcp:connect(Host, Port, [inet6 | SockOpts], Timeout) of
            {ok, Sock} -> {ok, Sock};
            {error, Reason6} -> {error, ipv4_or_ipv6_error(Reason, Reason6)}
          end
      end
  end.

%% Report the IPv4 error, as before IPv6 fallback existed,
%% unless the hostname has no IPv4 address.
ipv4_or_ipv6_error(nxdomain, Reason6) -> Reason6;
ipv4_or_ipv6_error(Reason, _Reason6) -> Reason.

has_family_opt(SockOpts) ->
  lists:any(fun(inet) -> true;
               (inet6) -> true;
               (local) -> true;
               ({ip, _}) -> true;
               ({ifaddr, _}) -> true;
               (_) -> false
            end, SockOpts).

parse_ip(Host) when is_list(Host) ->
  case inet:parse_strict_address(Host) of
    {ok, IP} -> IP;
    {error, _} -> Host
  end;
parse_ip(Host) ->
  Host.

%% Initialize connection.
%% * Upgrade to SSL
%% * SASL authentication
%% * Query API versions
init_connection(#state{ client_id = ClientId
                      , sock = Sock
                      , remote = {Host, _}
                      } = State, Config, Query, Deadline) ->
  %% adjusting buffer size as per recommendation at
  %% http://erlang.org/doc/man/inet.html#setopts-2
  %% idea is from github.com/epgsql/epgsql
  {ok, [{recbuf, RecBufSize}, {sndbuf, SndBufSize}]} =
    inet:getopts(Sock, [recbuf, sndbuf]),
  ok = inet:setopts(Sock, [{buffer, max(RecBufSize, SndBufSize)}]),
  SslOpts = maps:get(ssl, Config, false),
  Mod = get_tcp_mod(SslOpts),
  NewSock = maybe_upgrade_to_ssl(Sock, Mod, SslOpts, Host, timeout(Deadline)),
  %% from now on, it's all packet-4 messages
  ok = setopts(NewSock, Mod, [{packet, 4}]),
  Versions =
    case Query of
      false -> ?undef;
      _ -> query_api_versions(NewSock, Mod, ClientId, Config, Query, Deadline)
    end,
  State1 = State#state{mod = Mod, sock = NewSock, api_vsns = Versions},
  sasl_authenticate(State1, fun kpro_sasl:auth_with_stage/8).

%% With `auto', send ApiVersions v3 with the client software name and version
%% (KIP-511), so that the broker can report them, e.g. in its metrics.
%% A broker that does not support v3 replies with `unsupported_version',
%% or closes the connection: then query again with v0, which every broker supports.
%% With a version number, query with that version only.
query_api_versions(Sock, Mod, ClientId, Config, auto, Deadline) ->
  try query_api_versions(Sock, Mod, ClientId, Config, 3, Deadline) of
    Versions -> Versions
  catch
    error : {failed_to_query_api_versions, ?unsupported_version} ->
      query_api_versions(Sock, Mod, ClientId, Config, 0, Deadline);
    error : {api_versions, Reason} = Error ?BIND_STACKTRACE(Stack) ->
      ?GET_STACKTRACE(Stack),
      case is_closed(Reason) of
        true ->
          _ = Mod:close(Sock),
          throw(api_versions_closed);
        false ->
          erlang:raise(error, Error, Stack)
      end
  end;
query_api_versions(Sock, Mod, ClientId, Config, Vsn, Deadline) ->
  Req = kpro_req_lib:make(api_versions, Vsn, api_versions_fields(Config, Vsn)),
  Rsp = kpro_lib:send_and_recv(Req, Sock, Mod, ClientId, timeout(Deadline)),
  api_versions(Rsp).

%% The socket was closed or reset while sending or receiving:
%% `recv' returns the reason, and a failed `send' makes `ok = Mod:send(..)' a badmatch.
%% `gen_tcp' reports a reset as `closed', unless `show_econnreset' is set.
is_closed(closed) -> true;
is_closed(econnreset) -> true;
is_closed(epipe) -> true;
is_closed({badmatch, {error, Reason}}) -> is_closed(Reason);
is_closed(_) -> false.

api_versions_fields(Config, 3) ->
  [ {client_software_name, get_client_software_name(Config)}
  , {client_software_version, get_client_software_version(Config)}
  ];
api_versions_fields(_Config, _Vsn) ->
  [].

api_versions(Rsp) ->
  ErrorCode = find(error_code, Rsp),
  case ErrorCode =:= ?no_error of
    true ->
      Versions = find(api_keys, Rsp),
      F = fun(V, Acc) ->
          API = find(api_key, V),
          MinVsn = find(min_version, V),
          MaxVsn = find(max_version, V),
          case is_atom(API) of
            true ->
              %% known API for client
              Acc#{API => {MinVsn, MaxVsn}};
            false ->
              %% a broker-only (ClusterAction) API
              Acc
          end
      end,
      lists:foldl(F, #{}, Versions);
    false ->
      erlang:error({failed_to_query_api_versions, ErrorCode})
  end.

get_tcp_mod(_SslOpts = true)  -> ssl;
get_tcp_mod(_SslOpts = [_|_]) -> ssl;
get_tcp_mod(_)                -> gen_tcp.

%% insert {server_name_indication, Host} if not already present
%% Some special values are allowed:
%% * auto: use the host as SNI
%% * disable: do not use SNI, passed to ssl as `disable', which also
%%   disables the hostname verification of the server certificate
%% * none: same as disable
%% * undefined: same as auto (for backward compatibility)
insert_server_name_indication(SslOpts0, Host) ->
  SNI = ensure_string(proplists:get_value(server_name_indication, SslOpts0)),
  SslOpts = proplists:delete(server_name_indication, SslOpts0),
  insert_server_name_indication(SNI, ensure_string(Host), SslOpts).

insert_server_name_indication("", Host, SslOpts) ->
  [{server_name_indication, Host} | SslOpts];
insert_server_name_indication("undefined", Host, SslOpts) ->
  [{server_name_indication, Host} | SslOpts];
insert_server_name_indication("auto", Host, SslOpts) ->
  [{server_name_indication, Host} | SslOpts];
insert_server_name_indication("none", _Host, SslOpts) ->
  [{server_name_indication, disable} | SslOpts];
insert_server_name_indication("disable", _Host, SslOpts) ->
  [{server_name_indication, disable} | SslOpts];
insert_server_name_indication(SNI, _Host, SslOpts) ->
  [{server_name_indication, SNI} | SslOpts].

%% inet:hostname() is atom() | string()
%% however sni() is only allowed to be string()
ensure_string(Host) when is_atom(Host) -> atom_to_list(Host);
ensure_string(Host) when is_binary(Host) -> binary_to_list(Host);
ensure_string(Host) -> Host.

maybe_upgrade_to_ssl(Sock, _Mod = ssl, SslOpts0, Host, Timeout) ->
  SslOpts1 = case SslOpts0 of
              true -> [{verify, verify_none}];
              [_|_] -> SslOpts0
            end,
  SslOpts = insert_server_name_indication(SslOpts1, Host),
  case ssl:connect(Sock, SslOpts, Timeout) of
    {ok, NewSock} -> NewSock;
    {error, Reason} -> erlang:error({failed_to_upgrade_to_ssl, Reason})
  end;
maybe_upgrade_to_ssl(Sock, _Mod, _SslOpts, _Host, _Timeout) ->
  Sock.

setopts(Sock, _Mod = gen_tcp, Opts) -> inet:setopts(Sock, Opts);
setopts(Sock, _Mod = ssl, Opts)     ->  ssl:setopts(Sock, Opts).

-spec wait_for_rsp(connection(), kpro:req(), timeout()) ->
        {ok, term()} | {error, any()}.
wait_for_rsp(Pid, #kpro_req{ref = Ref}, Timeout) ->
  Mref = erlang:monitor(process, Pid),
  receive
    {msg, Pid, #kpro_rsp{ref = Ref} = Rsp} ->
      erlang:demonitor(Mref, [flush]),
      {ok, Rsp};
    {'DOWN', Mref, _, _, Reason} ->
      {error, {connection_down, Reason}}
  after
    Timeout ->
      erlang:demonitor(Mref, [flush]),
      {error, timeout}
  end.

system_call(Pid, Request) ->
  Mref = erlang:monitor(process, Pid),
  erlang:send(Pid, {system, {self(), Mref}, Request}),
  receive
    {Mref, Reply} ->
      erlang:demonitor(Mref, [flush]),
      Reply;
    {'DOWN', Mref, _, _, Reason} ->
      {error, {connection_down, Reason}}
  end.

call(Pid, Request) ->
  Mref = erlang:monitor(process, Pid),
  erlang:send(Pid, {{self(), Mref}, Request}),
  receive
    {Mref, Reply} ->
      erlang:demonitor(Mref, [flush]),
      Reply;
    {'DOWN', Mref, _, _, Reason} ->
      {error, {connection_down, Reason}}
  end.

-spec maybe_reply({pid(), reference() | noreply}, term()) -> ok.
maybe_reply({_, noreply}, _) ->
  ok;
maybe_reply({To, Ref}, Reply) ->
  _ = erlang:send(To, {Ref, Reply}),
  ok.

loop(#state{} = State, Debug) ->
  Msg = receive Input -> Input end,
  decode_msg(Msg, State, Debug).

decode_msg({system, From, Msg}, #state{parent = Parent} = State, Debug) ->
  sys:handle_system_msg(Msg, From, Parent, ?MODULE, Debug, State);
decode_msg(Msg, State, [] = Debug) ->
  handle_msg(Msg, State, Debug);
decode_msg(Msg, State, Debug0) ->
  Debug = sys:handle_debug(Debug0, fun print_msg/3, State, Msg),
  handle_msg(Msg, State, Debug).

handle_msg({_, Sock, Bin}, #state{ sock     = Sock
                                 , requests = Requests
                                 , mod      = Mod
                                 } = State, Debug) when is_binary(Bin) ->
  ok = setopts(Sock, Mod, [{active, once}]),
  {CorrId, Body} = kpro_lib:decode_corr_id(Bin),
  {Caller, Ref, API, Vsn} = kpro_sent_reqs:get_req(Requests, CorrId),
  Rsp = kpro_rsp_lib:decode(API, Vsn, Body, Ref),
  ok = kafka_reply(Caller, {msg, self(), Rsp}),
  NewRequests = kpro_sent_reqs:del(Requests, CorrId),
  State1 = maybe_flush_backlog(State#state{requests = NewRequests}),
  ?MODULE:loop(State1, Debug);
handle_msg(assert_max_req_age, #state{ requests = Requests
                                     , req_timeout = ReqTimeout
                                     } = State, Debug) ->
  SockPid = self(),
  erlang:spawn_link(fun() ->
                        ok = assert_max_req_age(Requests, ReqTimeout),
                        ok = send_assert_max_req_age(SockPid, ReqTimeout)
                    end),
  ?MODULE:loop(State, Debug);
handle_msg({tcp_closed, Sock}, #state{sock = Sock}, _) ->
  exit({shutdown, tcp_closed});
handle_msg({ssl_closed, Sock}, #state{sock = Sock}, _) ->
  exit({shutdown, ssl_closed});
handle_msg({tcp_error, Sock, Reason}, #state{sock = Sock}, _) ->
  exit({shutdown, Reason});
handle_msg({ssl_error, Sock, Reason}, #state{sock = Sock}, _) ->
  exit({shutdown, Reason});
handle_msg({_From, {send, _}} = Msg, #state{backlog = false} = State, Debug) ->
  State1 = send_request(Msg, State),
  ?MODULE:loop(State1, Debug);
handle_msg({_From, {send, _}} = Msg, #state{backlog = Q} = State, Debug) ->
  %% Avoid sending new requests until in-flight requests have been resolved
  State1 = State#state{backlog = queue:in(Msg, Q)},
  ?MODULE:loop(State1, Debug);
handle_msg({From, get_api_vsns}, State, Debug) ->
  maybe_reply(From, {ok, State#state.api_vsns}),
  ?MODULE:loop(State, Debug);
handle_msg({From, get_endpoint}, State, Debug) ->
  maybe_reply(From, {ok, State#state.remote}),
  ?MODULE:loop(State, Debug);
handle_msg({From, get_tcp_sock}, State, Debug) ->
  maybe_reply(From, {ok, State#state.sock}),
  ?MODULE:loop(State, Debug);
handle_msg({From, stop}, #state{mod = Mod, sock = Sock}, _Debug) ->
  Mod:close(Sock),
  maybe_reply(From, ok),
  ok;
handle_msg(sasl_authenticate, State, Debug) ->
  State1 = prepend_to_backlog(State, sasl_authenticate),
  State2 = maybe_flush_backlog(State1),
  ?MODULE:loop(State2, Debug);
handle_msg(Msg, #state{} = State, Debug) ->
  error_logger:warning_msg("[~p] ~p got unrecognized message: ~p",
                          [?MODULE, self(), Msg]),
  ?MODULE:loop(State, Debug).

send_request({From, {send, Request}},
             #state{ client_id = ClientId
                     , mod       = Mod
                     , sock      = Sock
                     , requests  = Requests
                   } = State) ->
  {Caller, _Ref} = From,
  #kpro_req{api = API, vsn = Vsn} = Request,
  {CorrId, NewRequests} =
    case Request of
      #kpro_req{no_ack = true} ->
        kpro_sent_reqs:increment_corr_id(Requests);
      #kpro_req{ref = Ref} ->
        kpro_sent_reqs:add(Requests, Caller, Ref, API, Vsn)
    end,
  RequestIoData = kpro_req_lib:encode(ClientId, CorrId, Request),
  Res = case Mod of
          gen_tcp -> gen_tcp:send(Sock, RequestIoData);
          ssl     -> ssl:send(Sock, RequestIoData)
        end,
  case Res of
    ok ->
      maybe_reply(From, ok);
    {error, Reason0} ->
      Reason = [ {api, API}
               , {vsn, Vsn}
               , {caller, Caller}
               , {reason, Reason0}
               ],
      exit({shutdown, Reason})
  end,
  State#state{requests = NewRequests}.

prepend_to_backlog(#state{backlog = false} = State, Item) ->
  State#state{backlog = queue:from_list([Item])};
prepend_to_backlog(#state{backlog = Backlog} = State, Item) ->
  State#state{backlog = queue:in_r(Item, Backlog)}.

maybe_flush_backlog(#state{backlog = false} = State) ->
  State;
maybe_flush_backlog(#state{requests = Requests, backlog = Backlog} = State) ->
  case queue:out(Backlog) of
    {{value, sasl_authenticate}, RemainingBacklog} ->
      %% Only authentication needs to wait for all in-flight responses.
      case kpro_sent_reqs:is_empty(Requests) of
        true ->
          NewState = reauthenticate(State#state{backlog = RemainingBacklog}),
          maybe_flush_backlog(NewState);
        false ->
          State
      end;
    {{value, {_From, {send, _}} = Msg}, RemainingBacklog} ->
      NewState = send_request(Msg, State#state{backlog = RemainingBacklog}),
      maybe_flush_backlog(NewState);
    {empty, _} ->
      State#state{backlog = false}
  end.

%% If the socket closes during reauthentication, exit with `shutdown' like the
%% socket close handlers in the loop, so the owner reconnects without a crash
%% report.
reauthenticate(State) ->
  try
    sasl_authenticate(State, fun kpro_sasl:auth/8)
  catch
    error : {API, closed} when API =:= sasl_handshake; API =:= sasl_authenticate ->
      exit({shutdown, {sasl_reauthentication_failed, {API, closed}}})
  end.

sasl_authenticate(#state{client_id = ClientId, mod = Mod, sock = Sock, remote = {Host, _Port}, api_vsns = Versions, config = Config} = State, Auth) ->
  Timeout = get_connect_timeout(Config),
  Deadline = deadline(Timeout),
  SaslOpts = get_sasl_opt(Config),
  {HandshakeVsn, AuthenticateVsn} = sasl_versions(SaslOpts, Versions),
  ok = setopts(Sock, Mod, [{active, false}]),
  case Auth(Host, Sock, Mod, ClientId, timeout(Deadline), SaslOpts, HandshakeVsn, AuthenticateVsn) of
    ok ->
      ok;
    {ok, ServerResponse} ->
      case find(session_lifetime_ms, ServerResponse) of
        Lifetime when is_integer(Lifetime) andalso Lifetime > 0 ->
          %% Broker can report back a maximal session lifetime: https://kafka.apache.org/protocol#The_Messages_SaslAuthenticate.
          %% Respect the session lifetime by draining in-flight requests and re-authenticating in half the time.
          ReauthenticationDeadline = reauthentication_delay(Lifetime),
          _ = erlang:send_after(ReauthenticationDeadline, self(), sasl_authenticate),
          ok;
        _ ->
          ok
      end
  end,
  ok = setopts(Sock, Mod, [{active, once}]),
  State.

%% Keep the timer positive and within the portable relative-timeout range.
reauthentication_delay(Lifetime) ->
  min(16#ffffffff, max(1, Lifetime div 2)).

%% Only built-in mechanisms negotiate the Authenticate API. Callbacks keep
%% receiving the handshake version through their existing interface.
sasl_versions({Mechanism, _, _}, Versions) when ?IS_PLAIN_OR_SCRAM(Mechanism) ->
  HandshakeVsn = sasl_version(sasl_handshake, Versions),
  AuthenticateVsn = case HandshakeVsn of
                      0 -> 0;
                      _ -> sasl_version(sasl_authenticate, Versions)
                    end,
  {HandshakeVsn, AuthenticateVsn};
sasl_versions(_, Versions) ->
  HandshakeVsn = case Versions of
                   #{sasl_handshake := {_, V}} -> V;
                   _ -> 0
                 end,
  {HandshakeVsn, 0}.

sasl_version(API, Versions) ->
  case Versions of
    #{API := Range} ->
      {_, Max} = kpro_api_vsn:intersect(API, Range),
      Max;
    _ -> 0
  end.

kafka_reply(_CallerPid, {msg, _SelfPid, #kpro_rsp{ref = {alias, Ref}}} = Msg) ->
  erlang:send(Ref, Msg),
  ok;
kafka_reply(Pid, Msg) when is_pid(Pid) ->
  _ = erlang:send(Pid, Msg),
  ok.

system_continue(_Parent, Debug, State) ->
  ?MODULE:loop(State, Debug).

-spec system_terminate(any(), _, _, _) -> no_return().
system_terminate(Reason, _Parent, Debug, _Misc) ->
  sys:print_log(Debug),
  exit(Reason).

system_code_change(State, _Module, _Vsn, _Extra) ->
  {ok, State}.

format_status(Opt, Status) ->
  {Opt, Status}.

print_msg(Device, {_From, {send, Request}}, State) ->
  do_print_msg(Device, "send: ~p", [Request], State);
print_msg(Device, {_From, {get_api_vsns, Request}}, State) ->
  do_print_msg(Device, "get_api_vsns", [Request], State);
print_msg(Device, sasl_authenticate, State) ->
  do_print_msg(Device, "sasl_authenticate", [], State);
print_msg(Device, {tcp, _Sock, Bin}, State) ->
  do_print_msg(Device, "tcp: ~p", [Bin], State);
print_msg(Device, {ssl, _Sock, Bin}, State) ->
  do_print_msg(Device, "ssl: ~p", [Bin], State);
print_msg(Device, {tcp_closed, _Sock}, State) ->
  do_print_msg(Device, "tcp_closed", [], State);
print_msg(Device, {tcp_error, _Sock, Reason}, State) ->
  do_print_msg(Device, "tcp_error: ~p", [Reason], State);
print_msg(Device, {_From, stop}, State) ->
  do_print_msg(Device, "stop", [], State);
print_msg(Device, Msg, State) ->
  do_print_msg(Device, "unknown msg: ~p", [Msg], State).

do_print_msg(Device, Fmt, Args, State) ->
  CorrId = kpro_sent_reqs:get_corr_id(State#state.requests),
  io:format(Device, "[~s] ~p [~10..0b] " ++ Fmt ++ "~n",
            [ts(), self(), CorrId] ++ Args).

ts() ->
  Now = os:timestamp(),
  {_, _, MicroSec} = Now,
  {{Y, M, D}, {HH, MM, SS}} = calendar:now_to_local_time(Now),
  lists:flatten(io_lib:format("~.4.0w-~.2.0w-~.2.0w ~.2.0w:~.2.0w:~.2.0w.~w",
                              [Y, M, D, HH, MM, SS, MicroSec])).

-spec get_extra_sock_opts(config()) -> [gen_tcp:connect_option()].
get_extra_sock_opts(Config) ->
  maps:get(extra_sock_opts, Config, []).

-spec get_connect_timeout(config()) -> timeout().
get_connect_timeout(Config) ->
  maps:get(connect_timeout, Config, ?DEFAULT_CONNECT_TIMEOUT).

%% Get request timeout from config.
-spec get_request_timeout(config()) -> timeout().
get_request_timeout(Config) ->
  maps:get(request_timeout, Config, ?DEFAULT_REQUEST_TIMEOUT).

-spec assert_max_req_age(requests(), timeout()) -> ok | no_return().
assert_max_req_age(Requests, Timeout) ->
  case kpro_sent_reqs:scan_for_max_age(Requests) of
    Age when Age > Timeout ->
      erlang:exit({shutdown, request_timeout});
    _ ->
      ok
  end.

%% Send the 'assert_max_req_age' message to connection process.
%% The send interval is set to a half of configured timeout.
-spec send_assert_max_req_age(connection(), timeout()) -> ok.
send_assert_max_req_age(Pid, Timeout) when Timeout >= 1000 ->
  %% Check every 1 minute
  %% or every half of the timeout value if it's less than 2 minute
  SendAfter = erlang:min(Timeout div 2, timer:minutes(1)),
  _ = erlang:send_after(SendAfter, Pid, assert_max_req_age),
  ok.

%% So far supported endpoint is tuple {Hostname, Port}
%% which lacks of hint on which protocol to use.
%% It would be a bit nicer if we support endpoint formats like below:
%%    PLAINTEX://hostname:port
%%    SSL://hostname:port
%%    SASL_PLAINTEXT://hostname:port
%%    SASL_SSL://hostname:port
%% which may give some hint for early config validation before trying to
%% connect to the endpoint.
%%
%% However, even with the hint, it is still quite easy to misconfig and endup
%% with a clueless crash report.  Here we try to make a guess on what went
%% wrong in case there was an error during connection estabilishment.
maybe_log_hint(Host, Port, Reason, IsSsl, SaslOpt) ->
  case hint_msg(Reason, IsSsl, SaslOpt) of
    ?undef ->
      ok;
    Msg ->
      error_logger:error_msg("Failed to connect to ~s:~p\n~s\n",
                             [Host, Port, Msg])
  end.

hint_msg({failed_to_upgrade_to_ssl, R}, _IsSsl, SaslOpt) when R =:= closed;
                                                              R =:= timeout ->
  case SaslOpt of
    ?undef -> "Make sure connecting to a 'SSL://' listener";
    _      -> "Make sure connecting to 'SASL_SSL://' listener"
  end;
hint_msg({sasl_auth_error, 'IllegalSaslState'}, true, _SaslOpt) ->
  "Make sure connecting to 'SASL_SSL://' listener";
hint_msg({sasl_auth_error, 'IllegalSaslState'}, false, _SaslOpt) ->
  "Make sure connecting to 'SASL_PLAINTEXT://' listener";
hint_msg({sasl_auth_error, {badmatch, {error, enomem}}}, false, _SaslOpts) ->
  %% This happens when KAFKA is expecting SSL handshake
  %% but client started SASL handshake instead
  "Make sure 'ssl' option is in client config, \n"
  "or make sure connecting to 'SASL_PLAINTEXT://' listener";
hint_msg(_, _, _) ->
  %% Sorry, I have no clue, please read the crash log
  ?undef.

%% Get sasl options from connection config.
-spec get_sasl_opt(config()) -> cfg_val().
get_sasl_opt(Config) ->
  case maps:get(sasl, Config, ?undef) of
    {Mechanism, User, Pass0} when ?IS_PLAIN_OR_SCRAM(Mechanism) ->
      Pass = unwrap_pass(Pass0),
      {Mechanism, User, Pass};
    {Mechanism, File} when ?IS_PLAIN_OR_SCRAM(Mechanism) ->
      {User, Pass} = read_sasl_file(File),
      {Mechanism, User, Pass};
    Other ->
      Other
  end.

unwrap_pass(Fun) when is_function(Fun) ->
  unwrap_pass(Fun());
unwrap_pass(Pass) ->
  Pass.

%% Read a regular file, assume it has two lines:
%% First line is the sasl-plain username
%% Second line is the password
-spec read_sasl_file(file:name_all()) -> {binary(), binary()}.
read_sasl_file(File) ->
  case file:read_file(File) of
    {ok, Bin} ->
      Lines = binary:split(Bin, <<"\n">>, [global]),
      case lists:filter(fun(Line) -> Line =/= <<>> end, Lines) of
        [User, Pass] ->
          {User, Pass};
        _ ->
          erlang:error(#{reason => bad_format, file => File})
      end;
    {error, Reason} ->
      erlang:error(#{reason => Reason, file => File})
  end.

%% Allow binary() host name.
host(Host) when is_binary(Host) -> binary_to_list(Host);
host(Host) -> Host.

%% Ensure binary client id
get_client_id(Config) ->
  ClientId = maps:get(client_id, Config, <<"kpro-client">>),
  case is_atom(ClientId) of
    true -> atom_to_binary(ClientId, utf8);
    false -> ClientId
  end.

%% `true' (default) is `auto': v3, then v0 if the broker does not support v3.
get_api_versions_query(Config) ->
  case maps:get(query_api_versions, Config, true) of
    true -> auto;
    false -> false;
    Vsn when is_integer(Vsn) andalso Vsn >= 0 andalso Vsn =< 3 -> Vsn;
    Other -> erlang:error({bad_config, query_api_versions, Other})
  end.

get_client_software_name(Config) ->
  Name = maps:get(client_software_name, Config, ?DEFAULT_CLIENT_SOFTWARE_NAME),
  ensure_client_software(client_software_name, Name).

%% Defaults to the version of the kafka_protocol application.
get_client_software_version(#{client_software_version := Version}) ->
  ensure_client_software(client_software_version, Version);
get_client_software_version(_Config) ->
  case application:get_key(kafka_protocol, vsn) of
    {ok, Vsn} -> client_software_version(Vsn);
    undefined -> <<"unknown">> %% the application is not loaded
  end.

%% The application version is not a valid client software version when it is
%% not built from a tag, e.g. "4.3.11+build.508.ref2fd144e".
client_software_version(Vsn) ->
  Version = re:replace(Vsn, "[^a-zA-Z0-9.-]", "-", [global, {return, binary}]),
  case is_client_software(Version) of
    true -> Version;
    false -> <<"unknown">>
  end.

%% Brokers reject an ApiVersions request whose client software name
%% or version does not match this pattern.
ensure_client_software(Key, Value) ->
  case to_client_software(Value) of
    {ok, Bin} -> Bin;
    error -> erlang:error({bad_config, Key, Value})
  end.

to_client_software(Value) when is_atom(Value) ->
  to_client_software(atom_to_binary(Value, utf8));
to_client_software(Value) when is_binary(Value) orelse is_list(Value) ->
  try unicode:characters_to_binary(Value) of
    Bin when is_binary(Bin) ->
      case is_client_software(Bin) of
        true -> {ok, Bin};
        false -> error
      end;
    _ -> error
  catch
    error : badarg -> error
  end;
to_client_software(_) ->
  error.

%% `\z' and not `$', which also matches before a final newline.
is_client_software(Value) ->
  re:run(Value, "^[a-zA-Z0-9](?:[a-zA-Z0-9\\-.]*[a-zA-Z0-9])?\\z",
         [{capture, none}]) =:= match.

find(FieldName, Struct) -> kpro_lib:find(FieldName, Struct).

deadline(Timeout) ->
  erlang:monotonic_time(millisecond) + Timeout.

timeout(Deadline) ->
  erlang:max(0, Deadline - erlang:monotonic_time(millisecond)).

-ifdef(TEST).
reauthentication_delay_test_() ->
  [?_assertEqual(Expected, reauthentication_delay(Lifetime))
   || {Lifetime, Expected} <- [{1, 1}, {2, 1}, {3, 1}, {4, 2}, {200, 100},
                               {8589934590, 4294967295},
                               {8589934592, 4294967295},
                               {9223372036854775807, 4294967295}]].

read_sasl_file_test_() ->
  Read = fun(Path) -> read_sasl_file(Path) end,
  BadFile = "README.md",
  [
     ?_assertError(#{reason := enoent}, Read("nosuchfile")),
     ?_assertError(#{reason := bad_format}, Read(BadFile))
  ].

is_closed_test_() ->
  [ ?_assert(is_closed(R)) || R <- [closed, econnreset, epipe,
                                    {badmatch, {error, closed}},
                                    {badmatch, {error, econnreset}},
                                    {badmatch, {error, epipe}}]
  ] ++
  [ ?_assertNot(is_closed(R)) || R <- [timeout, {badmatch, {error, timeout}},
                                       {badmatch, ok}, nxdomain]
  ].

client_software_version_test_() ->
  [ ?_assertEqual(<<"4.3.11">>, client_software_version("4.3.11"))
  , ?_assertEqual(<<"4.3.11-build.508.ref2fd144e">>,
                  client_software_version("4.3.11+build.508.ref2fd144e"))
  , ?_assertEqual(<<"4.3.11-rc1">>, client_software_version("4.3.11_rc1"))
  , ?_assertEqual(<<"unknown">>, client_software_version("+"))
  ].

insert_server_name_indication_test_() ->
  Host = "broker.example.com",
  SNI = fun(Opts) ->
            proplists:get_all_values(server_name_indication,
                                     insert_server_name_indication(Opts, Host))
        end,
  [ ?_assertEqual([Host], SNI([]))
  , ?_assertEqual([Host], SNI([{server_name_indication, undefined}]))
  , ?_assertEqual([Host], SNI([{server_name_indication, auto}]))
  , ?_assertEqual([Host], SNI([{server_name_indication, ""}]))
  , ?_assertEqual([disable], SNI([{server_name_indication, none}]))
  , ?_assertEqual([disable], SNI([{server_name_indication, <<"none">>}]))
  , ?_assertEqual([disable], SNI([{server_name_indication, disable}]))
  , ?_assertEqual([disable], SNI([{server_name_indication, "disable"}]))
  , ?_assertEqual(["sni.example.com"],
                  SNI([{server_name_indication, <<"sni.example.com">>}]))
  , ?_assertEqual([{server_name_indication, disable}, {verify, verify_none}],
                  insert_server_name_indication(
                    [{verify, verify_none}, {server_name_indication, none}],
                    Host))
  ].
-endif.

%%%_* Emacs ====================================================================
%%% Local Variables:
%%% allout-layout: t
%%% erlang-indent-level: 2
%%% End:
