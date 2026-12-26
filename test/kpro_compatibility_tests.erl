-module(kpro_compatibility_tests).
-include_lib("eunit/include/eunit.hrl").
-include("kpro.hrl").

api_versions_v0_tail_test_() ->
  [?_assertMatch(#kpro_rsp{msg = #{error_code := no_error, api_keys := []}},
      kpro_rsp_lib:decode(api_versions, 0, <<0:16, 0:32, Tail/binary>>, false))
   || Tail <- [<<>>, <<0:32>>, <<1, 2, 3>>, <<255:64>>]].

strict_responses_test_() ->
  [?_assertException(error, _, kpro_rsp_lib:decode(API, Vsn, Body, false))
   || {API, Vsn, Body} <- [{api_versions, 0, <<0:16, 1:32, 17:16, 0:16>>},
                           {api_versions, 0, <<0:16, -2:32/signed>>},
                           {api_versions, 1, <<0:16, 0:32, 0:32, 1>>},
                           {sasl_handshake, 1, <<0:16, 0:32, 1>>}]].

%% The ApiVersions response header has no tagged fields, even in v3.
api_versions_v3_test() ->
  Body = <<0:16, 2, 18:16, 0:16, 3:16, 0, 0:32, 0>>,
  ?assertMatch(#kpro_rsp{vsn = 3, msg = #{error_code := no_error, throttle_time_ms := 0,
                                          api_keys := [#{api_key := api_versions,
                                                         min_version := 0,
                                                         max_version := 3}]}},
               kpro_rsp_lib:decode(api_versions, 3, Body, false)).

%% A broker that does not support the requested version answers with a v0 body.
api_versions_unsupported_test_() ->
  Body = <<35:16, 1:32, 18:16, 0:16, 2:16>>,
  [?_assertMatch(#kpro_rsp{vsn = Vsn, msg = #{error_code := unsupported_version,
                                              api_keys := [#{max_version := 2}]}},
                 kpro_rsp_lib:decode(api_versions, Vsn, Body, false))
   || Vsn <- [1, 2, 3]].
