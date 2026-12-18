%%%   Copyright (c) 2018-2021, Klarna Bank AB (publ)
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
-module(kpro_lib_tests).
-include_lib("eunit/include/eunit.hrl").
-include("kpro.hrl").

with_timeout_test_() ->
  [ {"ok", ?_assertEqual(ok, kpro_lib:with_timeout(fun() -> ok end, 100))}
  , {"throw",
     ?_assertException(throw, test,
                       kpro_lib:with_timeout(fun() -> throw(test) end, 100))}
  , {"error",
     ?_assertException(error, test,
                       kpro_lib:with_timeout(fun() -> error(test) end, 100))}
  , {"exit",
     ?_assertException(exit, test,
                       kpro_lib:with_timeout(fun() -> exit(test) end, 100))}
  , {"links",
     fun() ->
         Pid = spawn(fun() -> receive _ -> ok end end),
         Result = kpro_lib:with_timeout(fun() -> link(Pid) end, 100),
         ?assertEqual(true, Result),
         {links, Links} = process_info(self(), links),
         ?assert(lists:member(Pid, Links))
     end}
  , {"timeout",
     fun() ->
         Parent = self(),
         Result = kpro_lib:with_timeout(
                    fun() ->
                        Parent ! {agent, self()},
                        receive Msg -> exit({unexpected, Msg}) end
                    end, 10),
         Agent = receive {agent, Pid} -> Pid end,
         ?assertEqual({error, timeout}, Result),
         ?assertNot(is_process_alive(Agent))
     end
    }
  ].

ok_pipe_legacy_callbacks_test() ->
  Steps = [ fun() -> ok end
          , fun() -> {ok, 1} end
          , fun(1) -> {ok, 2} end
          , fun(2) -> ok end
          , fun() -> {ok, done} end
          ],
  ?assertEqual({ok, done}, kpro_lib:ok_pipe(Steps, 5000)).

ok_pipe_remaining_timeout_test() ->
  Steps = [ fun(Timeout) ->
                ?assert(is_integer(Timeout) andalso Timeout >= 0),
                ?assert(Timeout =< 5000),
                {ok, Timeout}
            end
          , fun(PreviousTimeout, Timeout) ->
                ?assert(Timeout =< PreviousTimeout),
                Ref = make_ref(),
                _ = erlang:send_after(20, self(), Ref),
                receive Ref -> ok end,
                {ok, Timeout}
            end
          , fun(PreviousTimeout, Timeout) ->
                ?assert(Timeout >= 0),
                ?assert(Timeout =< PreviousTimeout - 20),
                ok
            end
          , fun(Timeout) ->
                ?assert(is_integer(Timeout) andalso Timeout >= 0),
                {ok, done}
            end
          ],
  ?assertEqual({ok, done}, kpro_lib:ok_pipe(Steps, 5000)).

ok_pipe_infinity_test() ->
  Steps = [ fun(infinity) -> {ok, value} end
          , fun(value, infinity) -> ok end
          , fun(infinity) -> {ok, done} end
          ],
  ?assertEqual({ok, done}, kpro_lib:ok_pipe(Steps)).

ok_pipe_error_test_() ->
  Never = fun(_) -> error(unexpected_step) end,
  [ ?_assertEqual({error, stopped},
                  kpro_lib:ok_pipe([fun(_) -> {error, stopped} end, Never], 5000))
  , ?_assertEqual({error, stopped},
                  kpro_lib:ok_pipe([fun() -> {ok, value} end,
                                    fun(value, _) -> {error, stopped} end,
                                    Never], 5000))
  ].

ok_pipe_bad_arity_test_() ->
  [ ?_assertException(error, {badmatch, false}, kpro_lib:ok_pipe(Steps, 5000))
    || Steps <- [[fun(_, _) -> ok end],
                 [fun() -> ok end, fun(_, _) -> ok end],
                 [fun() -> {ok, value} end, fun() -> ok end],
                 [not_a_function]]
  ].

