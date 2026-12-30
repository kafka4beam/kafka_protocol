# 4.4.1
  - SCRAM authentication now escapes `,` in the user name as `=2C` and `=` as `=3D`,
    as RFC 5802 requires and the Java client does.
    Before, a user whose name contains `,` or `=` failed to authenticate.

# 4.4.0
  - Send the client software name and version in `ApiVersions` v3 (KIP-511),
    so that brokers can report them, e.g. in the `connections` metric.
    They default to `erlang-kafka-protocol` and the version of the `kafka_protocol` application
    (with `+`, `_` and other characters Kafka does not accept replaced with `-`),
    and can be set with the new connection config `client_software_name` and `client_software_version`.
    A broker that does not support v3 replies with `unsupported_version` or closes the connection,
    then the query is retried with v0 (on a new connection if it was closed or reset).
    A timeout or a v3 reply that does not decode is not retried.
  - `query_api_versions` can also be an `ApiVersions` version number from 0 to 3:
    only that version is sent, and any error fails the connection.
  - Decode `ApiVersions` v3 responses, whose header has no tagged fields,
    and decode an `unsupported_version` reply to any `ApiVersions` version with the v0 schema.

# 4.3.12
  - Connection setup errors now report `{Reason, Stage}` instead of
    `{Reason, Stacktrace}`. The stage is the failed Kafka API name or
    `connect` for other setup errors. For example, a version probe timeout
    returns `{error, {timeout, api_versions}}` without the request record.

# 4.3.11
  - Exit with `{shutdown, {sasl_reauthentication_failed, {API, closed}}}` instead of crashing
    when the broker closes the socket during SASL reauthentication.

# 4.3.10
  - Pass SSL option `{server_name_indication, none}` or `{server_name_indication, disable}`
    to `ssl` as `{server_name_indication, disable}`, so no SNI is sent.
    Before, `disable` was sent as the SNI host name `"disable"`,
    and `none` removed the option.
    With `disable`, `ssl` also skips the host name check of the broker certificate,
    so `none` with `{verify, verify_peer}` no longer checks the certificate
    against the broker's IP address.

# 4.3.9
  - Support `offset_fetch` API versions up to 6 (previously capped at 2).
    Responses include the committed leader epoch from version 5.
  - Add `kpro:discover_partition_leader_with_epoch/4` and
    `kpro:connect_partition_leader_with_epoch/4,5` to return the leader epoch with
    the discovered endpoint or connection. Return `-1` when the broker does not report it.
  - Include `leader_epoch` in decoded magic v2 batch metadata and in the `fetch_opts()` type.
  - Allow `ok_pipe` callbacks to receive the remaining timeout.
    Broker discovery passes the remaining budget to metadata and coordinator requests.
  - Update the BNF generator's Kafka client dependency and Gradle configuration,
    and write generated output to a fixed file.

# 4.3.8
  - Restore concurrent in-flight requests after SASL reauthentication.
    Busy connections no longer wait for each queued response before sending the next request.
  - Accept trailing fields in ApiVersions v0 responses.
  - Negotiate the built-in SASL Authenticate version and use the reported session lifetime for reauthentication.
  - Accept a final PLAIN token after a successful Kafka-framed authentication response,
    including calls through the existing `kpro_sasl:auth/7` interface.
  - Bound reauthentication timer delays for both built-in mechanisms and custom callbacks.

# 4.3.7
  - Support IPv6 broker addresses.
    An IPv6 address host, e.g. `"fd00::5"` from bootstrap config or broker metadata, is connected over IPv6.
    Previously the connection failed with `nxdomain`.
    A hostname is connected over IPv4 first, then over IPv6 if IPv4 fails.
    Add `inet` or `inet6` to `extra_sock_opts` to use one family only.
  - `kpro:parse_endpoints/1,2` accept `[ipv6]:port`, `[ipv6]` and bare IPv6 addresses.

# 4.3.6
  - Change dependency crc32cer from `"1.1.3"` to `"~> 1.1.4"`.
    `crc32cer-1.1.4` fixed compilation with `PIC`.

# 4.3.5
  - Support `offset_commit` API versions up to 8 (previously capped at 2).
    Newer versions allow committing offsets with `group_instance_id` for static group membership.

# 4.3.4
  - Fix connection losing queued requests when scheduled SASL re-authentication is triggered.
    If a new re-authentication is triggered while the connection is still processing requests
    left over from the previous re-authentication, the pending requests may get lost.
    As a result, a sync produce call may time out.
    Bug existed since 4.1.7.

# 4.3.3
  - Pin crc32cer 1.1.3 for downloading c source code from hex.pm (no build time git clone).

# 4.3.2
  - Pin crc32cer 1.1.2 for aarch64 link fix.

# 4.3.1
  - Fix a connection pid leak when init failed.
    The owner process maybe get an expected 'EXIT' message after `{error, _}` was returned from `kpro_connection:start`.

# 4.3.0
  - Allow process alias as request reference.
    Previously `kpro_req_lib:produce/5` creates a reference for the caller,
    now new API `kpro_req_lib:produce/6` can be used with pre-made reference.
    If the reference is passed as `{alias, Ref}`, the Kafka response is sent to the alias, but not the `kpro:send` caller.

# 4.2.9
  - Improve message encoding performance.
  - Allow `{magic_v2, Size, IoList}` as batch input for `produce` request.
  - Refactor SCRAM nonce for client first message to pick from char-set `a-zA-Z0-9`.

# 4.2.8
  - Upgrade crc32cer from 1.0.4 to 1.0.4 for link error.

# 4.2.7
  - Upgrade crc32cer from 1.0.2 to 1.0.3 for better build speed.
    The new version avoids clone some unnecessary submodules.

# 4.2.6
   - Fix API version ranges. Test against Kafka 4.0.0

# 4.2.5
   - Upgrade to crc32cer-1.0.2 for cmake 4.x.
     There was a typo in app.src in crc32cer-1.0.1.

# 4.2.4
   - Upgrade to crc32cer-1.0.1 for better performance (on arm, 4.2.3 improved on x86).
     Now crc32c is calculated on dirty scheduler.
   - Another prerformance improvment (not verified though) is to create batch binary when encoding message,
     so crc32c nif code can directly inspect binary data (instead of iolist), also smaller term to send as Erlang message.

# 4.2.3
   - Upgrade to crc32cer-0.1.12 for better performance (on x86).

# 4.2.2 (merge 2.3.6.6)
   - Avoid crash logs when connection has to shutdown.

# 4.2.1
  - Allow `iodata()` for `zstd` compression (previously only `binary()`).

# 4.2.0
  - Add support for `zstd` compression codec.

# 4.1.10
  - Resolve timeout value for discover and connect
    - partition leader
    - consumer group coordinator
    - cluster controller
    Choose the greater value of connect timeout and request timeout.

# 4.1.9
  - Upgrade crc32cer to 0.1.11 for build issue fix on OTP 27.

# 4.1.8
  - Avoid generating crash-report when failed to write socket [PR#124](https://github.com/kafka4beam/kafka_protocol/pull/124)

# 4.1.7
  - Automatically re-authenticate before session lifetime expires if SASL
    authentication module returns `{ok, ServerResponse}` and ServerResponse
    contains a non-zero `session_timeout_ms`.
    [PR#122](https://github.com/kafka4beam/kafka_protocol/pull/122)

# 4.1.6
  - Fix docs. [PR#120](https://github.com/kafka4beam/kafka_protocol/pull/120)

# 4.1.5
  - Avoid raising `badmatch` exception when parsing SASL file which may lead to password leaking in crash logs.

# 4.1.4
  - Ignore space in comma-separated hosts string.
  - Add more detailed information when server returned API version range is not supported.

# 4.1.3
  - Bump snappyer dependency from 1.2.8 to 1.2.9 (supports GCC 13).
  - Fix scram auth client final message.

# 4.1.2
  - Allow passwords passed down to `kpro_connection` to be multiply
    nested functions, instead of considering at most a single layer.

# 4.1.1
   - Ported changes from EMQX's fork (based on 2.3.6) back to master branch
     - Included an pushback twards 'no_ack' callers. https://github.com/emqx/kafka_protocol/pull/1
   - Avoid crashing on decoding unknown error codes
   - Improve SNI (server_name_indication) config.
     - Prior to this change, SNI is auto-added only when SSL option
       'verify' is set to 'verify_peer'.
       This retriction is unnecessary, because SNI is a part of
       client-hello in the handshake, it does not have anything to do
       with server certificate (and hostname) verification.
     - The connection config is shared between bootstrap connection
       and partition leader connection.
       Using a static SNI may work for bootstrap connections but
       may then fail for partition leaders if they happen to be
       different hosts (which is always the case in confluent cloud).
       To fix it, we now allow users to use two special values for SNI:
       - auto: use the exact connecting host name (FQDN or IP)
       - none: do not use anything at all.
# 4.1.0
   - Added pass SASL version to kpro_auth_backend behaviour modules
   - The application ˋstartˋ method must return the `pid` of the top supervisor
# 4.0.3
   - Fix type spec for `hostname()` to include `inet:ip_address()`
# 4.0.2
   - Bug fix: empty bytes is encoded to `0`, but not `-1`
   - Respect `connect` API's timeout parameter as an overall timeout, rather not the timeout for each internal step
# 4.0.1
  - Swap test environment to match docker-compose setup from `brod`
  - Fix keys in delete_topics and tests to use the correct field names
# 4.0.0
  - Remove hard dependencies on snappyer and lz4b.
    See 'Compression Support' section in README for more details.
# 3.1.0
  - Experimental support for lz4 compression.
# 3.0.1
  - remove old rebar from app.src
# 3.0.0
  - API support for Kafka 2.4
    Non backward compatible changes in request/response struct field names.

    New Kafka APIs:
      - `offset_for_leader_epoch`
      - `elect_leaders`
      - `incremental_alter_configs`
      - `alter_partition_reassignments`
      - `list_partition_reassignments`
      - `offset_delete`

    New versions of old APIs:
      - `produce`: 6-8
      - `fetch`: 8-11
      - `list_offsets`: 3-5
      - `metadata`: 6-9
      - `offset_commit`: 4-8
      - `offset_fetch`: 4-6
      - `find_coordinator`: 2-3
      - `join_group`: 3-6
      - `heartbeat`: 2-4
      - `leave_group`: 2-4
      - `sync_group`: 2-4
      - `describe_groups`: 2-5
      - `list_groups`: 2-3
      - `api_versions`: 2-3
      - `create_topics`: 3-5
      - `delete_topics`: 2-4
      - `delete_records`: 1
      - `init_producer_id`: 1-2
      - `add_partitions_to_txn`: 1
      - `add_offsets_to_txn`: 1
      - `end_txn`: 1
      - `txn_offset_commit`: 1-2
      - `describe_acls`: 1
      - `create_acls`: 1
      - `delete_acls`: 1
      - `describe_configs`: 2
      - `alter_configs`: 1
      - `alter_replica_log_dirs`: 1
      - `describe_log_dirs`: 1
      - `sasl_authenticate`: 1
      - `create_partitions`: 1
      - `create_delegation_token`: 1-2
      - `renew_delegation_token`: 1
      - `expire_delegation_token`: 1
      - `describe_delegation_token`: 1
      - `delete_groups`: 1-2

    Changed Fields:
      - `fetch`:
        - `epoch` -> `session_epoch`
        - `topics[]`:
          - `partitions[]`:
            - `max_bytes` -> `partition_max_bytes`
        - `forgetten_topics_data` -> `forgotten_topics_data[]`:
          - `partitions[]`:
            - `max_bytes` -> `partition_max_bytes`
      - `metadata`:
        - `topics[]`:
          - `string` -> `[{name,string}]`
      - `offset_commit`:
        - `retention_time` -> `retention_time_ms`
        - `topics[]`:
          - `topic` -> `name`
          - `partitions[]`:
            - `partition` -> `partition_index`
            - `offset` -> `committed_offset`
            - `metadata` -> `committed_metadata`
      - `offset_fetch`:
        - `topics[]`:
          - `topic` -> `name`
          - `partitions` -> `partition_indexes[]`:
            - `[{partition,int32}]` -> `int32`
      - `find_coordinator`:
        - `coordinator_key` -> `key`
        - `coordinator_type` -> `key_type`
      - `join_group`:
        - `session_timeout` -> `session_timeout_ms`
        - `rebalance_timeout` -> `rebalance_timeout_ms`
        - `group_protocols` -> `protocols[]`:
          - `protocol_name` -> `name`
          - `protocol_metadata` -> `metadata`
      - `sync_group`:
        - `group_assignment` -> `assignments[]`:
          - `member_assignment` -> `assignment`
      - `describe_groups`:
        - `group_ids` -> `groups`
      - `create_topics`:
        - `create_topic_requests` -> `topics[]`:
          - `topic` -> `name`
          - `replica_assignment` -> `assignments[]`:
            - `partition` -> `partition_index`
            - `replicas` -> `broker_ids`
          - `config_entries` -> `configs[]`:
            - `config_name` -> `name`
            - `config_value` -> `value`
        - `timeout` -> `timeout_ms`
      - `delete_topics`:
        - `topics` -> `topic_names`
        - `timeout` -> `timeout_ms`
      - `txn_offset_commit`:
        - `topics[]`:
          - `topic` -> `name`
          - `partitions[]`:
            - `partition` -> `partition_index`
            - `offset` -> `committed_offset`
            - `metadata` -> `committed_metadata`
      - `sasl_authenticate`:
        - `sasl_auth_bytes` -> `auth_bytes`
      - `create_delegation_token`:
        - `renewers[]`:
          - `name` -> `principal_name`
        - `max_life_time` -> `max_lifetime_ms`
      - `renew_delegation_token`:
        - `renew_time_period` -> `renew_period_ms`
      - `expire_delegation_token`:
        - `expiry_time_period` -> `expiry_time_period_ms`
      - `describe_delegation_token`:
        - `owners[]`:
          - `name` -> `principal_name`
      - `delete_groups`:
        - `groups` -> `groups_names`

# 2.4.1
  - Upgrade snappyer (1.2.6) and crc32cer (0.1.8):
    no need to link erl_interface for nif build
    erl_interface has been deprecated in otp 22 and will be deleted in 23

# 2.4.0
  - Add Describe and Alter Configs APIs, part of KIP-133

# 2.3.6
  - Upgrade snappyer and crc32cer to fix build in windows

# 2.3.5
  - Improve produce request encoding performance by 35%

# 2.3.4
  - Insert sni only when missing in ssl options
  - Ensure string() type sni in ssl options

# 2.3.3
  - consumer group message metadata V3

# 2.3.2
  - Made send_error Reason more informative

# 2.3.1
  - Use git tag as a source of truth for the application version

# 2.3.0
  - Honor LogAppendTime when decoding messages

# 2.2.9
  - Allo atom as hostname because `inet:hostname() :: atom() | string().`

# 2.2.8
  - Discard replica_not_available (ReplicaNotAvailable) in partition metadata

# 2.2.7
  - Improve varint encoding performance

# 2.2.6
  - Change kpro_lib:data_size/1 to iolist_size nif

# 2.2.5
  - Add `{server_name_indication, Host}` when `{verify, verify_peer}` is
    used. This is necessary for OTP >= 20.x.

# 2.2.4
  - Fix type specs (PR #48, by Piotr Bober)

# 2.2.3
  - Gotten rid of OS native timestamps

# 2.2.2
  - Moved make_ref to function impl from record definition

# 2.2.0
  - Add truly async send API `kpro:send/2`

# 2.1.2
  - Bump crc32cer to 0.1.3 to support alpine/busybox build

# 2.1.1
  - Pull docker image (instead of build locally) for tests
  - Update snappyer and crc32cer to support configurable nif so file lookup location

# 2.1.0
  - Simplify batch input. Batch magic version is derived from produce API version.
    no longer depends on batch input format to determine magic version.

# 2.0.1
  - Bump `crc32cer` to from `0.1.0` to `0.1.1` to fix build issue in OSX

# 2.0.0
  - Supported kafka 1.1 protocol
  - API keys are generated from bnf
  - Error codes are generated from a eterm.
  - Schema getters changed from `get(API_request, Vsn)` to `req(API, Vsn)`,
    and `get(API_response, Vsn)` to `rsp(API, Vsn)`.
  - `kpro:struct()` is now a `map()`, but `list()` is still supported as encoder input
  - Added socket implementation `kpro_connection.erl` (a copy of `brod_sock.erl`).
  - Basic connection management APIs:
      * connect to any node in a give cluster
      * discover and connect partition-leader
      * discover and connect group-coordinator
      * discover and connect transactional-coordinator
      * discover and connect cluster-controller
  - Transactional RPC primitives `kpro:txn_xxx`
  - Changed socket option from `{packet, raw}` to `{packet, 4}`
  - Add sasl-scram support

# 1.1.2
  - Fix compressed message wrapper timestamp handling, use the max ts in compressed batch
  - Fix wrapper message offset (always set to 0) to work with kafka 0.11
  - Fix snappy decompression, version 1 record (MagicByte=1) may not have java snappy packing

# 1.1.1
  - Fix relative offset encoding/decoding in compressed batches

# 1.1.0
  - Bug Fixes:
      * Adding missing error code and add api-key interpretation
  - New Features
      * Support message timestamp in message-set encoding input `{Ts, Key, Value}`

# 1.0.1 Added more type exports

# 0.9 -> 1.0 incompatible changes
  - changed from erlang.mk to rebar/rebar3
  - encode inputs from records to proplists
  - decode outputs from records to proplists
  - `kpro:fetch_request`, `kpro:offsets_request` APIs have args list changed
  - Maximum correlation ID changed to (1 bsl 24 - 1)
