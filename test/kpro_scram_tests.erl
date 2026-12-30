%%%   Copyright (c) 2026, Kafka4beam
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
-module(kpro_scram_tests).

-include_lib("eunit/include/eunit.hrl").

%% A ',' in the user name is sent as '=2C' and a '=' as '=3D' (RFC 5802, section 5.1).
username_escape_test_() ->
  Cases = [ {<<"alice">>, <<"alice">>}
          , {<<"a,b">>, <<"a=2Cb">>}
          , {<<"a=b">>, <<"a=3Db">>}
          , {<<"a=2Cb">>, <<"a=3D2Cb">>}
          , {<<"=,=">>, <<"=3D=2C=3D">>}
          , {"a,b", <<"a=2Cb">>}
          ],
  [?_assertEqual(Expected, sent_username(User)) || {User, Expected} <- Cases].

%% A full exchange for a user name with ',' and '='.
%% The server side follows RFC 5802, section 3, and decodes the name as Kafka does.
exchange_test_() ->
  [{atom_to_list(Sha), fun() -> exchange(Sha) end} || Sha <- [sha256, sha512]].

exchange(Sha) ->
  User = <<"a,b=c">>,
  Pass = <<"secret">>,
  Salt = <<"salt">>,
  Iterations = 4096,
  Scram0 = kpro_scram:init(Sha, User, Pass),
  <<"n,,", ClientFirstBare/binary>> = kpro_scram:first(Scram0),
  [<<"n=", SaslName/binary>>, <<"r=", ClientNonce/binary>>] =
    binary:split(ClientFirstBare, <<",">>, [global]),
  ?assertEqual(User, decode_saslname(SaslName)),
  ServerNonce = <<ClientNonce/binary, "server">>,
  ServerFirst = iolist_to_binary(["r=", ServerNonce, ",s=", base64:encode(Salt),
                                  ",i=", integer_to_list(Iterations)]),
  Scram1 = kpro_scram:parse(Scram0, ServerFirst),
  ClientFinal = kpro_scram:final(Scram1),
  [ClientFinalNoProof, ProofB64] = binary:split(ClientFinal, <<",p=">>),
  ?assertEqual(<<"c=biws,r=", ServerNonce/binary>>, ClientFinalNoProof),
  AuthMsg = iolist_to_binary([ClientFirstBare, ",", ServerFirst, ",", ClientFinalNoProof]),
  Size = byte_size(crypto:hash(Sha, <<>>)),
  SaltedPassword = crypto:pbkdf2_hmac(Sha, Pass, Salt, Iterations, Size),
  ClientKey = crypto:mac(hmac, Sha, SaltedPassword, <<"Client Key">>),
  StoredKey = crypto:hash(Sha, ClientKey),
  ClientSignature = crypto:mac(hmac, Sha, StoredKey, AuthMsg),
  ?assertEqual(StoredKey,
               crypto:hash(Sha, crypto:exor(base64:decode(ProofB64), ClientSignature))),
  ServerKey = crypto:mac(hmac, Sha, SaltedPassword, <<"Server Key">>),
  ServerSignature = crypto:mac(hmac, Sha, ServerKey, AuthMsg),
  ?assertEqual(ok, kpro_scram:validate(Scram1, <<"v=", (base64:encode(ServerSignature))/binary>>)).

sent_username(User) ->
  <<"n,,n=", Rest/binary>> = kpro_scram:first(kpro_scram:init(sha256, User, <<"pass">>)),
  [Name, <<"r=", _/binary>>] = binary:split(Rest, <<",">>),
  Name.

%% As org.apache.kafka.common.security.scram.internals.ScramFormatter:username/1.
decode_saslname(SaslName) ->
  Name = binary:replace(SaslName, <<"=2C">>, <<",">>, [global]),
  nomatch = binary:match(binary:replace(Name, <<"=3D">>, <<>>, [global]), <<"=">>),
  binary:replace(Name, <<"=3D">>, <<"=">>, [global]).