ok_pipe_total_timeout_test() ->
  Parent = self(),
  Ref = make_ref(),
  Steps = [ fun(_) ->
                Parent ! {Ref, self()},
                receive never -> ok end
            end
          ],
  ?assertEqual({error, timeout}, kpro_lib:ok_pipe(Steps, 20)),
  receive
    {Ref, Worker} -> ?assertNot(is_process_alive(Worker))
  after 5000 ->
    error(worker_not_started)
  end.

parse_endpoints_test_() ->
  [ {"empty", ?_assertEqual([], parse(""))}
  , {"single", ?_assertEqual([{"127.0.0.1", 1234}], parse("127.0.0.1:1234"))}
  , {"comma", ?_assertEqual([{"h1", 1234}, {"h2", 1235}], parse("h1:1234, h2:1235"))}
  , {"space", ?_assertEqual([{"host1", 1234}, {"host2", 1235}], parse("host1:1234 host2:1235"))}
  , {"plain", ?_assertEqual([{"127.0.0.1", 1234}], parse(plaintext, "plaintext://127.0.0.1:1234"))}
  , {"ssl", ?_assertEqual([{"127.0.0.1", 1234}], parse(ssl, "SSL://127.0.0.1:1234"))}
  , {"sasl_ssl", ?_assertEqual([{"host", 1234}], parse(sasl_ssl, "SASL_ssl://host:1234\n"))}
  , {"sasl_plaintext", ?_assertEqual([{"h", 1234}], parse(sasl_plaintext, "sasl_plaintext://h:1234, "))}
  , {"default port", ?_assertEqual([{"host", 9092}], parse("host"))}
  , {"ipv6 brackets", ?_assertEqual([{"::1", 1234}], parse("[::1]:1234"))}
  , {"ipv6 brackets default port", ?_assertEqual([{"fd00::5", 9092}], parse("[fd00::5]"))}
  , {"ipv6 bare", ?_assertEqual([{"fd00::5", 9092}], parse("fd00::5"))}
  , {"ipv6 bare loopback", ?_assertEqual([{"::1", 9092}], parse("::1"))}
  , {"ipv6 bare ipv4-mapped", ?_assertEqual([{"::ffff:10.0.0.1", 9092}], parse("::ffff:10.0.0.1"))}
  , {"ipv6 ssl", ?_assertEqual([{"fd00::5", 1234}], parse(ssl, "SSL://[FD00::5]:1234"))}
  , {"ipv6 mixed", ?_assertEqual([{"::1", 1234}, {"fd00::5", 9092}, {"h1", 1235}],
                                 parse("[::1]:1234,fd00::5 h1:1235"))}
  ].

parse(Endpoints) ->
  kpro_lib:parse_endpoints(undefined, Endpoints).

parse(Proto, Endpoints) ->
  kpro_lib:parse_endpoints(Proto, Endpoints).

send_and_recv_closed_socket_test() ->
  {ok, LSock} = gen_tcp:listen(0, [binary, {packet, 4}, {active, false}, {ip, {127, 0, 0, 1}}]),
  {ok, Port} = inet:port(LSock),
  {ok, ClientSock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {packet, 4}, {active, false}]),
  {ok, ServerSock} = gen_tcp:accept(LSock),
  Req = kpro_req_lib:make(api_versions, 0, []),
  ok = gen_tcp:shutdown(ClientSock, write),
  ?assertException(error, {api_versions, closed},
                   kpro_lib:send_and_recv(Req, ClientSock, gen_tcp, <<"c">>, 100)),
  ok = gen_tcp:close(ServerSock),
  ok = gen_tcp:close(ClientSock),
  ok = gen_tcp:close(LSock),
  ?assertException(error, {api_versions, einval},
                   kpro_lib:send_and_recv(Req, ClientSock, gen_tcp, <<"c">>, 100)).

%%%_* Emacs ====================================================================
%%% Local Variables:
%%% allout-layout: t
%%% erlang-indent-level: 2
%%% End:
