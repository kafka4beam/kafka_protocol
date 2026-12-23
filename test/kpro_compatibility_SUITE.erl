%% Socket fixtures use synthetic credentials and Kafka packet-4 frames.
-module(kpro_compatibility_SUITE).
-compile(export_all).
-compile(nowarn_export_all).
-include_lib("eunit/include/eunit.hrl").
-include("kpro.hrl").

all() -> [jmq, authenticate_v1, plain_final_token, authenticate_v0, raw,
          missing_versions, missing_authenticate, query_disabled, raw_nonempty, raw_closed, capped_versions, incompatible_versions, long_lifetime, callback_long_lifetime,
          unauthenticated, callback, callback_legacy, legacy_auth, auth_error,
          handshake_error, missing_sasl_file, closed, timeout,
          correlation_id, truncated, invalid_array, api_error,
          scram, bad_scram_signature, reauthentication,
          reauthentication_pipeline, callback_reauthentication_pipeline,
          reauthentication_closed, api_versions_closed,
          authenticate_closed_no_secret_leak, raw_scram_closed_no_stack,
          connect_any_refused,
          client_software, client_software_config, client_software_fallback,
          client_software_v3_error, client_software_bad_config,
          closed_v3_fallback, reset_v3_fallback, pinned_v3_unsupported, pinned_v3_closed,
          pinned_v0, bad_query_api_versions].

init_per_testcase(_, Config) ->
  process_flag(trap_exit, true),
  Config.
end_per_testcase(_, _) -> ok.

jmq(_) -> success(#{tail => <<0:32>>, token => <<"final-token">>}).
authenticate_v1(_) -> success(#{}).
plain_final_token(_) -> success(#{authenticate => {0, 0}, token => <<"final-token">>}).
authenticate_v0(_) -> success(#{authenticate => {0, 0}}).
raw(_) -> success(#{handshake => {0, 0}, authenticate => {2, 3}}).
missing_versions(_) -> success(#{handshake => missing, authenticate => missing}).
missing_authenticate(_) -> success(#{authenticate => missing}).
query_disabled(_) ->
  with_broker(#{}, fun(Port) ->
      {ok, Pid} = kpro_connection:start("127.0.0.1", Port,
          #{sasl => plain(), query_api_versions => false}),
      Events = flush_events(),
      ?assert(lists:member({request, sasl_handshake, 0}, Events)),
      ?assertEqual([], [E || {request, sasl_authenticate, _} = E <- Events]),
      ok = kpro_connection:stop(Pid)
    end).
raw_nonempty(_) -> failure(#{handshake => {0, 0}, raw_token => <<"unexpected">>}).
raw_closed(_) ->
  with_broker(#{handshake => {0, 0}, raw_close => true}, fun(Port) ->
      ?assertMatch({error, {{sasl_auth_error, bad_credentials}, connect}},
                   connect(Port, plain()))
    end).
capped_versions(_) -> success(#{handshake => {0, 5}, authenticate => {0, 5}}).
incompatible_versions(_) ->
  lists:foreach(fun(Options) ->
      with_broker(Options, fun(Port) ->
          API = case Options of #{handshake := _} -> sasl_handshake; _ -> sasl_authenticate end,
          ?assertMatch({error, {#{reason := incompatible_version_ranges, api := API,
                                 supported := {0, 1}, received := {2, 3}}, _}}, connect(Port, plain()))
        end)
    end, [#{handshake => {2, 3}}, #{authenticate => {2, 3}}]).
unauthenticated(_) ->
  lists:foreach(fun(Options) -> with_broker(Options, fun(Port) ->
      {ok, Pid} = connect(Port, undefined),
      ok = kpro_connection:stop(Pid)
    end) end, [#{handshake => missing, authenticate => missing},
                #{handshake => {2, 3}, authenticate => {2, 3}}]).
callback(_) ->
  lists:foreach(fun(Options) ->
      with_broker(Options, fun(Port) ->
          {ok, Pid} = connect(Port, {callback, ?MODULE, self()}),
          receive {callback, Vsn} -> ?assertEqual(advertised_handshake(Options), Vsn)
          after 1000 -> ct:fail(no_callback) end,
          ok = kpro_connection:stop(Pid)
        end)
    end, [#{handshake => missing, authenticate => missing},
          #{handshake => {0, 1}, authenticate => {2, 3}},
          #{handshake => {0, 5}, authenticate => {2, 3}}]).
callback_legacy(_) ->
  with_broker(#{authenticate => {2, 3}}, fun(Port) ->
      {ok, Pid} = connect(Port, {callback, kpro_compatibility_callback, self()}),
      receive {callback6, <<"test-client">>} -> ok
      after 1000 -> ct:fail(no_legacy_callback) end,
      ok = kpro_connection:stop(Pid)
    end).

%% A broker that closes the connection on ApiVersions v3 is queried again
%% with v0, on a new connection.
closed_v3_fallback(_) ->
  with_broker(#{close_v3 => true}, fun(Port) ->
      {ok, Pid} = connect(Port, plain()),
      ?assertMatch({ok, #{sasl_handshake := {0, 1}}}, kpro:get_api_versions(Pid)),
      ?assertEqual([{request, api_versions, 3}, {request, api_versions, 0}],
                   [E || {request, api_versions, _} = E <- flush_events()]),
      ok = kpro_connection:stop(Pid)
    end).
%% A broker that resets the connection on ApiVersions v3 is queried again too.
%% `gen_tcp' reports a reset as `closed', unless `show_econnreset' is set.
reset_v3_fallback(_) ->
  lists:foreach(fun(SockOpts) -> with_broker(#{reset_v3 => true}, fun(Port) ->
      {ok, Pid} = kpro_connection:start("127.0.0.1", Port,
          #{sasl => plain(), connect_timeout => 400, extra_sock_opts => SockOpts}),
      ?assertMatch({ok, #{sasl_handshake := {0, 1}}}, kpro:get_api_versions(Pid)),
      ?assertEqual([{request, api_versions, 3}, {request, api_versions, 0}],
                   [E || {request, api_versions, _} = E <- flush_events()]),
      ok = kpro_connection:stop(Pid)
    end) end, [[], [{show_econnreset, true}]]).
%% With a version number, only that version is sent, and errors are not retried.
pinned_v3_unsupported(_) ->
  with_broker(#{}, fun(Port) ->
      ?assertMatch({error, {{failed_to_query_api_versions, unsupported_version}, _}},
                   connect_query(Port, 3)),
      ?assertEqual([{request, api_versions, 3}],
                   [E || {request, api_versions, _} = E <- flush_events()])
    end).
pinned_v3_closed(_) ->
  with_broker(#{close_v3 => true}, fun(Port) ->
      ?assertEqual({error, {closed, api_versions}},
                   connect_query(Port, 3)),
      ?assertEqual([{request, api_versions, 3}],
                   [E || {request, api_versions, _} = E <- flush_events()])
    end).
pinned_v0(_) ->
  with_broker(#{api_versions_v3 => true}, fun(Port) ->
      {ok, Pid} = connect_query(Port, 0),
      ?assertEqual([{request, api_versions, 0}],
                   [E || {request, api_versions, _} = E <- flush_events()]),
      ok = kpro_connection:stop(Pid)
    end).
bad_query_api_versions(_) ->
  lists:foreach(fun(Query) ->
      with_broker(#{}, fun(Port) ->
          ?assertMatch({error, {{bad_config, query_api_versions, Query}, _}},
                       connect_query(Port, Query))
        end)
    end, [4, -1, foo]).
connect_query(Port, Query) ->
  kpro_connection:start("127.0.0.1", Port,
      #{sasl => plain(), connect_timeout => 400, query_api_versions => Query}).

%% ApiVersions v3 carries the client software name and version (KIP-511).
client_software(_) ->
  with_broker(#{api_versions_v3 => true, handshake => {0, 5}}, fun(Port) ->
      %% A release loads the application, so the version defaults to its vsn.
      _ = application:load(kafka_protocol),
      {ok, Pid} = connect(Port, plain()),
      {ok, Vsn} = application:get_key(kafka_protocol, vsn),
      Expected = re:replace(Vsn, "[^a-zA-Z0-9.-]", "-", [global, {return, binary}]),
      receive {client_software, Name, Version} ->
          ?assertEqual({<<"erlang-kafka-protocol">>, Expected}, {Name, Version})
      after 1000 -> ct:fail(no_client_software) end,
      Events = flush_events(),
      ?assertEqual([{request, api_versions, 3}],
                   [E || {request, api_versions, _} = E <- Events]),
      %% The versions come from the v3 response.
      ?assert(lists:member({request, sasl_handshake, 1}, Events)),
      ok = kpro_connection:stop(Pid)
    end).
client_software_config(_) ->
  with_broker(#{api_versions_v3 => true}, fun(Port) ->
      {ok, Pid} = kpro_connection:start("127.0.0.1", Port,
          #{sasl => plain(), client_software_name => brod,
            client_software_version => "4.7.2"}),
      receive {client_software, Name, Version} ->
          ?assertEqual({<<"brod">>, <<"4.7.2">>}, {Name, Version})
      after 1000 -> ct:fail(no_client_software) end,
      ok = kpro_connection:stop(Pid)
    end).
%% A broker that does not support ApiVersions v3 is queried again with v0.
client_software_fallback(_) ->
  with_broker(#{}, fun(Port) ->
      {ok, Pid} = connect(Port, plain()),
      ?assertMatch({ok, #{sasl_handshake := {0, 1}}}, kpro:get_api_versions(Pid)),
      ?assertEqual([{request, api_versions, 3}, {request, api_versions, 0}],
                   [E || {request, api_versions, _} = E <- flush_events()]),
      ok = kpro_connection:stop(Pid)
    end).
client_software_v3_error(_) ->
  failure(#{api_versions_v3 => true, versions_v3_error => 42}).
client_software_bad_config(_) ->
  lists:foreach(fun(Config) ->
      with_broker(#{api_versions_v3 => true}, fun(Port) ->
          [{Key, Value}] = maps:to_list(Config),
          ?assertMatch({error, {{bad_config, Key, Value}, _}},
                       kpro_connection:start("127.0.0.1", Port, Config#{sasl => plain()}))
        end)
    end, [#{client_software_name => <<"kafka_protocol">>},
          #{client_software_name => <<"brod\n">>},
          #{client_software_name => <<>>},
          #{client_software_name => <<255>>},
          #{client_software_name => [<<"brod">>, foo]},
          #{client_software_version => <<"4.3.11+local">>},
          #{client_software_version => 42},
          #{client_software_version => {4, 3, 11}}]).

auth(Host, Sock, Vsn, Mod, ClientId, Timeout, {delegate, Opts}) ->
  kpro_sasl:auth(Host, Sock, Mod, ClientId, Timeout, Opts, Vsn, 1);
auth(_, _, _Vsn, _, _, _, #{owner := Owner, lifetime := Lifetime}) ->
  Owner ! callback_authenticated,
  {ok, #{session_lifetime_ms => Lifetime}};
auth(_, _, Vsn, _, _, _, Owner) -> Owner ! {callback, Vsn}, ok.
long_lifetime(_) -> success(#{lifetime => 9223372036854775807}).
callback_long_lifetime(_) ->
  with_broker(#{}, fun(Port) ->
      {ok, Pid} = connect(Port, {callback, ?MODULE, #{owner => self(), lifetime => 9223372036854775807}}),
      receive callback_authenticated -> ok after 1000 -> ct:fail(no_callback) end,
      ?assertMatch({ok, #kpro_rsp{}}, kpro:request_sync(Pid,
          kpro_req_lib:make(metadata, 0, [{topics, []}]), 1000)),
      ok = kpro_connection:stop(Pid)
    end).
legacy_auth(_) ->
  lists:foreach(fun(Token) -> with_broker(#{authenticate => {0, 0}, token => Token}, fun(Port) ->
      {ok, Sock} = gen_tcp:connect("127.0.0.1", Port, [binary, {packet, 4}, {active, false}]),
      ok = kpro_sasl:auth("127.0.0.1", Sock, gen_tcp, <<"test-client">>, 1000, plain(), 1),
      gen_tcp:close(Sock)
    end) end, [<<>>, <<"final-token">>]),
  with_broker(#{authenticate => {0, 0}, error => 58}, fun(Port) ->
      {ok, Sock} = gen_tcp:connect("127.0.0.1", Port, [binary, {packet, 4}, {active, false}]),
      ?assertError({sasl_auth_error, <<>>},
                   kpro_sasl:auth("127.0.0.1", Sock, gen_tcp, <<"test-client">>, 1000, plain(), 1)),
      gen_tcp:close(Sock)
    end).
auth_error(_) ->
  with_broker(#{error => 58}, fun(Port) ->
      ?assertEqual({error, {{sasl_auth_error, <<>>}, sasl_authenticate}},
                   connect(Port, plain()))
    end).
handshake_error(_) ->
  with_broker(#{handshake_error => 34}, fun(Port) ->
      ?assertEqual({error, {{sasl_auth_error, illegal_sasl_state}, sasl_handshake}},
                   connect(Port, plain()))
    end).
missing_sasl_file(Config) ->
  File = filename:join(proplists:get_value(priv_dir, Config), "missing-sasl-credentials"),
  with_broker(#{}, fun(Port) ->
      ?assertEqual({error, {#{reason => enoent, file => File}, connect}},
                   kpro:connect({"127.0.0.1", Port}, #{sasl => {plain, File}, nolink => true}))
    end).
closed(_) -> failure(#{failure => closed}).
timeout(_) ->
  with_broker(#{failure => timeout}, fun(Port) ->
      ?assertEqual({error, {timeout, sasl_authenticate}}, connect(Port, plain()))
    end).
correlation_id(_) -> failure(#{correlation_offset => 1}).
truncated(_) -> failure(#{versions_body => <<0:16, 1:32, 17:16>>}).
invalid_array(_) -> failure(#{versions_body => <<0:16, -1:32/signed>>}).
api_error(_) ->
  with_broker(#{versions_body => <<35:16, 0:32>>}, fun(Port) ->
      ?assertEqual({error, {{failed_to_query_api_versions, unsupported_version}, api_versions}},
                   connect(Port, plain()))
    end).
scram(_) ->
  lists:foreach(fun(Mechanism) ->
      success(#{mechanism => Mechanism, lifetime => 0}),
      success(#{mechanism => Mechanism, handshake => {0,0}})
    end, [scram_sha_256, scram_sha_512]).
bad_scram_signature(_) ->
  failure(#{mechanism => scram_sha_256, bad_signature => true}),
  ?assertEqual(2, length([E || {request, sasl_authenticate, 1} = E <- flush_events()])).
reauthentication(_) ->
  with_broker(#{lifetime => 200, metadata_delay => 250}, fun(Port) ->
      {ok, Pid} = connect(Port, plain()),
      flush_events(),
      Req1 = kpro_req_lib:make(metadata, 0, [{topics, []}]),
      Req2 = kpro_req_lib:make(metadata, 0, [{topics, []}]),
      ok = kpro:request_async(Pid, Req1),
      receive {request, metadata, 0} -> ok after 1000 -> ct:fail(no_request) end,
      timer:sleep(120),
      ok = kpro:request_async(Pid, Req2),
      receive {response, metadata} -> ok after 1000 -> ct:fail(no_response) end,
      receive {request, sasl_handshake, 1} -> ok after 1000 -> ct:fail(no_reauthentication) end,
      receive {msg, Pid, #kpro_rsp{ref = Ref1}} -> ?assertEqual(Req1#kpro_req.ref, Ref1)
      after 1000 -> ct:fail(first_request_lost) end,
      receive {msg, Pid, #kpro_rsp{ref = Ref2}} -> ?assertEqual(Req2#kpro_req.ref, Ref2)
      after 1500 -> ct:fail(queued_request_lost) end,
      ok = kpro_connection:stop(Pid)
    end).

%% If the broker closes the socket during reauthentication, the connection exits
%% with a shutdown reason, not a crash.
reauthentication_closed(_) ->
  with_broker(#{close_reauthentication => true}, fun(Port) ->
      {ok, Pid} = connect(Port, plain()),
      Mref = erlang:monitor(process, Pid),
      Pid ! sasl_authenticate,
      receive {'DOWN', Mref, process, Pid, Reason} ->
          ?assertEqual({shutdown, {sasl_reauthentication_failed, {sasl_handshake, closed}}},
                       Reason)
      after 1000 -> ct:fail(connection_not_stopped) end
    end).

api_versions_closed(_) ->
  with_broker(#{close_api_versions => true}, fun(Port) ->
      ?assertEqual({error, {closed, api_versions}}, connect(Port, undefined))
    end).

authenticate_closed_no_secret_leak(_) ->
  with_broker(#{failure => closed}, fun(Port) ->
      {error, Err} = connect(Port, plain()),
      ?assertEqual({closed, sasl_authenticate}, Err),
      Formatted = iolist_to_binary(io_lib:format("~p", [Err])),
      ?assertEqual(nomatch, binary:match(Formatted, <<"test-password">>))
    end).

raw_scram_closed_no_stack(_) ->
  with_broker(#{handshake => {0, 0}, mechanism => scram_sha_256, raw_close => true}, fun(Port) ->
      ?assertEqual({error, {{sasl_auth_error, closed}, connect}},
                   connect(Port, {scram_sha_256, <<"test-user">>, <<"test-password">>}))
    end).

connect_any_refused(_) ->
  Endpoint = {"127.0.0.1", unused_local_port()},
  ?assertEqual({error, [{Endpoint, {econnrefused, connect}}]},
               kpro:connect_any([Endpoint], #{connect_timeout => 200})).

unused_local_port() ->
  {ok, LSock} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
  {ok, Port} = inet:port(LSock),
  ok = gen_tcp:close(LSock),
  Port.

%% Queued and new requests must resume pipelining after each reauthentication.
reauthentication_pipeline(_) ->
  lists:foreach(fun(Mechanism) ->
      Sasl = {Mechanism, <<"test-user">>, <<"test-password">>},
      check_reauthentication_pipeline(Sasl, Mechanism)
    end, [plain, scram_sha_256, scram_sha_512]).

callback_reauthentication_pipeline(_) ->
  check_reauthentication_pipeline({callback, ?MODULE, {delegate, plain()}}, plain).

check_reauthentication_pipeline(Sasl, Mechanism) ->
  with_broker(#{manual_metadata => true, mechanism => Mechanism}, fun(Port) ->
      {ok, Pid} = connect(Port, Sasl),
      try
        Initial = [metadata_request(), metadata_request()],
        lists:foreach(fun(Req) -> ok = kpro:send(Pid, Req) end, Initial),
        InitialReplies = [await_metadata_request() || _ <- Initial],
        {Queued, QueuedReplies} = reauthenticate_with_backlog(Pid, Initial, InitialReplies),
        %% Normal sends must also pipeline while the flushed requests are in flight.
        New = metadata_request(),
        ok = kpro:send(Pid, New),
        NewReply = await_metadata_request(),
        {Last, LastReplies} = reauthenticate_with_backlog(
            Pid, Queued ++ [New], QueuedReplies ++ [NewReply]),
        lists:foreach(fun reply_metadata/1, LastReplies),
        lists:foreach(fun(Req) -> await_metadata_response(Pid, Req) end, Last)
      after
        kpro_connection:stop(Pid)
      end
    end).

reauthenticate_with_backlog(Pid, InFlight, Replies) ->
  flush_events(),
  %% Trigger the timer message directly so queuing does not depend on elapsed time.
  Pid ! sasl_authenticate,
  Queued = [metadata_request(), metadata_request()],
  lists:foreach(fun(Req) -> ok = kpro:send(Pid, Req) end, Queued),
  %% This call is ordered after the timer message and the queued sends.
  ?assertMatch({ok, _}, kpro_connection:get_endpoint(Pid)),
  lists:foreach(fun reply_metadata/1, Replies),
  lists:foreach(fun(Req) -> await_metadata_response(Pid, Req) end, InFlight),
  receive {request, sasl_handshake, 1} -> ok
  after 1000 -> ct:fail(no_reauthentication) end,
  %% Receive both requests before replying to either one.
  {Queued, [await_metadata_request() || _ <- Queued]}.

metadata_request() -> kpro_req_lib:make(metadata, 0, [{topics, []}]).

await_metadata_request() ->
  receive {metadata_request, Sock, Corr} -> {Sock, Corr}
  after 1000 -> ct:fail(metadata_not_pipelined) end.

reply_metadata({Sock, Corr}) ->
  ok = gen_tcp:send(Sock, <<Corr:32, 0:32, 0:32>>).

await_metadata_response(Pid, #kpro_req{ref = Ref}) ->
  receive {msg, Pid, #kpro_rsp{ref = Ref, api = metadata}} -> ok
  after 1000 -> ct:fail(metadata_response_lost) end.

plain() -> {plain, <<"test-user">>, <<"test-password">>}.
connect(Port, Sasl) ->
  kpro_connection:start("127.0.0.1", Port,
      #{sasl => Sasl, connect_timeout => 400, client_id => <<"test-client">>}).
success(Options) ->
  with_broker(Options, fun(Port) ->
      Mechanism = maps:get(mechanism, Options, plain),
      {ok, Pid} = connect(Port, {Mechanism, <<"test-user">>, <<"test-password">>}),
      Req = kpro_req_lib:make(metadata, 0, [{topics, []}]),
      ?assertMatch({ok, #kpro_rsp{}}, kpro:request_sync(Pid, Req, 1000)),
      Events = flush_events(),
      HV = expected_handshake(Options),
      ?assert(lists:member({request, sasl_handshake, HV}, Events)),
      AVs = [V || {request, sasl_authenticate, V} <- Events],
      case HV of
        0 -> ?assertEqual([], AVs);
        _ -> ?assertEqual([expected_authenticate(Options)], lists:usort(AVs))
      end,
      timer:sleep(120),
      ?assertEqual([], [E || {request, sasl_handshake, _} = E <- flush_events()]),
      ok = kpro_connection:stop(Pid)
    end).
failure(Options) ->
  with_broker(Options, fun(Port) ->
      Mechanism = maps:get(mechanism, Options, plain),
      ?assertMatch({error, _}, connect(Port, {Mechanism, <<"test-user">>, <<"test-password">>}))
    end).
advertised_handshake(Options) ->
  case maps:get(handshake, Options, {0, 1}) of missing -> 0; {_, Max} -> Max end.
expected_handshake(Options) -> expected_version(handshake, Options).
expected_authenticate(Options) -> expected_version(authenticate, Options).
expected_version(Key, Options) ->
  case maps:get(Key, Options, {0, 1}) of missing -> 0; {_, Max} -> min(1, Max) end.
flush_events() ->
  receive {request, _, _} = E -> [E | flush_events()];
          {response, _} = E -> [E | flush_events()]
  after 0 -> [] end.

with_broker(Options, Fun) ->
  {ok, Listener} = gen_tcp:listen(0, [binary, {packet, 4}, {active, false}, {ip, {127,0,0,1}}]),
  {ok, Port} = inet:port(Listener),
  Owner = self(),
  Broker = spawn_link(fun() -> accept_loop(Listener, Owner, Options) end),
  try Fun(Port)
  after gen_tcp:close(Listener), exit(Broker, shutdown) end.
%% Accept the next connection when one is closed, e.g. to retry ApiVersions.
accept_loop(Listener, Owner, Options) ->
  case gen_tcp:accept(Listener) of
    {ok, Sock} ->
      loop(Sock, Owner, Options),
      accept_loop(Listener, Owner, Options);
    {error, _} ->
      ok
  end.
loop(Sock, Owner, Options) ->
  case gen_tcp:recv(Sock, 0, 3000) of
    {ok, <<Key:16, Vsn:16, Corr0:32, Len:16, _Client:Len/binary, Body/binary>>} ->
      API = kpro_schema:api_key(Key),
      Owner ! {request, API, Vsn},
      Corr = Corr0 + maps:get(correlation_offset, Options, 0),
      NewOptions = respond(API, Vsn, Corr, Body, Sock, Owner, Options),
      loop(Sock, Owner, NewOptions);
    {error, _} -> gen_tcp:close(Sock)
  end.
respond(api_versions, 0, _Corr, _, Sock, _, #{close_api_versions := true} = Options) ->
  ok = gen_tcp:close(Sock), Options;
respond(api_versions, 3, _Corr, _, Sock, _, #{close_v3 := true} = Options) ->
  ok = gen_tcp:close(Sock), Options;
%% Closing with a zero linger timeout sends a TCP reset, as proxies often do.
respond(api_versions, 3, _Corr, _, Sock, _, #{reset_v3 := true} = Options) ->
  ok = inet:setopts(Sock, [{linger, {true, 0}}]),
  ok = gen_tcp:close(Sock), Options;
%% Without `api_versions_v3', answer like a broker that does not support
%% ApiVersions v3: unsupported_version, with a v0 body.
respond(api_versions, 3, Corr, Body, Sock, Owner, #{api_versions_v3 := true} = Options) ->
  <<0, NameLen, Name:(NameLen - 1)/binary,
    VsnLen, Vsn:(VsnLen - 1)/binary, 0>> = Body,
  Owner ! {client_software, Name, Vsn},
  Entries = [<<Key:16, Min:16, Max:16, 0>> || {Key, {Min, Max}} <- sasl_versions(Options)],
  EC = maps:get(versions_v3_error, Options, 0),
  %% The ApiVersions response header has no tagged fields, even in v3.
  ok = gen_tcp:send(Sock, iolist_to_binary([<<Corr:32, EC:16, (length(Entries) + 1)>>,
                                            Entries, <<0:32, 0>>])),
  Options;
respond(api_versions, 3, Corr, _, Sock, _, Options) ->
  ok = gen_tcp:send(Sock, <<Corr:32, 35:16, 1:32, 18:16, 0:16, 2:16>>), Options;
respond(api_versions, 0, Corr, _, Sock, _, Options) ->
  Entries = [<<Key:16, Min:16, Max:16>> || {Key, {Min, Max}} <- sasl_versions(Options)],
  Versions = iolist_to_binary(Entries),
  Default = <<0:16, (length(Entries)):32, Versions/binary>>,
  Body = maps:get(versions_body, Options, Default),
  Tail = maps:get(tail, Options, <<>>),
  ok = gen_tcp:send(Sock, <<Corr:32, Body/binary, Tail/binary>>), Options;
%% The second handshake is the reauthentication.
respond(sasl_handshake, _Vsn, _Corr, _, Sock, _,
        #{close_reauthentication := true, handshakes := 1} = Options) ->
  ok = gen_tcp:close(Sock), Options;
respond(sasl_handshake, Vsn, Corr, _, Sock, _, Options0) ->
  Options = Options0#{handshakes => maps:get(handshakes, Options0, 0) + 1},
  Mechanism = case maps:get(mechanism, Options, plain) of
      plain -> <<"PLAIN">>; scram_sha_256 -> <<"SCRAM-SHA-256">>; scram_sha_512 -> <<"SCRAM-SHA-512">> end,
  EC = maps:get(handshake_error, Options, 0),
  ok = gen_tcp:send(Sock, <<Corr:32, EC:16, 1:32, (byte_size(Mechanism)):16, Mechanism/binary>>),
  case Vsn of
    0 -> raw_auth(Sock, Options);
    _ -> ok
  end,
  maps:remove(scram_signature, Options);
respond(sasl_authenticate, Vsn, Corr, <<Len:32, Token:Len/binary>>, Sock, _, Options) ->
  ?assertEqual(expected_authenticate(Options), Vsn),
  {Reply, NewOptions} = auth_token(Token, Options),
  EC = maps:get(error, Options, 0),
  Lifetime = maps:get(lifetime, Options, 0),
  Body = <<Corr:32, EC:16, -1:16/signed, (byte_size(Reply)):32, Reply/binary>>,
  Packet = case Vsn of 0 -> Body; 1 -> <<Body/binary, Lifetime:64>> end,
  case maps:get(failure, Options, none) of
    closed -> gen_tcp:close(Sock);
    timeout -> receive after 1000 -> ok end;
    none -> ok = gen_tcp:send(Sock, Packet)
  end, NewOptions;
respond(metadata, 0, Corr, _, Sock, Owner, #{manual_metadata := true} = Options) ->
  Owner ! {metadata_request, Sock, Corr},
  Options;
respond(metadata, 0, Corr, _, Sock, Owner, Options) ->
  timer:sleep(maps:get(metadata_delay, Options, 0)),
  ok = gen_tcp:send(Sock, <<Corr:32, 0:32, 0:32>>),
  Owner ! {response, metadata}, Options.

sasl_versions(Options) ->
  [{17, maps:get(handshake, Options, {0,1})}, {36, maps:get(authenticate, Options, {0,1})}].

raw_auth(Sock, Options) ->
  {ok, Token} = gen_tcp:recv(Sock, 0, 1000),
  {Reply0, NewOptions} = auth_token(Token, Options),
  Reply = maps:get(raw_token, Options, Reply0),
  case maps:get(raw_close, Options, false) of
    true -> gen_tcp:close(Sock);
    false ->
      ok = gen_tcp:send(Sock, Reply),
      case maps:is_key(scram_signature, NewOptions) andalso
           not maps:is_key(scram_signature, Options) of
        true -> raw_auth(Sock, NewOptions);
        false -> ok
      end
  end.

auth_token(Token, #{mechanism := Mechanism} = Options) when Mechanism =/= plain ->
  case maps:find(scram_signature, Options) of
    {ok, Signature} ->
      ?assertMatch(<<"c=biws,r=", _/binary>>, Token),
      {<<"v=", Signature/binary>>, Options};
    error ->
      <<"n,,", Bare/binary>> = Token,
      [_, <<"r=", Nonce/binary>>] = binary:split(Bare, <<",">>),
      ServerNonce = <<Nonce/binary, "server">>,
      First = <<"r=", ServerNonce/binary, ",s=c2FsdA==,i=4096">>,
      Final = <<"c=biws,r=", ServerNonce/binary>>,
      Message = <<Bare/binary, ",", First/binary, ",", Final/binary>>,
      Sha = case Mechanism of scram_sha_256 -> sha256; scram_sha_512 -> sha512 end,
      Size = byte_size(crypto:hash(Sha, <<>>)),
      Salted = crypto:pbkdf2_hmac(Sha, <<"test-password">>, <<"salt">>, 4096, Size),
      Key = crypto:mac(hmac, Sha, Salted, <<"Server Key">>),
      Signature = case maps:get(bad_signature, Options, false) of
          true -> base64:encode(<<0:256>>);
          false -> base64:encode(crypto:mac(hmac, Sha, Key, Message)) end,
      {First, Options#{scram_signature => Signature}}
  end;
auth_token(<<0, "test-user", 0, "test-password">>, Options) ->
  {maps:get(token, Options, <<>>), Options}.
