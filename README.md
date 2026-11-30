# DAppNode Package NEAR

DAppNode package of a NEAR node ([nearcore](https://github.com/near/nearcore) `neard`).

## Node status report

The package reports the sync status of `neard` (initializing, snapshot download, epoch, header, state and block sync, and whether it is synced with a recent latest block) through the Docker healthcheck of the `near` service, which the Dappnode dashboard reads. The script is [`neard_image/node-status.sh`](neard_image/node-status.sh), installed as `/usr/local/bin/node-status`; its tests are in [`test/node_status_test.sh`](test/node_status_test.sh) (`sh test/node_status_test.sh`, with `dappnode/staker-package-scripts` checked out next to this repository).
