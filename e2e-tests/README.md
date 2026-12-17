# End-to-End Tests

This folder contains end-to-end tests for Yaci DevKit. The SDK compatibility tests build, sign and submit
transactions through Yaci Store's Blockfrost-compatible API using each SDK.

## Test Categories

1. **api-tests**: This folder contains HTTP API tests, primarily for admin endpoints and essential endpoints from Yaci Store.
2. **lucid-evo**: Compatibility tests for Lucid Evolution.
3. **meshjs**: Compatibility tests for MeshJs
4. **evolution-sdk**: Compatibility tests for Evolution SDK
5. **pycardano**: Compatibility tests for PyCardano
6. **cardano-client-lib**: Compatibility tests for cardano-client-lib (JBang scripts)

## Run all SDK tests

Requires `bun`, `python3`, `jbang`, Java 21 and `timeout` (GNU coreutils), plus a built CLI jar
(`cd applications/cli && ./gradlew clean build -x test`).

```shell
# Against a running DevKit (Yaci Store on 8080, admin API on 10000)
./run-sdk-tests.sh

# Update every SDK to its latest version, recreate the devnet and run
./run-sdk-tests.sh --update --restart

# Test a Yaci Store build (runs Store in java mode from this jar; recreates the devnet)
./run-sdk-tests.sh --store-jar /path/to/yaci-store-<version>.jar

# A subset, or a specific cardano-client-lib version
./run-sdk-tests.sh --only pycardano,cardano-client-lib --ccl-version 0.8.0-pre5
```

`--restart` and `--store-jar` stop the running DevKit and recreate the devnet (`create-node -o`), which wipes
its data. They match processes by command line, so they also stop any other `cardano-node` or
`cardano-submit-api` on the machine (e.g. a preprod or mainnet node); without those flags nothing is stopped.
Per-test logs are written to `.logs/`.

## Faucet top-up load test (#221)

`topup-load-test.sh` is the regression test for
[bloxbean/yaci-devkit#221](https://github.com/bloxbean/yaci-devkit/issues/221): repeated faucet
top-ups on a two-core devnet must not fail or hang, and every successful top-up must show up as an
indexed UTxO in Yaci Store.

It requires `curl`, `python3`, Java 21, a built CLI jar and downloaded devnet components
(`java -jar applications/cli/build/libs/yaci-cli.jar download -c node yaci-store-jar yano`).
`yano` is needed for the default companion node mode; without it `create-node` falls back to
haskell-only, where PV11 protocol params carry no PlutusV2 cost model and the first top-up fails
with `Plutus cost models update failed: null` (see bloxbean/yaci-devkit#184).

```shell
# Fresh devnet pinned to processors 0,1 (the CI runner shape), 30 top-ups of 10 ADA
./e2e-tests/topup-load-test.sh --restart --cores 0,1

# Against a devnet that is already running, fewer top-ups and a shorter timeout
./e2e-tests/topup-load-test.sh --count 10 --ada 10 --timeout 60

# Use a custom receiver address or Yaci Store / admin endpoints
TOPUP_ADDRESS=addr_test1... YACI_STORE_URL=http://localhost:8080/api/v1 \
  YACI_ADMIN_URL=http://localhost:10000/local-cluster/api \
  ./e2e-tests/topup-load-test.sh
```

The script fails the run and prints devnet diagnostics on the first request that returns a non-200
status, a `status` other than `true`, or exceeds `--timeout`; it also fails if a successful top-up
is not indexed within `--index-timeout`. Logs go to `e2e-tests/.logs/topup-load/` (override with
`--log-dir`).

The CI job `.github/workflows/e2e-topup-load.yml` runs it on `ubuntu-latest` (2 vCPU) with
`--restart --cores 0,1`. Yaci DevKit version pinned by this checkout: `0.12.0` (Yaci Store `2.0.7`,
see `config/version` and `config/download.properties`). Runner configuration used to verify the
test: GitHub-hosted `ubuntu-latest` (2-core), Java 21 (Temurin), no taskset overrides beyond
`--cores 0,1`.
